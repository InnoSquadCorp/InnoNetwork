import Foundation

/// Tracks the single in-flight `CheckedContinuation` for `sendPing` and folds
/// continuation registration plus ping dispatch into one critical section. The
/// state transitions `idle → waiting → dispatched|cancelled|completed`, so a
/// timeout/cancel that lands after registration but before dispatch can still
/// suppress the outbound ping.
private actor PingContinuationGate {
    enum RegisterAction {
        case dispatched
        case cancelledBeforeRegistration
        case cancelledAfterRegistration
    }

    private enum State {
        case idle
        case waiting(CheckedContinuation<Void, Error>)
        case cancelled
        case completed
    }

    private var state: State = .idle

    func registerAndDispatch(
        _ continuation: CheckedContinuation<Void, Error>,
        beforeDispatch: (@Sendable () async -> Void)? = nil,
        dispatch: () -> Void
    ) async -> RegisterAction {
        switch state {
        case .idle:
            state = .waiting(continuation)
        case .cancelled, .completed, .waiting:
            return .cancelledBeforeRegistration
        }

        if let beforeDispatch {
            await beforeDispatch()
        }

        guard case .waiting = state else { return .cancelledAfterRegistration }
        dispatch()
        return .dispatched
    }

    func resume(with error: Error?) {
        guard case .waiting(let continuation) = state else { return }
        state = .completed
        if let error {
            continuation.resume(throwing: error)
        } else {
            continuation.resume()
        }
    }

    func cancel() {
        switch state {
        case .idle:
            state = .cancelled
        case .waiting(let continuation):
            state = .cancelled
            continuation.resume(throwing: CancellationError())
        case .cancelled, .completed:
            return
        }
    }
}


package struct WebSocketHeartbeatCoordinator {
    let configuration: WebSocketConfiguration
    let runtimeRegistry: WebSocketRuntimeRegistry
    let eventHub: TaskEventHub<WebSocketEvent>
    let clock: any InnoNetworkClock
    let beforeSendPingDispatch: (@Sendable () async -> Void)?
    // Test instrumentation: observes both dispatched and suppressed decisions.
    let afterSendPingDispatch: (@Sendable () -> Void)?

    package init(
        configuration: WebSocketConfiguration,
        runtimeRegistry: WebSocketRuntimeRegistry,
        eventHub: TaskEventHub<WebSocketEvent>,
        clock: any InnoNetworkClock = SystemClock(),
        beforeSendPingDispatch: (@Sendable () async -> Void)? = nil,
        afterSendPingDispatch: (@Sendable () -> Void)? = nil
    ) {
        self.configuration = configuration
        self.runtimeRegistry = runtimeRegistry
        self.eventHub = eventHub
        self.clock = clock
        self.beforeSendPingDispatch = beforeSendPingDispatch
        self.afterSendPingDispatch = afterSendPingDispatch
    }

    package func startHeartbeat(
        for task: WebSocketTask,
        onPingTimeout: @escaping @Sendable (Int) -> Void,
        onPing:
            (
                @Sendable (
                    WebSocketTask,
                    any WebSocketURLTask
                ) async -> WebSocketPingContext?
            )? = nil,
        onPong:
            @escaping @Sendable (
                WebSocketTask,
                any WebSocketURLTask,
                WebSocketPongContext
            ) async -> Void,
        onPingError:
            (
                @Sendable (
                    WebSocketTask,
                    any WebSocketURLTask,
                    WebSocketError
                ) async -> Bool
            )? = nil
    ) async {
        await runtimeRegistry.cancelHeartbeatTask(for: task.id)
        guard configuration.heartbeatInterval > 0 else { return }

        let workerID = UUID()
        let heartbeatTask = Task {
            await WebSocketRuntimeWorkerContext.$workerID.withValue(workerID) {
                var missedPongs = 0
                while !Task.isCancelled {
                    do {
                        try await clock.sleep(forSeconds: configuration.heartbeatInterval)
                    } catch is CancellationError {
                        break
                    } catch {
                        await eventHub.publish(.error(.connectionFailed(SendableUnderlyingError(error))), for: task.id)
                        break
                    }

                    if Task.isCancelled { break }

                    let state = await task.state
                    if state != .connected { break }

                    guard let urlTask = await runtimeRegistry.urlTask(for: task.id) else { break }

                    let pingContext: WebSocketPingContext
                    if let onPing {
                        guard let admittedContext = await onPing(task, urlTask) else { break }
                        pingContext = admittedContext
                    } else {
                        guard let attempt = await task.nextConnectedPingAttempt() else { break }
                        pingContext = WebSocketPingContext(
                            attemptNumber: attempt,
                            dispatchedAt: .now
                        )
                        await eventHub.publish(.ping(pingContext), for: task.id)
                    }
                    do {
                        try await sendPing(urlTask, timeout: configuration.pongTimeout)
                        missedPongs = 0
                        let pongContext = WebSocketPongContext(
                            attemptNumber: pingContext.attemptNumber,
                            roundTrip: ContinuousClock.now - pingContext.dispatchedAt
                        )
                        if Task.isCancelled { break }
                        await onPong(task, urlTask, pongContext)
                    } catch is CancellationError {
                        break
                    } catch {
                        if Task.isCancelled { break }
                        missedPongs += 1
                        if missedPongs >= configuration.maxMissedPongs {
                            onPingTimeout(urlTask.taskIdentifier)
                            break
                        }
                        // Surface a failed heartbeat below the threshold as
                        // `.pingTimeout`, whatever its error, so observers see
                        // one event per missed pong. Silently swallowing
                        // unclassified errors hid mid-link failures (e.g.
                        // `URLError.badServerResponse` from a misbehaving proxy)
                        // until the missed-pong threshold tripped, which broke
                        // alerting on flaky paths. The manager's `onPingError`
                        // publishes nothing for a ping on a connection that the
                        // peer's close frame ended; it handles that close.
                        if let onPingError {
                            guard await onPingError(task, urlTask, .pingTimeout) else { break }
                        } else {
                            await eventHub.publish(.error(.pingTimeout), for: task.id)
                        }
                    }
                }
            }
        }

        await runtimeRegistry.setHeartbeatTask(heartbeatTask, workerID: workerID, for: task.id)
    }

    package func sendPing(_ urlTask: any WebSocketURLTask) async throws {
        // Be explicit about cancellation: the pong handler may never fire if
        // the underlying task is torn down (e.g. `sendPing(_:timeout:)` cancels
        // this subtask after a pingTimeout). Without a cancellation handler
        // the continuation leaks and the enclosing task group deadlocks.
        let gate = PingContinuationGate()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                Task {
                    let action = await gate.registerAndDispatch(
                        continuation,
                        beforeDispatch: beforeSendPingDispatch
                    ) {
                        urlTask.sendPing { error in
                            Task {
                                await gate.resume(with: error)
                            }
                        }
                    }
                    if case .cancelledBeforeRegistration = action {
                        continuation.resume(throwing: CancellationError())
                    }
                    afterSendPingDispatch?()
                }
            }
            try Task.checkCancellation()
        } onCancel: {
            Task {
                await gate.cancel()
            }
        }
    }

    package func sendPing(
        _ urlTask: any WebSocketURLTask,
        timeout: TimeInterval
    ) async throws {
        guard timeout.isFinite else { throw SchedulingTimeFailure.nonFiniteInterval }
        guard timeout > 0 else {
            try await sendPing(urlTask)
            return
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [self] in
                try await self.sendPing(urlTask)
            }
            group.addTask { [clock] in
                try await clock.sleep(forSeconds: timeout)
                throw WebSocketInternalError.pingTimeout
            }
            _ = try await group.next()
            group.cancelAll()
        }
    }

}
