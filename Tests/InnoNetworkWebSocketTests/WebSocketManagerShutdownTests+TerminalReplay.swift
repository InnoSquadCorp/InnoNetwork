import Foundation
import InnoNetworkTestSupport
import Testing
import os

@testable import InnoNetwork
@testable import InnoNetworkWebSocket

/// Late observers of a finished task. A stream or listener that subscribes
/// after the task reached its terminal state receives that task's terminal
/// outcome once instead of an already-finished, silent subscription.
extension WebSocketManagerShutdownTests {

    @Test("URL admission rejection reaches events(for:) after connect returns and onError once")
    func urlAdmissionRejectionIsObservableAfterConnectReturns() async throws {
        let harness = makeShutdownHarness()
        let observedErrors = OSAllocatedUnfairLock<[WebSocketError]>(initialState: [])
        await harness.manager.setOnErrorHandler { _, error in
            observedErrors.withLock { $0.append(error) }
        }
        let rejection = WebSocketError.invalidURL("Rejected by URL admission policy")

        let task = await harness.manager.connect(
            url: URL(string: "ws://example.invalid/insecure-replay")!
        )

        #expect(await task.state == .failed)
        #expect(await task.error == rejection)
        #expect(harness.session.createdTasks.isEmpty)

        let replayed = await collectReplayOutcomes(harness.manager.events(for: task))
        #expect(replayed == [.error(rejection)])

        // An external shutdown waits for every admitted manager callback and
        // then clears the handlers, so the count below is final.
        await shutDownReplayHarness(harness)
        #expect(observedErrors.withLock { $0 } == [rejection])
    }

    @Test("permessage-deflate rejection reaches events(for:) and a listener after connect returns")
    func deflateRejectionIsObservableAfterConnectReturns() async throws {
        let harness = makeShutdownHarness(
            configuration: WebSocketConfiguration(
                heartbeatInterval: 0,
                reconnectDelay: 0,
                maxReconnectAttempts: 0,
                permessageDeflateEnabled: true
            )
        )
        let failure = WebSocketError.unsupportedProtocolFeature(.permessageDeflate)

        let task = await harness.manager.connect(
            url: URL(string: "wss://example.invalid/deflate-replay")!
        )

        // The terminal transition, its publication into a partition without a
        // consumer, and the registry removal all finished inside connect().
        #expect(await task.state == .failed)
        #expect(await task.error == failure)
        #expect(await harness.manager.task(withId: task.id) == nil)

        let replayed = await collectReplayOutcomes(harness.manager.events(for: task))
        #expect(replayed == [.error(failure)])

        let recorder = WebSocketEventRecorder()
        _ = await harness.manager.addEventListener(for: task) { event in
            recorder.record(event)
        }
        #expect(try await recorder.waitForCount(atLeast: 1, matching: { _ in true }, timeout: 1.0))
        #expect(recorder.snapshot().map(TerminalReplayOutcome.init) == [.error(failure)])
        // The replay goes to this listener alone. It never joins an event
        // partition, so no later publication can reach it a second time.
        #expect(await harness.manager.listenerCount(for: task) == 0)

        await shutDownReplayHarness(harness)
    }

    @Test(
        "a normally disconnected task replays .disconnected to a later events(for:) call",
        arguments: [NormalDisconnectPath.peerNormalClosure, .manualDisconnect]
    )
    func normallyDisconnectedTaskReplaysDisconnected(_ path: NormalDisconnectPath) async throws {
        let harness = makeShutdownHarness()
        let urlTask = StubWebSocketURLTask(taskIdentifier: 9_411)
        harness.session.enqueue(urlTask)
        let task = await harness.manager.connect(
            url: URL(string: "wss://example.invalid/normal-disconnect-replay")!
        )
        harness.manager.handleConnected(taskIdentifier: urlTask.taskIdentifier, protocolName: nil)
        await harness.manager.waitForDelegateEventsProcessed()
        try #require(await task.state == .connected)

        // Attached while the task is live, so it observes the live terminal
        // publication and must not see the outcome a second time.
        let attached = await harness.manager.events(for: task)

        if path == .manualDisconnect {
            await harness.manager.disconnect(task)
        }
        harness.manager.handleDisconnected(
            taskIdentifier: urlTask.taskIdentifier,
            closeCode: .normalClosure,
            reason: nil
        )
        await harness.manager.waitForDelegateEventsProcessed()
        try #require(await task.state == .disconnected)
        #expect(await harness.manager.task(withId: task.id) == nil)
        let finalError = await task.error

        let late = await collectReplayOutcomes(harness.manager.events(for: task))
        #expect(late == [.disconnected(finalError)])
        // The attached stream finished when the terminal transaction retired
        // its partition. Draining it to the end bounds what it can receive.
        #expect(await collectReplayOutcomes(attached) == [.disconnected(finalError)])

        await shutDownReplayHarness(harness)
    }

    @Test("a registration admitted before the terminal publication receives the outcome exactly once")
    func admittedRegistrationReceivesTerminalOutcomeOnce() async throws {
        let harness = makeShutdownHarness()
        let urlTask = StubWebSocketURLTask(taskIdentifier: 9_421)
        harness.session.enqueue(urlTask)
        let task = await harness.manager.connect(
            url: URL(string: "wss://example.invalid/admitted-registration-replay")!
        )
        harness.manager.handleConnected(taskIdentifier: urlTask.taskIdentifier, protocolName: nil)
        await harness.manager.waitForDelegateEventsProcessed()
        try #require(await task.state == .connected)
        let attached = await harness.manager.events(for: task)

        // Model a public registration that passed admission and then suspended
        // before its cross-actor EventHub installation completed.
        #expect(await harness.manager.beginEventConsumerRegistration(taskID: task.id))
        harness.manager.handleDisconnected(
            taskIdentifier: urlTask.taskIdentifier,
            closeCode: .normalClosure,
            reason: nil
        )
        let deadline = ContinuousClock.now + TestWaitBudget.upperBound(.seconds(1))
        while !(await harness.manager.isEventConsumerAdmissionClosed(taskID: task.id)),
            ContinuousClock.now < deadline
        {
            await Task.yield()
        }
        try #require(await harness.manager.isEventConsumerAdmissionClosed(taskID: task.id))

        // A subscriber that arrives while the terminal transaction holds
        // admission closed observes the terminal state that is already set.
        let duringTransaction = await collectReplayOutcomes(harness.manager.events(for: task))

        // The admitted registration completes, then the transaction resumes.
        let admitted = await harness.manager.eventHub.stream(for: task.id)
        await harness.manager.finishEventConsumerRegistration(taskID: task.id)
        await harness.manager.waitForDelegateEventsProcessed()
        try #require(await task.state == .disconnected)
        let finalError = await task.error

        #expect(duringTransaction == [.disconnected(finalError)])
        #expect(await collectReplayOutcomes(admitted) == [.disconnected(finalError)])
        #expect(await collectReplayOutcomes(attached) == [.disconnected(finalError)])

        await shutDownReplayHarness(harness)
    }

    @Test("a terminal task owned by another manager is not replayed")
    func foreignManagerDoesNotReplayTerminalTask() async throws {
        let owner = makeShutdownHarness()
        let foreign = makeShutdownHarness()
        let task = await owner.manager.connect(
            url: URL(string: "ws://example.invalid/foreign-replay")!
        )
        try #require(await task.state == .failed)

        #expect(await collectReplayOutcomes(foreign.manager.events(for: task)).isEmpty)
        let recorder = WebSocketEventRecorder()
        _ = await foreign.manager.addEventListener(for: task) { event in
            recorder.record(event)
        }
        #expect(await foreign.manager.listenerCount(for: task) == 0)

        await shutDownReplayHarness(owner)
        await shutDownReplayHarness(foreign)
        #expect(recorder.snapshot().isEmpty)
    }

    @Test("observation after shutdown stays finished for terminal tasks")
    func observationAfterShutdownStaysFinished() async throws {
        let harness = makeShutdownHarness()
        let urlTask = StubWebSocketURLTask(taskIdentifier: 9_431)
        harness.session.enqueue(urlTask)
        let rejected = await harness.manager.connect(
            url: URL(string: "ws://example.invalid/post-shutdown-rejected")!
        )
        let live = await harness.manager.connect(
            url: URL(string: "wss://example.invalid/post-shutdown-live")!
        )

        await shutDownReplayHarness(harness)
        try #require(await rejected.state == .failed)
        try #require(await live.state == .failed)

        for task in [rejected, live] {
            #expect(await collectReplayOutcomes(harness.manager.events(for: task)).isEmpty)
            let recorder = WebSocketEventRecorder()
            _ = await harness.manager.addEventListener(for: task) { event in
                recorder.record(event)
            }
            #expect(await harness.manager.listenerCount(for: task) == 0)
            #expect(recorder.snapshot().isEmpty)
        }
    }

    enum NormalDisconnectPath: Sendable {
        case peerNormalClosure
        case manualDisconnect
    }

    /// Equatable projection of the events these tests compare. Only the
    /// lifecycle outcomes matter here; every other event collapses to `.other`.
    enum TerminalReplayOutcome: Equatable {
        case connected
        case disconnected(WebSocketError?)
        case error(WebSocketError)
        case other

        init(_ event: WebSocketEvent) {
            switch event {
            case .connected:
                self = .connected
            case .disconnected(let error):
                self = .disconnected(error)
            case .error(let error):
                self = .error(error)
            case .message, .string, .ping, .pong, .sendDropped:
                self = .other
            }
        }
    }

    /// Drains `stream` to its end. Termination is the barrier: once this
    /// returns, the stream can deliver nothing more.
    func collectReplayOutcomes(_ stream: AsyncStream<WebSocketEvent>) async -> [TerminalReplayOutcome] {
        var outcomes: [TerminalReplayOutcome] = []
        for await event in stream {
            outcomes.append(TerminalReplayOutcome(event))
        }
        return outcomes
    }

    func shutDownReplayHarness(_ harness: ShutdownHarness) async {
        let shutdown = Task { await harness.manager.shutdown() }
        #expect(await harness.session.waitForInvalidation())
        harness.callbacks.handleInvalidation(nil)
        await shutdown.value
    }
}
