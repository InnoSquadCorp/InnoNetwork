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

    /// Shutdown invalidates the session before it ends pending pings, and
    /// Foundation then fails the connection's pending ping and receive. The
    /// ping's own failure and the receive loop can each end the ping before
    /// shutdown does, so the call must not depend on which ends it first.
    @Test("A ping that the session's invalidation fails throws the shutdown error")
    func pingFailedByInvalidationThrowsShutdownError() async throws {
        let harness = makeShutdownHarness(
            configuration: WebSocketConfiguration(
                heartbeatInterval: 0,
                pongTimeout: 0,
                reconnectDelay: 0,
                maxReconnectAttempts: 0
            )
        )
        harness.session.cancelTasksOnInvalidation()
        let urlTask = StubWebSocketURLTask(taskIdentifier: 9_203)
        harness.session.enqueue(urlTask)

        let task = await harness.manager.connect(
            url: URL(string: "wss://example.invalid/invalidated-ping")!
        )
        let taskIdentifier = try #require(
            await waitForWebSocketRuntimeTaskIdentifier(manager: harness.manager, task: task)
        )
        harness.manager.handleConnected(taskIdentifier: taskIdentifier, protocolName: nil)
        #expect(await waitForWebSocketState(task) { $0 == .connected })
        #expect(await urlTask.waitForPendingReceiveCount(1))

        let ping = PendingPing(manager: harness.manager, task: task)
        #expect(await waitForCondition(timeout: 1.0) { urlTask.hasPendingPong })

        let shutdown = Task { await harness.manager.shutdown() }
        #expect(await harness.session.waitForInvalidation())
        #expect(urlTask.didCancelUnconditionally)

        #expect(await ping.finishes(within: 2.0))
        #expect(await ping.error == WebSocketManager.managerShutdownError())

        harness.callbacks.handleInvalidation(nil)
        await shutdown.value
        #expect(await task.state == .failed)
    }
}

extension WebSocketManagerShutdownTests {

    /// The delegate consumer awaits the `onConnected` handler, and shutdown
    /// awaits the delegate consumer. A handler waiting on a ping with no pong
    /// timeout, which Foundation never completes once the peer has closed,
    /// would hold shutdown at that drain unless shutdown ends the ping first.
    @Test("shutdown ends a ping that an onConnected handler is waiting on")
    func shutdownEndsPingAwaitedByConnectedHandler() async throws {
        let harness = makeShutdownHarness(
            configuration: WebSocketConfiguration(
                heartbeatInterval: 0,
                pongTimeout: 0,
                reconnectDelay: 0,
                maxReconnectAttempts: 0
            )
        )
        let urlTask = StubWebSocketURLTask(taskIdentifier: 9_202)
        harness.session.enqueue(urlTask)

        let handlerPingError = OSAllocatedUnfairLock<WebSocketError?>(initialState: nil)
        let handlerReturned = OSAllocatedUnfairLock(initialState: false)
        let manager = harness.manager
        await manager.setOnConnectedHandler { task, _ in
            do throws(WebSocketError) {
                try await manager.ping(task)
            } catch {
                handlerPingError.withLock { $0 = error }
            }
            handlerReturned.withLock { $0 = true }
        }

        let task = await manager.connect(
            url: URL(string: "wss://example.invalid/handler-ping-shutdown")!
        )
        let taskIdentifier = try #require(
            await waitForWebSocketRuntimeTaskIdentifier(manager: manager, task: task)
        )
        manager.handleConnected(taskIdentifier: taskIdentifier, protocolName: nil)
        #expect(await waitForCondition(timeout: 1.0) { urlTask.hasPendingPong })

        let shutdownFinished = OSAllocatedUnfairLock(initialState: false)
        let shutdown = Task {
            await manager.shutdown()
            shutdownFinished.withLock { $0 = true }
        }
        #expect(await harness.session.waitForInvalidation())
        harness.callbacks.handleInvalidation(nil)

        let didFinish = await waitForCondition(timeout: 2.0) {
            shutdownFinished.withLock { $0 }
        }
        #expect(didFinish)
        if !didFinish {
            // Unblock the handler so a regression fails instead of hanging.
            urlTask.completePendingPong(with: URLError(.cancelled))
        }
        await shutdown.value

        #expect(handlerReturned.withLock { $0 })
        #expect(handlerPingError.withLock { $0 } == WebSocketManager.managerShutdownError())
        #expect(await task.state == .failed)
    }
}
