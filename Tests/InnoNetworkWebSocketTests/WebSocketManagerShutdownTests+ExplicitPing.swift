import Foundation
import InnoNetworkTestSupport
import Testing
import os

@testable import InnoNetwork
@testable import InnoNetworkWebSocket

extension WebSocketManagerShutdownTests {

    /// `shutdown()` waits for its tracked operations, and a pending
    /// `ping(_:)` is one. With no pong timeout, and a ping Foundation never
    /// completes (the stub completes none unless told), that wait has no end
    /// unless shutdown ends the ping first.
    @Test("shutdown ends a pending ping that has no pong timeout")
    func shutdownEndsUnlimitedPendingPing() async throws {
        let harness = makeShutdownHarness(
            configuration: WebSocketConfiguration(
                heartbeatInterval: 0,
                pongTimeout: 0,
                reconnectDelay: 0,
                maxReconnectAttempts: 0
            )
        )
        let urlTask = StubWebSocketURLTask(taskIdentifier: 9_201)
        harness.session.enqueue(urlTask)

        let task = await harness.manager.connect(
            url: URL(string: "wss://example.invalid/unlimited-ping-shutdown")!
        )
        let taskIdentifier = try #require(
            await waitForWebSocketRuntimeTaskIdentifier(manager: harness.manager, task: task)
        )
        harness.manager.handleConnected(taskIdentifier: taskIdentifier, protocolName: nil)
        #expect(await waitForWebSocketState(task) { $0 == .connected })

        let ping = PendingPing(manager: harness.manager, task: task)
        #expect(await waitForCondition(timeout: 1.0) { urlTask.hasPendingPong })

        let shutdown = Task { await harness.manager.shutdown() }
        #expect(await harness.session.waitForInvalidation())

        #expect(await ping.finishes(within: 2.0))
        #expect(await ping.error == WebSocketManager.managerShutdownError())

        harness.callbacks.handleInvalidation(nil)
        await shutdown.value
        #expect(await task.state == .failed)
        #expect(await harness.manager.task(withId: task.id) == nil)
    }
}
