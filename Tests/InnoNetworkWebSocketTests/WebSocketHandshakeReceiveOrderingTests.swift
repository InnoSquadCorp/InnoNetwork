import Foundation
import InnoNetwork
import Testing
import os

@testable import InnoNetworkWebSocket

/// Regression tests for the ordering between the receive loop and the
/// handshake. Foundation fails a `receive()` that is pending during the
/// upgrade before it delivers the session completion that carries the HTTP
/// status, and it buffers frames that arrive before the first `receive()`.
/// The manager therefore starts reading only once the open is admitted.
@Suite("WebSocket handshake and receive ordering")
struct WebSocketHandshakeReceiveOrderingTests {

    @Test("A receive failure during the handshake does not preempt a 401 session completion")
    func receiveFailureDuringHandshakeDoesNotPreemptUnauthorizedCompletion() async throws {
        let harness = StubMessagingHarness(reconnectDelay: 0, maxReconnectAttempts: 3)
        // What Foundation hands any reader while the upgrade is answered with
        // 401: NSURLErrorDomain -1011, ahead of the session completion.
        let handshakeError = URLError(.badServerResponse)
        harness.stubTask.scriptReceive(.failure(handshakeError))

        let task = await harness.manager.connect(url: URL(string: "wss://stub.invalid/socket")!)
        // Foundation fails a pending read before it reports the completion.
        // If a receive loop is reading during the handshake, let it finish
        // with that failure (and enqueue its error) before the completion
        // arrives, exactly in Foundation's order.
        let handshakeReader = await harness.manager.runtimeRegistry.messageListenerTaskForTesting(for: task.id)
        await handshakeReader?.value
        #expect(handshakeReader == nil)

        harness.manager.handleSessionError(
            taskIdentifier: harness.stubTaskIdentifier,
            error: SendableUnderlyingError(handshakeError),
            statusCode: 401
        )
        await harness.manager.waitForDelegateEventsProcessed()

        #expect(await task.state == .failed)
        #expect(await task.closeDisposition == .handshakeUnauthorized(401))
        #expect(await task.attemptedReconnectCount == 0)
        #expect(harness.stubSession.createdTasks.count == 1)
    }

    @Test("A message that arrives before the open is delivered once after the open")
    func messageArrivingBeforeOpenIsDeliveredOnceAfterOpen() async throws {
        let harness = StubMessagingHarness()
        // The server sends its greeting in the same write as the 101, so the
        // frame is already available when the connection is opened.
        harness.stubTask.scriptReceive(.success(.string("hello")))

        let task = await harness.manager.connect(url: URL(string: "wss://stub.invalid/socket")!)
        let recorder = WebSocketEventCollector()
        let subscription = await harness.manager.addEventListener(for: task) { event in
            recorder.record(event)
        }
        let callbackStrings = OSAllocatedUnfairLock<[String]>(initialState: [])
        await harness.manager.setOnStringHandler { callbackTask, text in
            guard callbackTask.id == task.id else { return }
            callbackStrings.withLock { $0.append(text) }
        }

        harness.manager.handleConnected(taskIdentifier: harness.stubTaskIdentifier, protocolName: nil)
        await harness.manager.waitForDelegateEventsProcessed()
        #expect(await task.state == .connected)

        // The loop asks for the next frame only after the greeting has gone
        // through publication and the string callback, so a second pending
        // receive is the barrier for "the greeting has been handled".
        #expect(await harness.stubTask.waitForPendingReceiveCount(1))
        #expect(callbackStrings.withLock { $0 } == ["hello"])

        #expect(await recorder.waitForCount(2, timeout: 5.0))
        let observed = recorder.snapshot().compactMap { event -> String? in
            switch event {
            case .connected: "connected"
            case .string(let text): text
            default: nil
            }
        }
        #expect(observed == ["connected", "hello"])

        await harness.manager.removeEventListener(subscription)
        await harness.manager.setOnStringHandler(nil)
        await harness.tearDown(task: task)
    }
}
