import Foundation
import InnoNetworkTestSupport
import Testing

@testable import InnoNetworkWebSocket

/// A socket whose opening handshake is still in flight has no close handshake:
/// Foundation answers `cancel(with:reason:)` on such a task with a cancelled
/// completion only and never calls `didCloseWith`. A caller-initiated close
/// must therefore end as `.manual` at once instead of waiting for the
/// close-handshake deadline and reporting `.handshakeTimeout`.
@Suite("Disconnect during the opening handshake")
struct WebSocketHandshakeDisconnectTests {

    @Test("Disconnect while the opening handshake is in flight ends as manual without the close deadline")
    func disconnectDuringOpeningHandshakeEndsAsManual() async throws {
        // The test clock never advances, so the close-handshake deadline
        // cannot finish the task; only the manual path can.
        let clock = TestClock()
        let harness = StubMessagingHarness(closeHandshakeTimeout: .seconds(3), clock: clock)
        let task = await harness.manager.connect(url: URL(string: "wss://stub.invalid/socket")!)

        let handshakeInFlight = await waitUntil(timeout: .seconds(1)) {
            harness.stubTask.resumeCount >= 1
        }
        #expect(handshakeInFlight)
        #expect(await task.state == .connecting)

        await harness.manager.disconnect(task, closeCode: .goingAway)

        #expect(await task.state == .disconnected)
        #expect(harness.stubTask.cancelledCloseCode == .goingAway)
        let disposition = await task.closeDisposition
        guard case .manual(let code)? = disposition else {
            Issue.record("expected .manual, got \(String(describing: disposition))")
            return
        }
        #expect(code == .goingAway)
        #expect(disposition?.shouldReconnect == false)

        let taskError = await task.error
        guard case .disconnected(let underlyingError?)? = taskError else {
            Issue.record("expected a manual-disconnect error, got \(String(describing: taskError))")
            return
        }
        #expect(underlyingError.domain == "InnoNetworkWebSocket.ManualDisconnect")
        #expect(underlyingError.code == Int(WebSocketCloseCode.goingAway.rawValue))
    }

    @Test("Disconnect of an open socket still waits for URLSession to report the close")
    func disconnectOfOpenSocketWaitsForCloseReport() async throws {
        let clock = TestClock()
        let harness = StubMessagingHarness(closeHandshakeTimeout: .seconds(3), clock: clock)
        let task = try await harness.connectAndReady()

        await harness.manager.disconnect(task, closeCode: .normalClosure)

        #expect(await task.state == .disconnecting)
        #expect(harness.stubTask.cancelledCloseCode == .normalClosure)

        harness.manager.handleDisconnected(
            taskIdentifier: harness.stubTaskIdentifier,
            closeCode: .normalClosure,
            reason: nil
        )
        #expect(await harness.waitForTaskState(task, equals: .disconnected))
        guard case .manual(let code)? = await task.closeDisposition else {
            Issue.record("expected .manual after URLSession reported the close")
            return
        }
        #expect(code == .normalClosure)
    }

    /// Below user-initiated QoS, Foundation's close can overtake its own close
    /// frame. This checks the priority of the request, not the frame's arrival:
    /// the frame is best effort, so a test that waits for it would be flaky.
    @Test(
        "Disconnect requests the close at user-initiated priority",
        arguments: [TaskPriority.background, .medium]
    )
    func disconnectRequestsCloseAtUserInitiatedPriority(callerPriority: TaskPriority) async throws {
        let harness = StubMessagingHarness(closeHandshakeTimeout: .seconds(3), clock: TestClock())
        let task = try await harness.connectAndReady()

        let disconnect = Task.detached(priority: callerPriority) {
            await harness.manager.disconnect(task, closeCode: .normalClosure)
        }
        // Awaiting `disconnect` first would raise its priority to this test's.
        let closeRequested = await waitUntil(timeout: .seconds(5)) {
            harness.stubTask.cancelledCloseCode != nil
        }
        #expect(closeRequested)
        await disconnect.value

        let qosClass = try #require(harness.stubTask.cancelledQoSClass)
        #expect(qosClass.rawValue >= QOS_CLASS_USER_INITIATED.rawValue)
    }
}

private func waitUntil(
    timeout: Duration,
    _ condition: @escaping @Sendable () -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: TestWaitBudget.upperBound(timeout))
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}
