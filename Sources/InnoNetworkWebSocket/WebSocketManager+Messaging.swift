import Foundation

extension WebSocketManager {
    public func send(_ task: WebSocketTask, message: Data) async throws(WebSocketError) {
        guard beginShutdownTrackedOperation() else {
            throw Self.managerShutdownError()
        }
        defer { finishShutdownTrackedOperation() }
        try await sendGuarded(task: task) { urlTask in
            try await urlTask.send(.data(message))
        }
    }

    public func send(_ task: WebSocketTask, string: String) async throws(WebSocketError) {
        guard beginShutdownTrackedOperation() else {
            throw Self.managerShutdownError()
        }
        defer { finishShutdownTrackedOperation() }
        try await sendGuarded(task: task) { urlTask in
            try await urlTask.send(.string(string))
        }
    }

    /// Reserves a send slot under `sendQueueLimit` from ``WebSocketMessagingPack``,
    /// dispatches the body, and releases the slot. Honours the configured
    /// ``WebSocketSendOverflowPolicy`` when the limit is exhausted.
    private func sendGuarded(
        task: WebSocketTask,
        _ body: @Sendable (any WebSocketURLTask) async throws -> Void
    ) async throws(WebSocketError) {
        let limit = configuration.sendQueueLimit
        guard let (generation, urlTask) = try await prepareSend(task: task, limit: limit) else { return }

        do {
            try await body(urlTask)
            await task.releaseSendSlot(generation: generation)
        } catch {
            await task.releaseSendSlot(generation: generation)
            // Transport failures previously escaped unmapped, so send(_:)
            // could throw raw URLError while ping(_:) threw WebSocketError.
            // Funnel everything through the shared mapper to keep the typed
            // channel exhaustive.
            throw Self.mapWebSocketError(error)
        }
    }

    /// Reserves a send and publishes overflow telemetry while holding the
    /// task lifecycle gate. The transport send itself remains outside the gate
    /// so terminal cleanup can cancel an in-flight network operation.
    private func prepareSend(
        task: WebSocketTask,
        limit: Int
    ) async throws(WebSocketError) -> (generation: Int, urlTask: any WebSocketURLTask)? {
        guard await acquireTaskLifecycleGate(taskID: task.id) else { throw WebSocketError.cancelled }
        defer { releaseTaskLifecycleGate(taskID: task.id) }

        let generation = await task.connectionGeneration
        guard let urlTask = await runtimeRegistry.urlTask(for: task.id),
            await isCurrentConnectedRuntime(task, generation: generation, urlTask: urlTask),
            let reserved = await task.tryReserveConnectedSendSlot(limit: limit)
        else {
            throw WebSocketError.disconnected(nil)
        }
        guard reserved else {
            switch configuration.sendQueueOverflowPolicy {
            case .fail:
                throw WebSocketError.sendQueueOverflow(limit: limit)
            case .dropNewest:
                await eventHub.publish(.sendDropped(limit: limit), for: task.id)
                return nil
            }
        }
        return (generation, urlTask)
    }

    /// Sends a ping on `task`'s connection and waits for its pong.
    ///
    /// Publishes `.ping` before the frame goes out and `.pong` when the pong
    /// arrives. Without a pong within the `pongTimeout` of
    /// ``WebSocketLivenessPack``, the call throws
    /// ``WebSocketError/pingTimeout``; a `pongTimeout` of `0` waits without a
    /// limit. A transport failure throws its mapped error. Either failure is
    /// published as a paired `.error(_:)` first.
    ///
    /// The wait also ends when the connection does — by the peer's close
    /// frame, a disconnect or a reconnect — with
    /// ``WebSocketError/disconnected(_:)``, and when the manager shuts down,
    /// with its shutdown error. Neither is published as an `.error(_:)`: the
    /// lifecycle reports how the connection ended. Once ``shutdown()`` has
    /// begun, a call that does not succeed throws the shutdown error, even
    /// when the session's invalidation failed its connection and ended the
    /// ping first.
    ///
    /// - Throws: ``WebSocketError/disconnected(_:)`` when `task` is not
    ///   connected, ``WebSocketError/connectionFailed(_:)`` once the manager
    ///   has shut down, and ``WebSocketError/cancelled`` when the calling task
    ///   is cancelled.
    public func ping(_ task: WebSocketTask) async throws(WebSocketError) {
        guard beginShutdownTrackedOperation() else {
            throw Self.managerShutdownError()
        }
        defer { finishShutdownTrackedOperation() }

        let wait = WebSocketExplicitPingWait()
        let (generation, urlTask, context) = try await preparePing(task, wait: wait)
        let result = await sendExplicitPing(on: urlTask, wait: wait)
        await runtimeRegistry.unregisterExplicitPing(wait, for: task.id)

        switch result {
        case .success:
            let pongContext = WebSocketPongContext(
                attemptNumber: context.attemptNumber,
                roundTrip: ContinuousClock.now - context.dispatchedAt
            )
            await publishPongIfCurrent(
                task: task,
                generation: generation,
                urlTask: urlTask,
                context: pongContext
            )
        case .failure(let error):
            // Shutdown marks the manager before it invalidates the session,
            // and invalidation fails the connection's pending receive and
            // ping. Either can end this ping before shutdown ends it, so the
            // mark, not the first to end the ping, decides the error.
            if isShutdown {
                throw Self.managerShutdownError()
            }
            // The registry ended the wait: the connection's runtime was torn
            // down. The lifecycle reports that end.
            if error is CancellationError, let endingError = wait.endingError {
                throw endingError
            }
            // The peer's close frame ended the connection first. Foundation
            // records it on the URL task before it fails the ping, and the
            // pong timeout can fire before that close is handled. The
            // lifecycle reports the close, so this is no ping error.
            if !(error is CancellationError), urlTask.closeCode != .invalid {
                throw WebSocketError.disconnected(nil)
            }
            let wsError = Self.mapWebSocketError(error)
            await publishPingErrorIfCurrent(
                task: task,
                generation: generation,
                urlTask: urlTask,
                error: wsError
            )
            throw wsError
        }
    }

    /// Sends the ping in a task of its own, which `wait` lets the registry
    /// cancel, and forwards the caller's cancellation to it.
    private func sendExplicitPing(
        on urlTask: any WebSocketURLTask,
        wait: WebSocketExplicitPingWait
    ) async -> Result<Void, any Error> {
        let coordinator = heartbeatCoordinator
        let pongTimeout = configuration.pongTimeout
        let pingTask = Task {
            try await coordinator.sendPing(urlTask, timeout: pongTimeout)
        }
        wait.attach(pingTask)
        return await withTaskCancellationHandler {
            await pingTask.result
        } onCancel: {
            pingTask.cancel()
        }
    }

    private func preparePing(
        _ task: WebSocketTask,
        wait: WebSocketExplicitPingWait
    ) async throws(WebSocketError) -> (Int, any WebSocketURLTask, WebSocketPingContext) {
        guard await acquireTaskLifecycleGate(taskID: task.id) else { throw WebSocketError.cancelled }
        defer { releaseTaskLifecycleGate(taskID: task.id) }

        let generation = await task.connectionGeneration
        guard let urlTask = await runtimeRegistry.urlTask(for: task.id),
            await isCurrentConnectedRuntime(task, generation: generation, urlTask: urlTask),
            let attempt = await task.nextConnectedPingAttempt()
        else {
            throw WebSocketError.disconnected(nil)
        }
        // A runtime torn down since the check above refuses the registration,
        // and so does shutdown, so every registered wait is ended by whatever
        // removes its runtime.
        guard await runtimeRegistry.registerExplicitPing(wait, for: task.id, urlTask: urlTask) else {
            throw isShutdown ? Self.managerShutdownError() : WebSocketError.disconnected(nil)
        }
        let context = WebSocketPingContext(attemptNumber: attempt, dispatchedAt: .now)
        await eventHub.publish(.ping(context), for: task.id)
        return (generation, urlTask, context)
    }

    private func publishPongIfCurrent(
        task: WebSocketTask,
        generation: Int,
        urlTask: any WebSocketURLTask,
        context: WebSocketPongContext
    ) async {
        guard await acquireTaskLifecycleGate(taskID: task.id) else { return }
        guard await isCurrentConnectedRuntime(task, generation: generation, urlTask: urlTask) else {
            releaseTaskLifecycleGate(taskID: task.id)
            return
        }
        let prepared = await runtimeRegistry.preparePongCallback(
            task,
            context: context
        )
        await eventHub.publish(.pong(context), for: task.id)
        releaseTaskLifecycleGate(taskID: task.id)

        // Snapshot the handler and attempt paired-event publication while the
        // runtime is still current, then let user code run outside the
        // lifecycle gate. A callback that disconnects cannot race ahead of the
        // publication attempt, and can still send, ping, or close.
        await runtimeRegistry.invokePreparedUserCallback(prepared)
    }

    /// Publishes a scheduled heartbeat ping only while its worker still owns
    /// the connected runtime. Holding the lifecycle gate makes the event occur
    /// entirely before a reconnect/terminal transition, or suppresses it when
    /// that transition won first.
    func admitHeartbeatPingIfCurrent(
        task: WebSocketTask,
        generation: Int,
        urlTask: any WebSocketURLTask
    ) async -> WebSocketPingContext? {
        guard await acquireTaskLifecycleGate(taskID: task.id) else { return nil }
        defer { releaseTaskLifecycleGate(taskID: task.id) }
        guard
            await isCurrentConnectedRuntime(
                task,
                generation: generation,
                urlTask: urlTask
            ),
            await runtimeRegistry.isCurrentHeartbeatWorker(for: task.id),
            let attempt = await task.nextConnectedPingAttempt()
        else { return nil }

        let context = WebSocketPingContext(
            attemptNumber: attempt,
            dispatchedAt: .now
        )
        await eventHub.publish(.ping(context), for: task.id)
        return context
    }

    /// Applies the same linearization boundary to a recoverable missed-pong
    /// notification. Cancellation-driven teardown is handled by the heartbeat
    /// loop itself; this check also suppresses transport errors that race a
    /// reconnect or terminal transition before cancellation becomes visible.
    ///
    /// - Returns: `false` when the heartbeat must stop: its runtime is no
    ///   longer current, or the ping failed because the peer's close frame
    ///   ended the connection.
    func publishHeartbeatErrorIfCurrent(
        task: WebSocketTask,
        generation: Int,
        urlTask: any WebSocketURLTask,
        error: WebSocketError
    ) async -> Bool {
        guard await acquireTaskLifecycleGate(taskID: task.id) else { return false }
        defer { releaseTaskLifecycleGate(taskID: task.id) }
        guard
            await isCurrentConnectedRuntime(
                task,
                generation: generation,
                urlTask: urlTask
            ),
            await runtimeRegistry.isCurrentHeartbeatWorker(for: task.id)
        else { return false }

        // A ping can fail on a connection whose close frame has arrived but
        // whose close is not handled yet: its pong timeout can fire in that
        // window, and Foundation sometimes fails such a ping (it usually
        // drops its handler, and the teardown cancels the heartbeat). Below
        // the missed-pong threshold it would be published as a missed pong,
        // an error in front of what can be a normal closure. Foundation
        // records the close on the URL task first, so a task that holds a
        // close code goes to the delegate-event queue, which reduces that
        // close exactly as it does for a ping timeout.
        guard urlTask.closeCode == .invalid else {
            handlePingTimeout(taskIdentifier: urlTask.taskIdentifier)
            return false
        }

        await eventHub.publish(.error(error), for: task.id)
        return true
    }

    /// Commits a heartbeat pong to the old event partition while holding the
    /// lifecycle gate, but invokes user code only after releasing it. Callback
    /// admission is atomic with heartbeat-worker identity validation in the
    /// registry: terminal cleanup either suppresses a detached worker or sees
    /// the admitted callback and avoids awaiting its own retry path.
    func publishHeartbeatPongIfCurrent(
        task: WebSocketTask,
        generation: Int,
        urlTask: any WebSocketURLTask,
        context: WebSocketPongContext
    ) async {
        guard await acquireTaskLifecycleGate(taskID: task.id) else { return }
        guard await isCurrentConnectedRuntime(task, generation: generation, urlTask: urlTask) else {
            releaseTaskLifecycleGate(taskID: task.id)
            return
        }
        let prepared = await runtimeRegistry.preparePongCallbackFromCurrentHeartbeatWorker(
            task,
            context: context
        )
        guard prepared.isCurrentWorker else {
            releaseTaskLifecycleGate(taskID: task.id)
            return
        }
        await eventHub.publish(.pong(context), for: task.id)
        releaseTaskLifecycleGate(taskID: task.id)
        await runtimeRegistry.invokePreparedUserCallback(prepared.callback)
    }

    /// Linearizes one receive-loop occurrence across both observation
    /// surfaces. Runtime detachment either wins before callback/event
    /// admission, or waits until the paired event has entered the bounded
    /// pipeline and the matching handler has been snapshotted.
    func publishReceiveEventIfCurrent(
        _ event: WebSocketEvent,
        task: WebSocketTask,
        generation: Int,
        urlTask: any WebSocketURLTask
    ) async {
        guard await acquireTaskLifecycleGate(taskID: task.id) else { return }
        guard
            await isCurrentConnectedRuntime(
                task,
                generation: generation,
                urlTask: urlTask
            )
        else {
            releaseTaskLifecycleGate(taskID: task.id)
            return
        }

        let prepared: WebSocketPreparedWorkerCallback
        switch event {
        case .message(let data):
            prepared = await runtimeRegistry.prepareMessageEventFromCurrentWorker(
                task,
                data: data
            )
        case .string(let string):
            prepared = await runtimeRegistry.prepareStringEventFromCurrentWorker(
                task,
                string: string
            )
        case .connected, .disconnected, .ping, .pong, .error, .sendDropped:
            releaseTaskLifecycleGate(taskID: task.id)
            return
        }

        guard prepared.isCurrentWorker else {
            releaseTaskLifecycleGate(taskID: task.id)
            return
        }
        await eventHub.publish(event, for: task.id)
        releaseTaskLifecycleGate(taskID: task.id)
        await runtimeRegistry.invokePreparedUserCallback(prepared.callback)
    }

    private func publishPingErrorIfCurrent(
        task: WebSocketTask,
        generation: Int,
        urlTask: any WebSocketURLTask,
        error: WebSocketError
    ) async {
        guard await acquireTaskLifecycleGate(taskID: task.id) else { return }
        defer { releaseTaskLifecycleGate(taskID: task.id) }
        guard await isCurrentConnectedRuntime(task, generation: generation, urlTask: urlTask) else { return }
        await eventHub.publish(.error(error), for: task.id)
    }

    func isCurrentConnectedRuntime(
        _ task: WebSocketTask,
        generation: Int,
        urlTask: any WebSocketURLTask
    ) async -> Bool {
        guard !isShutdown else { return false }
        guard let registeredTask = await runtimeRegistry.task(withId: task.id), registeredTask === task else {
            return false
        }
        guard let currentURLTask = await runtimeRegistry.urlTask(for: task.id), currentURLTask === urlTask else {
            return false
        }
        return await task.isConnected(generation: generation)
    }
}
