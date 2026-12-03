import Foundation

extension WebSocketManager {
    /// Sets a callback that runs when a socket connects.
    public func setOnConnectedHandler(_ callback: (@Sendable (WebSocketTask, String?) async -> Void)?) async {
        guard !isShutdown else { return }
        await runtimeRegistry.setOnConnected(callback)
    }

    /// Sets a callback that runs when a socket disconnects.
    public func setOnDisconnectedHandler(
        _ callback: (@Sendable (WebSocketTask, WebSocketError?) async -> Void)?
    ) async {
        guard !isShutdown else { return }
        await runtimeRegistry.setOnDisconnected(callback)
    }

    /// Sets a callback that runs when binary message data is received.
    public func setOnMessageHandler(_ callback: (@Sendable (WebSocketTask, Data) async -> Void)?) async {
        guard !isShutdown else { return }
        await runtimeRegistry.setOnMessage(callback)
    }

    /// Sets a callback that runs when a text message is received.
    public func setOnStringHandler(_ callback: (@Sendable (WebSocketTask, String) async -> Void)?) async {
        guard !isShutdown else { return }
        await runtimeRegistry.setOnString(callback)
    }

    /// Sets a callback that runs when an operational WebSocket error occurs.
    public func setOnErrorHandler(_ callback: (@Sendable (WebSocketTask, WebSocketError) async -> Void)?) async {
        guard !isShutdown else { return }
        await runtimeRegistry.setOnError(callback)
    }

    /// Sets a callback that runs when a ping's paired pong is observed.
    public func setOnPongHandler(_ callback: (@Sendable (WebSocketTask, WebSocketPongContext) async -> Void)?) async {
        guard !isShutdown else { return }
        await runtimeRegistry.setOnPong(callback)
    }

    public func task(withId id: String) async -> WebSocketTask? {
        await runtimeRegistry.task(withId: id)
    }

    public func allTasks() async -> [WebSocketTask] {
        await runtimeRegistry.allTasks()
    }

    public func activeTasks() async -> [WebSocketTask] {
        var result: [WebSocketTask] = []
        for task in await runtimeRegistry.allTasks() {
            let state = await task.state
            if state == .connected || state == .connecting || state == .reconnecting {
                result.append(task)
            }
        }
        return result
    }

    func runtimeTaskIdentifier(for task: WebSocketTask) async -> Int? {
        await runtimeRegistry.taskIdentifier(for: task.id)
    }

    func listenerCount(for task: WebSocketTask) async -> Int {
        await eventHub.listenerCount(taskID: task.id)
    }

    /// Adds a module-owned event listener for a socket task.
    ///
    /// A listener added while the task is live joins the task's event
    /// partition and receives its events, ending with the single terminal
    /// outcome. A listener added after a task this manager owns became
    /// `.disconnected` or `.failed` receives that terminal outcome once,
    /// asynchronously, and does not join the partition, so the returned
    /// subscription has nothing to remove. The outcome is derived from the
    /// task's final state as described in ``events(for:)``.
    ///
    /// A task owned by another manager, or a call made after ``shutdown()``
    /// began, returns an inert subscription and delivers nothing.
    func addEventListener(
        for task: WebSocketTask,
        listener: @escaping @Sendable (WebSocketEvent) async -> Void
    ) async -> WebSocketEventSubscription {
        let inertSubscription = WebSocketEventSubscription(taskId: task.id, listenerID: UUID())
        guard beginShutdownTrackedOperation() else { return inertSubscription }
        defer { finishShutdownTrackedOperation() }
        let registrationAdmitted = beginEventConsumerRegistration(taskID: task.id)
        defer {
            if registrationAdmitted { finishEventConsumerRegistration(taskID: task.id) }
        }
        switch await eventObservation(for: task, registrationAdmitted: registrationAdmitted) {
        case .live:
            let listenerID = await eventHub.addListener(taskID: task.id, listener: listener)
            return WebSocketEventSubscription(taskId: task.id, listenerID: listenerID)
        case .terminal(let terminalEvent):
            // Detached like the event hub's own delivery, so the listener
            // inherits no caller context and this call does not wait for it.
            Task.detached {
                await listener(terminalEvent)
            }
            return inertSubscription
        case .unavailable:
            return inertSubscription
        }
    }

    /// Removes a module-owned event listener using its subscription token.
    func removeEventListener(_ subscription: WebSocketEventSubscription) async {
        await eventHub.removeListener(taskID: subscription.taskId, listenerID: subscription.listenerID)
    }

    /// Creates an `AsyncStream` of WebSocket events for a task.
    ///
    /// While the task is live, the stream joins the task's bounded event
    /// partition. It receives the events published after this call and
    /// finishes after the task's terminal outcome.
    ///
    /// For a task this manager owns that is already terminal, the stream
    /// yields that terminal outcome once and then finishes: `.error(_:)` for a
    /// `.failed` task and `.disconnected(_:)` for a `.disconnected` task. The
    /// event is derived from the task's final state and error, so it matches
    /// what the lifecycle published to the consumers attached at that time.
    /// This makes a failure that finishes the task inside
    /// ``connect(url:subprotocols:)`` observable, such as a URL rejected by
    /// admission or `permessageDeflateEnabled` on the URLSession transport.
    /// A consumer that was attached when the task ended receives the outcome
    /// once through the live publication and is never sent the replay.
    ///
    /// For a task owned by another manager, and for every call made after
    /// ``shutdown()`` began, the returned stream finishes without events.
    public func events(for task: WebSocketTask) async -> AsyncStream<WebSocketEvent> {
        guard beginShutdownTrackedOperation() else { return Self.finishedEventStream(replaying: nil) }
        defer { finishShutdownTrackedOperation() }
        let registrationAdmitted = beginEventConsumerRegistration(taskID: task.id)
        defer {
            if registrationAdmitted { finishEventConsumerRegistration(taskID: task.id) }
        }
        switch await eventObservation(for: task, registrationAdmitted: registrationAdmitted) {
        case .live:
            return await eventHub.stream(for: task.id)
        case .terminal(let terminalEvent):
            return Self.finishedEventStream(replaying: terminalEvent)
        case .unavailable:
            return Self.finishedEventStream(replaying: nil)
        }
    }

    /// How a consumer that subscribes now observes a task.
    private enum EventObservation {
        /// Join the task's live event partition.
        case live
        /// The task already finished. Deliver this outcome to the new
        /// consumer alone.
        case terminal(WebSocketEvent)
        /// The task cannot be observed through this manager.
        case unavailable
    }

    /// Decides how a consumer that subscribes now observes `task`.
    ///
    /// Call this inside the consumer registration window that
    /// `beginEventConsumerRegistration(taskID:)` opens. A terminal transaction
    /// sets the terminal state first, then closes registration admission and
    /// waits for open windows before it publishes its outcome. A `.live`
    /// decision is therefore registered in time for that publication, and a
    /// consumer that checks later sees the terminal state and receives the
    /// replay instead. Registration admission is closed only while a terminal
    /// task is being retired, so a refused window can still replay.
    private func eventObservation(
        for task: WebSocketTask,
        registrationAdmitted: Bool
    ) async -> EventObservation {
        if let terminalEvent = await task.terminalEvent(ownedBy: runtimeRegistry.callbackContextID) {
            return .terminal(terminalEvent)
        }
        guard registrationAdmitted,
            let registeredTask = await runtimeRegistry.task(withId: task.id),
            registeredTask === task
        else {
            return .unavailable
        }
        return .live
    }

    private static func finishedEventStream(
        replaying terminalEvent: WebSocketEvent?
    ) -> AsyncStream<WebSocketEvent> {
        AsyncStream { continuation in
            if let terminalEvent {
                continuation.yield(terminalEvent)
            }
            continuation.finish()
        }
    }
}
