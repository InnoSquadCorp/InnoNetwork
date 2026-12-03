import Foundation

public actor WebSocketTask: Identifiable {
    /// Stable identifier for this logical WebSocket task.
    public nonisolated let id: String

    /// Endpoint URL used when the manager creates or retries the underlying transport task.
    public nonisolated let url: URL

    /// Optional WebSocket subprotocols advertised during the opening handshake.
    public let subprotocols: [String]?

    private var lifecycleState: WebSocketLifecycleState = .initial
    private var _attemptedReconnectCount: Int = 0
    private var _successfulReconnectCount: Int = 0
    private var _hasConnectedBefore = false
    private var _pingCounter: Int = 0
    private var _inFlightSends: Int = 0
    private var _error: WebSocketError?
    private var _closeCode: WebSocketCloseCode?
    private var _closeDisposition: WebSocketCloseDisposition?
    private var _reconnectWindowStartedAt: Duration?
    /// Reconnect budget that was in force when the current connection opened.
    /// Kept until the connection ends so a connection that drops before the
    /// stability interval can continue that budget.
    private var budgetBeforeCurrentConnection: ReconnectBudgetCarry?
    /// Explicit retry retires this handle permanently and creates a fresh
    /// task. Keeping the claim on the task actor makes the one-shot boundary
    /// atomic even when multiple retry calls race on the same owned task.
    private var explicitRetryClaimed = false
    private var ownerManagerID: UUID?

    /// Current public lifecycle state projected from the reducer-owned internal state.
    public var state: WebSocketState { lifecycleState.publicState }

    /// Reconnect attempts dispatched since the most recent successful
    /// connection (or task start). Includes the attempt currently in flight.
    ///
    /// The counter is incremented **before** the library checks
    /// `maxReconnectAttempts`, so observers polling this value during the
    /// transition into `.failed` may briefly see `maxReconnectAttempts + 1`
    /// — that single overshoot represents the rejected attempt that triggered
    /// the `.exceeded` decision. The counter resets to `0` whenever a
    /// connection becomes ready or `reset()` is called. If that connection
    /// drops again before the configured stability interval
    /// (``WebSocketReconnectPack``'s `stabilityInterval`) the earlier count
    /// is restored and keeps growing, so the counter measures attempts since
    /// the last connection that actually stayed up. Use this for "did we
    /// even try recently?" alarms.
    public var attemptedReconnectCount: Int { _attemptedReconnectCount }

    /// Cumulative number of reconnect attempts that successfully re-entered
    /// the `.connected` state for the lifetime of this task. The first
    /// connection never counts, even when its handshake had to be retried.
    /// Unlike ``attemptedReconnectCount`` this counter is **not** reset on
    /// each successful connection — it only resets when `reset()` is invoked.
    /// Use this for SLO dashboards that need "how flaky was this socket?".
    public var successfulReconnectCount: Int { _successfulReconnectCount }

    /// Number of `send(_:message:)` / `send(_:string:)` operations currently
    /// awaiting completion on this task. Used by the manager's send-queue
    /// guard to enforce `sendQueueLimit` from ``WebSocketMessagingPack``.
    public var inFlightSendCount: Int { _inFlightSends }

    /// Most recent lifecycle error, including terminal failures and caller-initiated close context.
    public var error: WebSocketError? { _error }

    /// Close code requested or observed by the current lifecycle, or `nil` while the socket is open.
    public var closeCode: WebSocketCloseCode? { _closeCode }

    /// Library-classified reason for the most recent close, observable after
    /// the task reaches `.disconnected` / `.failed`. `nil` until the task
    /// completes at least once. Values are stable across minor releases but
    /// new cases may be added (prefer `@unknown default`).
    public var closeDisposition: WebSocketCloseDisposition? { _closeDisposition }

    /// Whether automatic reconnect is currently allowed for this task.
    package var autoReconnectEnabled: Bool { lifecycleState.autoReconnectEnabled }

    /// Whether the task is waiting for a peer close acknowledgement after a caller-initiated close.
    package var awaitingCloseHandshake: Bool { lifecycleState.awaitingCloseHandshake }
    package var connectionGeneration: Int { lifecycleState.generation }
    package var currentLifecycleState: WebSocketLifecycleState { lifecycleState }

    package init(url: URL, subprotocols: [String]? = nil, id: String = UUID().uuidString) {
        self.id = id
        self.url = url
        self.subprotocols = subprotocols
    }

    @discardableResult
    package func updateState(_ newState: WebSocketState) -> WebSocketStateTransitionResult {
        let previousState = lifecycleState.publicState
        guard previousState.canTransition(to: newState) else {
            return .rejected(previous: previousState, next: newState)
        }

        lifecycleState = lifecycleState.replacingPublicState(newState)
        syncLifecycleMetadata()
        return .applied(previous: previousState, next: newState)
    }

    package func restoreStateForTesting(_ state: WebSocketState) {
        lifecycleState = lifecycleState.replacingPublicState(state)
        syncLifecycleMetadata()
    }

    @discardableResult
    package func applyLifecycleEvent(
        _ event: WebSocketLifecycleEvent,
        context: WebSocketLifecycleDecisionContext = .init()
    ) -> WebSocketLifecycleTransition {
        let previousGeneration = lifecycleState.generation
        let transition = WebSocketLifecycleReducer.reduce(
            state: lifecycleState,
            event: event,
            context: context
        )
        guard !transition.isIgnoredCallback else { return transition }
        lifecycleState = transition.state
        if lifecycleState.generation != previousGeneration
            || lifecycleState.publicState.isTerminal
        {
            _inFlightSends = 0
        }
        syncLifecycleMetadata()
        return transition
    }

    @discardableResult
    package func advanceConnectionGeneration() -> Int {
        let nextGeneration = lifecycleState.generation + 1
        lifecycleState = lifecycleState.replacingGeneration(nextGeneration)
        _inFlightSends = 0
        return nextGeneration
    }

    func incrementAttemptedReconnectCount() -> Int {
        _attemptedReconnectCount += 1
        lifecycleState = lifecycleState.withAttempt(_attemptedReconnectCount)
        return _attemptedReconnectCount
    }

    func incrementSuccessfulReconnectCount() {
        _successfulReconnectCount += 1
    }

    func setError(_ error: WebSocketError?) {
        _error = error
        lifecycleState = lifecycleState.withError(error)
    }

    func setCloseCode(_ closeCode: WebSocketCloseCode?) {
        _closeCode = closeCode
        lifecycleState = lifecycleState.withCloseCode(closeCode)
    }

    func setCloseDisposition(_ disposition: WebSocketCloseDisposition?) {
        _closeDisposition = disposition
        lifecycleState = lifecycleState.withCloseDisposition(disposition)
    }

    func resetAttemptedReconnectCount() {
        _attemptedReconnectCount = 0
        lifecycleState = lifecycleState.withAttempt(0)
    }

    /// Marks the start of a reconnect window if one is not already in flight.
    /// The reconnect coordinator stamps this on the first reconnect attempt
    /// after a clean connection and uses ``reconnectWindowStartedAt`` to
    /// enforce `maxTotalDuration` from ``WebSocketReconnectPack``.
    package func beginReconnectWindowIfNeeded(now: Duration) {
        if _reconnectWindowStartedAt == nil {
            _reconnectWindowStartedAt = now
        }
    }

    /// Clears the reconnect window stamp. Called after a successful reconnect
    /// or task ``reset()``.
    package func clearReconnectWindow() {
        _reconnectWindowStartedAt = nil
    }

    /// Whether a connection of this task has ever become ready. A later
    /// connection is a reconnect.
    package var hasConnectedBefore: Bool { _hasConnectedBefore }

    /// Records that a connection became ready at the monotonic instant
    /// `now`: clears the attempt counter and the reconnect window, and
    /// remembers what they were so
    /// ``settleReconnectBudget(now:stabilityInterval:)`` can restore them if
    /// the connection turns out not to be stable.
    package func noteConnectionOpened(at now: Duration) {
        _hasConnectedBefore = true
        budgetBeforeCurrentConnection = ReconnectBudgetCarry(
            attemptedReconnectCount: _attemptedReconnectCount,
            reconnectWindowStartedAt: _reconnectWindowStartedAt,
            openedAt: now
        )
        resetAttemptedReconnectCount()
        clearReconnectWindow()
    }

    /// Decides, when a connection has ended at the monotonic instant `now`,
    /// whether it lasted long enough to count as recovered. A connection
    /// that stayed open for at least `stabilityInterval` keeps the cleared
    /// budget. One that dropped sooner continues the budget that was in force
    /// before it opened, so repeated open-then-drop cycles consume the
    /// reconnect budget. An infinite interval is never reached.
    package func settleReconnectBudget(now: Duration, stabilityInterval: TimeInterval) {
        guard let carry = budgetBeforeCurrentConnection else { return }
        budgetBeforeCurrentConnection = nil
        let openSeconds = (now - carry.openedAt) / .seconds(1)
        guard stabilityInterval > 0, openSeconds < stabilityInterval else {
            return
        }
        _attemptedReconnectCount = carry.attemptedReconnectCount
        lifecycleState = lifecycleState.withAttempt(carry.attemptedReconnectCount)
        _reconnectWindowStartedAt = carry.reconnectWindowStartedAt
    }

    /// Monotonic instant at which the current reconnect window started.
    package var reconnectWindowStartedAt: Duration? { _reconnectWindowStartedAt }

    package func isConnecting(generation: Int) -> Bool {
        lifecycleState.generation == generation && lifecycleState.publicState == .connecting
    }

    package func isConnected(generation: Int) -> Bool {
        lifecycleState.generation == generation && lifecycleState.publicState == .connected
    }

    /// Assigns this task to its creating manager. Manager-created tasks are
    /// assigned before connection admission, and an already-owned task cannot
    /// be handed to a different manager after terminal cleanup.
    package func assignOwnerIfUnowned(_ managerID: UUID) -> Bool {
        if let ownerManagerID {
            return ownerManagerID == managerID
        }
        ownerManagerID = managerID
        return true
    }

    /// Returns the terminal outcome to replay to an observer that subscribes
    /// after this task finished.
    ///
    /// The outcome is derived from the final lifecycle state rather than kept
    /// in a manager-side table whose memory would grow with every finished
    /// task. The reducer never leaves a terminal state and ownership is never
    /// reassigned, so a non-`nil` result stays the same for this handle.
    ///
    /// - Parameter managerID: The manager asking to replay the outcome.
    /// - Returns: The event the terminal transition published, or `nil` while
    ///   the task is not terminal or when `managerID` does not own it.
    package func terminalEvent(ownedBy managerID: UUID) -> WebSocketEvent? {
        guard ownerManagerID == managerID else { return nil }
        return lifecycleState.terminalEvent
    }

    /// Claims the single explicit retry allowed for this terminal handle.
    /// Automatic reconnect does not use this path and continues to advance the
    /// generation on the same task.
    package func claimExplicitRetry(requestingManagerID managerID: UUID) -> Bool {
        guard lifecycleState.publicState.isTerminal, !explicitRetryClaimed else {
            return false
        }
        guard assignOwnerIfUnowned(managerID) else { return false }
        explicitRetryClaimed = true
        return true
    }

    /// Atomically reserves a send slot if one is available. Returns true if
    /// the slot was reserved (caller must pair with ``releaseSendSlot()``);
    /// returns false if the queue is at `limit`.
    package func tryReserveSendSlot(limit: Int) -> Bool {
        guard _inFlightSends < limit else { return false }
        _inFlightSends += 1
        return true
    }

    /// Atomically checks the lifecycle state and reserves a send slot.
    ///
    /// Returns `nil` when the task is not connected, `false` when the send
    /// queue is full, and `true` when a slot was reserved.
    package func tryReserveConnectedSendSlot(limit: Int) -> Bool? {
        guard lifecycleState.publicState == .connected else { return nil }
        guard _inFlightSends < limit else { return false }
        _inFlightSends += 1
        return true
    }

    /// Releases a send slot previously reserved by ``tryReserveSendSlot(limit:)``.
    /// When `generation` is supplied, a completion from an older transport is
    /// ignored instead of decrementing a retried generation's queue depth.
    package func releaseSendSlot(generation: Int? = nil) {
        // Terminal handles are immutable snapshots. Their final queue depth is
        // zero even if a cancelled transport send completes after retirement.
        guard !lifecycleState.publicState.isTerminal else { return }
        if let generation, generation != lifecycleState.generation {
            return
        }
        if _inFlightSends > 0 {
            _inFlightSends -= 1
        }
    }

    /// Returns the next monotonic ping sequence number for this task's
    /// current connection. Reset to 0 whenever a new connection becomes
    /// ready (and on `reset()`) so consumers can tell heartbeat attempts
    /// within a single connection apart.
    func incrementPingCounter() -> Int {
        _pingCounter += 1
        return _pingCounter
    }

    /// Returns the next ping attempt number only while the socket is connected.
    /// No counter side effect is applied for closing, terminal, or pre-open states.
    package func nextConnectedPingAttempt() -> Int? {
        guard lifecycleState.publicState == .connected else { return nil }
        _pingCounter += 1
        return _pingCounter
    }

    func resetPingCounter() {
        _pingCounter = 0
    }

    func setAutoReconnectEnabled(_ enabled: Bool) {
        lifecycleState = lifecycleState.withAutoReconnectEnabled(enabled)
    }

    func beginManualDisconnect(error: WebSocketError?) {
        let closeCode = lifecycleState.closeCode ?? .normalClosure
        lifecycleState = .disconnecting(
            generation: lifecycleState.generation,
            attempt: lifecycleState.attempt,
            manualDisconnect: WebSocketManualDisconnect(closeCode: closeCode, error: error)
        )
    }

    func completeManualDisconnect() -> WebSocketError? {
        lifecycleState.manualDisconnect?.error
    }

    func clearManualDisconnectState() {
        if case .disconnecting(let generation, let attempt, let manualDisconnect) = lifecycleState {
            lifecycleState = .disconnected(
                generation: generation,
                attempt: attempt,
                autoReconnect: false,
                closeCode: manualDisconnect.closeCode,
                disposition: nil,
                error: nil
            )
            _closeCode = manualDisconnect.closeCode
            _closeDisposition = nil
            _error = nil
        }
    }

    func isClientInitiatedCloseFlow() -> Bool {
        lifecycleState.awaitingCloseHandshake
    }

    func reset() {
        lifecycleState = .idle(
            generation: lifecycleState.generation,
            attempt: 0,
            autoReconnect: true
        )
        _attemptedReconnectCount = 0
        _successfulReconnectCount = 0
        _hasConnectedBefore = false
        _pingCounter = 0
        _inFlightSends = 0
        _error = nil
        _closeCode = nil
        _closeDisposition = nil
        _reconnectWindowStartedAt = nil
        budgetBeforeCurrentConnection = nil
    }

    private func syncLifecycleMetadata() {
        _error = lifecycleState.error
        _closeCode = lifecycleState.closeCode
        _closeDisposition = lifecycleState.closeDisposition
    }
}


extension WebSocketTask: Hashable {
    public nonisolated static func == (lhs: WebSocketTask, rhs: WebSocketTask) -> Bool {
        lhs.id == rhs.id
    }

    public nonisolated func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

/// The reconnect budget in force when a connection opened, kept so a
/// connection that does not stay open can continue it.
private struct ReconnectBudgetCarry: Sendable {
    let attemptedReconnectCount: Int
    let reconnectWindowStartedAt: Duration?
    /// Monotonic instant at which the connection became ready. Wall-clock
    /// corrections must not decide whether it stayed up long enough.
    let openedAt: Duration
}
