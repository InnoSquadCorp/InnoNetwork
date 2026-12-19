import Foundation
import InnoNetworkTestSupport
import Testing

@testable import InnoNetwork
@testable import InnoNetworkWebSocket

/// Foundation reports one close frame on several routes: `didCloseWith` on the
/// delegate queue, and the failure of every operation that was pending when
/// the frame arrived, from other executors. It does not order those routes, so
/// the manager has to end the task the same way whichever it reduces first.
@Suite("WebSocket peer close ordering")
struct WebSocketPeerCloseOrderingTests {
    /// ENOTCONN, which Foundation reports for a `receive()` or ping that was
    /// pending when a close frame ended the connection.
    private static let notConnected = NSError(domain: NSPOSIXErrorDomain, code: 57)
    private static let reason = "policy says no"

    struct PeerClose: Sendable, CustomTestStringConvertible {
        let closeCode: WebSocketCloseCode
        let disposition: WebSocketCloseDisposition
        let state: WebSocketState
        let reconnectAttempts: Int

        var testDescription: String { "close code \(closeCode.rawValue)" }
    }

    static let peerCloses: [PeerClose] = [
        PeerClose(
            closeCode: .normalClosure,
            disposition: .peerNormal(.normalClosure, reason),
            state: .disconnected,
            reconnectAttempts: 0
        ),
        PeerClose(
            closeCode: .policyViolation,
            disposition: .peerProtocolFailure(.policyViolation, reason),
            state: .disconnected,
            reconnectAttempts: 0
        ),
        PeerClose(
            closeCode: .custom(4001),
            disposition: .peerApplicationFailure(.custom(4001), reason),
            state: .disconnected,
            reconnectAttempts: 0
        ),
        PeerClose(
            closeCode: .goingAway,
            disposition: .peerRetryable(.goingAway, reason),
            state: .reconnecting,
            reconnectAttempts: 1
        ),
    ]

    @Test(
        "A receive failure reduced before didCloseWith ends the task with the peer's close",
        arguments: peerCloses
    )
    func receiveFailureBeforeDidCloseWith(_ peerClose: PeerClose) async throws {
        let harness = StubMessagingHarness(reconnectDelay: 30, maxReconnectAttempts: 3)
        let task = try await harness.connectAndReady()
        #expect(await harness.stubTask.waitForPendingReceiveCount(1))
        let recorder = WebSocketEventRecorder()
        _ = await harness.manager.addEventListener(for: task) { event in
            recorder.record(event)
        }

        // The peer's close frame arrives: Foundation records it on the task,
        // then fails the pending receive() before it calls didCloseWith.
        harness.stubTask.recordClose(
            peerClose.closeCode.urlSessionCloseCode,
            reason: Data(Self.reason.utf8)
        )
        harness.stubTask.scriptReceive(.failure(Self.notConnected))

        #expect(await harness.waitForTaskState(task, equals: peerClose.state, timeout: 2))
        await expect(peerClose, on: task)
        let sawDisconnected = try await recorder.waitForEvent(timeout: TestWaitBudget.upperBound(2.0)) { event in
            if case .disconnected = event { return true }
            return false
        }
        #expect(sawDisconnected)
        #expect(recorder.errorEvents.isEmpty)

        // didCloseWith for the same URL task follows. The close is already
        // reduced, so it must not be reduced a second time.
        harness.manager.handleDisconnected(
            taskIdentifier: harness.stubTaskIdentifier,
            closeCode: peerClose.closeCode,
            reason: Self.reason
        )
        await harness.manager.waitForDelegateEventsProcessed()
        await expect(peerClose, on: task)

        await harness.manager.disconnect(task)
    }

    @Test("A heartbeat timeout on a connection the peer closed ends the task with that close")
    func pingTimeoutAfterPeerClose() async throws {
        let harness = StubMessagingHarness(reconnectDelay: 30, maxReconnectAttempts: 3)
        let task = try await harness.connectAndReady()

        // A ping that was outstanding when the close frame arrived fails like
        // the pending receive(), and with `maxMissedPongs` at 1 that failure
        // is a ping timeout.
        harness.stubTask.recordClose(.policyViolation, reason: Data(Self.reason.utf8))
        harness.manager.handlePingTimeout(taskIdentifier: harness.stubTaskIdentifier)
        await harness.manager.waitForDelegateEventsProcessed()

        #expect(await task.state == .disconnected)
        #expect(await task.closeCode == .policyViolation)
        #expect(await task.closeDisposition == .peerProtocolFailure(.policyViolation, Self.reason))
        #expect(await task.attemptedReconnectCount == 0)
    }

    @Test(
        "A ping failure below the missed-pong threshold on a connection the peer closed is that close",
        arguments: peerCloses
    )
    func pingFailureBelowThresholdAfterPeerClose(_ peerClose: PeerClose) async throws {
        let clock = TestClock()
        let harness = StubMessagingHarness(
            heartbeatInterval: 10,
            pongTimeout: 30,
            maxMissedPongs: 2,
            reconnectDelay: 30,
            maxReconnectAttempts: 3,
            clock: clock
        )
        let task = try await harness.connectAndReady()
        let recorder = WebSocketEventRecorder()
        _ = await harness.manager.addEventListener(for: task) { event in
            recorder.record(event)
        }

        // The heartbeat is the only sleeper on the clock: wake it for its
        // first ping.
        #expect(await clock.waitForWaiters(count: 1))
        clock.advance(by: .seconds(10))
        #expect(await waitForPingCount(1, on: harness.stubTask))

        // The peer's close frame arrives while that ping is outstanding:
        // Foundation records the close on the task and fails the ping. One
        // failed ping is below `maxMissedPongs`, so it is no ping timeout,
        // and without the recorded close it would be published as a missed
        // pong while the task stayed connected.
        harness.stubTask.recordClose(
            peerClose.closeCode.urlSessionCloseCode,
            reason: Data(Self.reason.utf8)
        )
        harness.stubTask.completePendingPong(with: Self.notConnected)

        #expect(await harness.waitForTaskState(task, equals: peerClose.state, timeout: 2))
        await expect(peerClose, on: task)
        let sawDisconnected = try await recorder.waitForEvent(timeout: TestWaitBudget.upperBound(2.0)) { event in
            if case .disconnected = event { return true }
            return false
        }
        #expect(sawDisconnected)
        #expect(recorder.errorEvents.isEmpty)

        await harness.manager.disconnect(task)
    }

    @Test("A ping failure below the missed-pong threshold on an open connection stays a missed pong")
    func pingFailureBelowThresholdWithoutCloseFrame() async throws {
        let clock = TestClock()
        let harness = StubMessagingHarness(
            heartbeatInterval: 10,
            pongTimeout: 30,
            maxMissedPongs: 2,
            reconnectDelay: 30,
            maxReconnectAttempts: 3,
            clock: clock
        )
        let task = try await harness.connectAndReady()
        let recorder = WebSocketEventRecorder()
        _ = await harness.manager.addEventListener(for: task) { event in
            recorder.record(event)
        }

        #expect(await clock.waitForWaiters(count: 1))
        clock.advance(by: .seconds(10))
        #expect(await waitForPingCount(1, on: harness.stubTask))
        harness.stubTask.completePendingPong(with: URLError(.timedOut))

        let sawPingTimeout = try await recorder.waitForEvent(timeout: TestWaitBudget.upperBound(2.0)) { event in
            if case .error(.pingTimeout) = event { return true }
            return false
        }
        #expect(sawPingTimeout)
        #expect(await task.state == .connected)
        #expect(await task.closeCode == nil)

        await harness.manager.disconnect(task)
    }

    @Test("A receive failure on a connection no close frame ended stays a transport failure")
    func receiveFailureWithoutCloseFrame() async throws {
        let harness = StubMessagingHarness(reconnectDelay: 30, maxReconnectAttempts: 3)
        let task = try await harness.connectAndReady()
        #expect(await harness.stubTask.waitForPendingReceiveCount(1))

        // ECONNRESET: the peer reset the connection without a close frame, so
        // the task keeps `.invalid`.
        harness.stubTask.scriptReceive(.failure(NSError(domain: NSPOSIXErrorDomain, code: 54)))

        #expect(await harness.waitForTaskState(task, equals: .reconnecting, timeout: 2))
        #expect(await task.closeCode == nil)
        let disposition = await task.closeDisposition
        guard case .transportFailure = disposition else {
            Issue.record("Expected a transport failure, got \(String(describing: disposition))")
            return
        }
        #expect(await task.attemptedReconnectCount == 1)

        await harness.manager.disconnect(task)
    }

    @Test("A receive failure reduced before didCloseWith completes a manual close as manual")
    func receiveFailureBeforeDidCloseWithDuringManualClose() async throws {
        // Like Foundation's, this stub's receive() does not end when its Swift
        // task is cancelled; only the transport ends it.
        let stubTask = StubWebSocketURLTask(receiveCancellationBehavior: .transportCancellationOnly)
        let harness = StubMessagingHarness(closeHandshakeTimeout: .seconds(60), stubTask: stubTask)
        let task = try await harness.connectAndReady()
        #expect(await stubTask.waitForPendingReceiveCount(1))

        let disconnect = Task {
            await harness.manager.disconnect(task, closeCode: .goingAway)
        }
        #expect(await waitForLocalCloseFrame(on: stubTask, closeCode: .goingAway))

        // The peer answers the close frame: Foundation records the completed
        // close on the task and fails the pending receive().
        stubTask.recordClose(.goingAway)
        stubTask.scriptReceive(.failure(Self.notConnected))
        await disconnect.value

        // Only the receive failure can finish the close here: no didCloseWith
        // is delivered, and the close-handshake deadline is a minute away.
        #expect(await harness.waitForTaskState(task, equals: .disconnected, timeout: 2))
        #expect(await task.closeCode == .goingAway)
        #expect(await task.closeDisposition == .manual(.goingAway))
    }

    private func expect(
        _ peerClose: PeerClose,
        on task: WebSocketTask,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        #expect(await task.state == peerClose.state, sourceLocation: sourceLocation)
        #expect(await task.closeCode == peerClose.closeCode, sourceLocation: sourceLocation)
        #expect(await task.closeDisposition == peerClose.disposition, sourceLocation: sourceLocation)
        #expect(
            await task.attemptedReconnectCount == peerClose.reconnectAttempts,
            sourceLocation: sourceLocation
        )
    }

    private func waitForPingCount(
        _ count: Int,
        on stubTask: StubWebSocketURLTask,
        timeout: TimeInterval = 2.0
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(TestWaitBudget.upperBound(timeout))
        while Date() < deadline {
            if stubTask.pingCount >= count {
                return true
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return stubTask.pingCount >= count
    }

    private func waitForLocalCloseFrame(
        on stubTask: StubWebSocketURLTask,
        closeCode: URLSessionWebSocketTask.CloseCode,
        timeout: TimeInterval = 2.0
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(TestWaitBudget.upperBound(timeout))
        while Date() < deadline {
            if stubTask.cancelledCloseCode == closeCode {
                return true
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return stubTask.cancelledCloseCode == closeCode
    }
}
