import Foundation
import InnoNetworkTestSupport
import Testing
import os

@testable import InnoNetwork
@testable import InnoNetworkWebSocket

/// Foundation does not complete a ping that is pending when the peer's close
/// frame ends the connection: it drops the ping's handler, even when the
/// session is invalidated. `StubWebSocketURLTask` behaves the same way, since
/// it completes a ping only when a test says so. `ping(_:)` therefore has to
/// end its own wait when the connection's runtime goes.
@Suite("WebSocket explicit ping end")
struct WebSocketExplicitPingEndTests {
    struct PeerClose: Sendable, CustomTestStringConvertible {
        let pongTimeout: TimeInterval
        let closeCode: URLSessionWebSocketTask.CloseCode
        let state: WebSocketState

        var testDescription: String {
            "pongTimeout \(pongTimeout), close \(closeCode.rawValue) → \(state)"
        }
    }

    /// ECONNABORTED, which Foundation reported on the rare occasions it failed
    /// a ping that a close frame from the peer had overtaken.
    private static let connectionAborted = NSError(domain: NSPOSIXErrorDomain, code: 53)

    @Test(
        "A pending ping ends with .disconnected when the peer's close ends its connection",
        arguments: [
            PeerClose(pongTimeout: 0, closeCode: .normalClosure, state: .disconnected),
            PeerClose(pongTimeout: 10, closeCode: .normalClosure, state: .disconnected),
            PeerClose(pongTimeout: 0, closeCode: .goingAway, state: .reconnecting),
        ]
    )
    func pendingPingEndsWithPeerClose(_ peerClose: PeerClose) async throws {
        let harness = StubMessagingHarness(
            pongTimeout: peerClose.pongTimeout,
            reconnectDelay: 30,
            maxReconnectAttempts: 3
        )
        let task = try await harness.connectAndReady()
        let log = TaskEventLog(await harness.manager.events(for: task))

        let ping = PendingPing(manager: harness.manager, task: task)
        #expect(await waitForCondition(timeout: 1.0) { harness.stubTask.hasPendingPong })

        // The close frame arrives in place of the pong. The stub, like
        // Foundation, never completes the ping.
        harness.stubTask.recordClose(peerClose.closeCode)
        harness.manager.handleDisconnected(
            taskIdentifier: harness.stubTaskIdentifier,
            closeCode: WebSocketCloseCode(peerClose.closeCode),
            reason: nil
        )

        #expect(await ping.finishes(within: 2.0))
        #expect(await ping.error == .disconnected(nil))
        #expect(await harness.waitForTaskState(task, equals: peerClose.state, timeout: 2.0))
        #expect(await harness.manager.coordinationState.activeShutdownTrackedOperationCount == 0)

        // A reconnecting task's event stream stays open, so end the task.
        await harness.tearDown(task: task)
        let events = try #require(await log.finished(within: 2.0))
        #expect(events.contains { if case .disconnected = $0 { true } else { false } })
        #expect(!events.contains { if case .error = $0 { true } else { false } })
    }

    @Test("A ping that fails on a connection the peer closed publishes no error")
    func pingFailingAfterPeerClosePublishesNoError() async throws {
        let harness = StubMessagingHarness(pongTimeout: 10)
        let task = try await harness.connectAndReady()
        let log = TaskEventLog(await harness.manager.events(for: task))

        let ping = PendingPing(manager: harness.manager, task: task)
        #expect(await waitForCondition(timeout: 1.0) { harness.stubTask.hasPendingPong })

        // Foundation records the close frame on the task, then fails the
        // ping before the close callback is handled.
        harness.stubTask.recordClose(.normalClosure)
        harness.stubTask.completePendingPong(with: Self.connectionAborted)

        #expect(await ping.finishes(within: 2.0))
        #expect(await ping.error == .disconnected(nil))

        harness.manager.handleDisconnected(
            taskIdentifier: harness.stubTaskIdentifier,
            closeCode: .normalClosure,
            reason: nil
        )
        #expect(await harness.waitForTaskState(task, equals: .disconnected, timeout: 2.0))
        // The log holds the ping's failure as well as the close.
        let events = try #require(await log.finished(within: 2.0))
        #expect(events.contains { if case .disconnected = $0 { true } else { false } })
        #expect(!events.contains { if case .error = $0 { true } else { false } })

        await harness.tearDown(task: task)
    }

    @Test("Cancelling the caller ends a ping that has no pong timeout")
    func callerCancellationEndsUnlimitedPing() async throws {
        let harness = StubMessagingHarness(pongTimeout: 0)
        let task = try await harness.connectAndReady()

        let ping = PendingPing(manager: harness.manager, task: task)
        #expect(await waitForCondition(timeout: 1.0) { harness.stubTask.hasPendingPong })
        ping.cancel()

        #expect(await ping.finishes(within: 2.0))
        #expect(await ping.error == .cancelled)
        #expect(await task.state == .connected)

        await harness.tearDown(task: task)
    }
}

/// A `ping(_:)` call running in a task of its own.
///
/// A ping that never finishes is cancelled once a test stops waiting for it,
/// so a regression fails the test instead of hanging it.
final class PendingPing: Sendable {
    private let task: Task<WebSocketError?, Never>
    private let isFinished: OSAllocatedUnfairLock<Bool>

    init(manager: WebSocketManager, task webSocketTask: WebSocketTask) {
        let isFinished = OSAllocatedUnfairLock(initialState: false)
        self.isFinished = isFinished
        self.task = Task {
            defer { isFinished.withLock { $0 = true } }
            do throws(WebSocketError) {
                try await manager.ping(webSocketTask)
                return nil
            } catch {
                return error
            }
        }
    }

    /// Waits for the ping to finish, and cancels it when it does not.
    func finishes(within timeout: TimeInterval) async -> Bool {
        let didFinish = await waitForCondition(timeout: timeout) { [isFinished] in
            isFinished.withLock { $0 }
        }
        if !didFinish {
            task.cancel()
        }
        return didFinish
    }

    /// The error the ping threw, or `nil` when it succeeded.
    var error: WebSocketError? {
        get async { await task.value }
    }

    func cancel() {
        task.cancel()
    }
}

/// Every event a task publishes from the moment the log subscribes until the
/// task's event stream finishes.
///
/// The stream finishes only after every event the task published before its
/// terminal outcome has reached it. A snapshot taken when the task's state
/// changes can miss an event that is still on its way to a listener.
final class TaskEventLog: Sendable {
    private let task: Task<[WebSocketEvent], Never>
    private let isFinished: OSAllocatedUnfairLock<Bool>

    init(_ events: AsyncStream<WebSocketEvent>) {
        let isFinished = OSAllocatedUnfairLock(initialState: false)
        self.isFinished = isFinished
        self.task = Task {
            defer { isFinished.withLock { $0 = true } }
            var logged: [WebSocketEvent] = []
            for await event in events {
                logged.append(event)
            }
            return logged
        }
    }

    /// The logged events once the stream has finished, or `nil`, after
    /// cancelling the log, when it does not finish within `timeout`.
    func finished(within timeout: TimeInterval) async -> [WebSocketEvent]? {
        let didFinish = await waitForCondition(timeout: timeout) { [isFinished] in
            isFinished.withLock { $0 }
        }
        guard didFinish else {
            task.cancel()
            return nil
        }
        return await task.value
    }
}

extension WebSocketExplicitPingEndTests {

    /// ENOTCONN, which Foundation reports for the pending `receive()` when a
    /// close frame from the peer ends the connection.
    private static let notConnected = NSError(domain: NSPOSIXErrorDomain, code: 57)

    /// The delegate-event consumer awaits the `onConnected` handler, and the
    /// receive failure that reports the peer's close queues behind it. A
    /// handler waiting on a ping with no pong timeout would hold that queue
    /// for good unless the receive loop ends the ping itself.
    @Test("A ping an onConnected handler awaits ends when the peer's close fails the receive")
    func pingAwaitedByConnectedHandlerEndsWithPeerClose() async throws {
        let harness = StubMessagingHarness(
            pongTimeout: 0,
            reconnectDelay: 30,
            maxReconnectAttempts: 3
        )
        let handlerPingErrors = OSAllocatedUnfairLock<[WebSocketError?]>(initialState: [])
        let handlerReturned = OSAllocatedUnfairLock(initialState: false)
        let manager = harness.manager
        await manager.setOnConnectedHandler { task, _ in
            // The second ping goes out while the failed connection is still
            // installed: the queued failure waits for this handler.
            for _ in 0..<2 {
                do throws(WebSocketError) {
                    try await manager.ping(task)
                    handlerPingErrors.withLock { $0.append(nil) }
                } catch {
                    handlerPingErrors.withLock { $0.append(error) }
                }
            }
            handlerReturned.withLock { $0 = true }
        }

        let task = try await harness.connectAndReady()
        #expect(await waitForCondition(timeout: 1.0) { harness.stubTask.hasPendingPong })
        #expect(await harness.stubTask.waitForPendingReceiveCount(1))
        let log = TaskEventLog(await manager.events(for: task))

        // The peer's close frame arrives: Foundation records it on the task,
        // fails the pending receive() and drops the ping's handler.
        harness.stubTask.recordClose(.normalClosure)
        harness.stubTask.scriptReceive(.failure(Self.notConnected))

        let didReturn = await waitForCondition(timeout: 2.0) {
            handlerReturned.withLock { $0 }
        }
        #expect(didReturn)
        if !didReturn {
            // Unblock the handler so a regression fails instead of hanging.
            harness.stubTask.completePendingPong(with: Self.notConnected)
            if await waitForCondition(timeout: 0.5, { harness.stubTask.hasPendingPong }) {
                harness.stubTask.completePendingPong(with: Self.notConnected)
            }
        }
        // The pending ping ends, and the next one is refused at once.
        #expect(handlerPingErrors.withLock { $0 } == [.disconnected(nil), .disconnected(nil)])
        #expect(await harness.waitForTaskState(task, equals: .disconnected, timeout: 2.0))
        let events = try #require(await log.finished(within: 2.0))
        #expect(events.contains { if case .disconnected = $0 { true } else { false } })
        #expect(!events.contains { if case .error = $0 { true } else { false } })

        await manager.setOnConnectedHandler(nil)
        await harness.tearDown(task: task)
    }
}
