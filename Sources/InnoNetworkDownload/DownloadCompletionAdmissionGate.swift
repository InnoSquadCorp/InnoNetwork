import Foundation
import os

/// Linearizes synchronous URLSession completion staging with destructive
/// manager lifecycle operations for one logical task id.
///
/// Foundation owns the temporary download URL only for the delegate callback,
/// so staging cannot hop to an actor. This lock-backed gate lets the delegate
/// claim that synchronous interval while async cancel/shutdown callers wait via
/// continuations instead of blocking a cooperative executor thread.
package final class DownloadCompletionAdmissionGate: Sendable {
    private struct AttemptKey: Hashable, Sendable {
        let taskID: String
        let taskIdentifier: Int?

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.taskID == rhs.taskID && lhs.taskIdentifier == rhs.taskIdentifier
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(taskID)
            hasher.combine(taskIdentifier)
        }
    }

    private enum Phase: Equatable, Sendable {
        case open
        /// The inactivity watchdog is deciding whether to cancel this
        /// attempt. Until it commits or releases the reservation, the attempt
        /// keeps the completion admission it had: an explicitly opened one is
        /// admitted, one never opened is admitted unless the task closes
        /// unknown attempts.
        case reserved(explicitlyOpened: Bool)
        case staging
        case closed
    }

    private struct State: Sendable {
        /// Each task's attempts by concrete URLSession identifier, grouped by
        /// task so that judging one task never scans the attempts of every
        /// task the manager ran.
        var attempts: [String: [Int?: Phase]] = [:]
        /// Attempts that ``reserveAttempt(taskID:taskIdentifier:)`` moved to
        /// `.reserved` and that the watchdog has not yet committed or
        /// released. Such a reservation commits only while the attempt is
        /// still `.reserved`: once its completion stages, a journal closes
        /// it, another command's claim closes it or its delivered completion
        /// retires it, that outcome or command owns the attempt. The entry
        /// itself stays until the watchdog commits or releases, so the gate
        /// can still tell such an attempt from one that was closed before it
        /// was reserved, and no other sweep reserves it meanwhile.
        var heldReservations = Set<AttemptKey>()
        var journaledTaskIDs = Set<String>()
        /// Once a destructive lifecycle wins, previously unknown attempts for
        /// that logical id remain closed. A newly-created retry/resume attempt
        /// must be opened explicitly by its concrete URLSession identifier, so
        /// a late callback from the retired attempt cannot become authoritative
        /// merely because the logical task id was reused.
        var closesUnknownAttemptsForTaskIDs = Set<String>()
        var destructiveWaiters: [String: [CheckedContinuation<Bool, Never>]] = [:]
        var observationWaiters: [String: [CheckedContinuation<Bool, Never>]] = [:]

        subscript(phase key: AttemptKey) -> Phase? {
            get { attempts[key.taskID]?[key.taskIdentifier] }
            set {
                attempts[key.taskID, default: [:]][key.taskIdentifier] = newValue
                if attempts[key.taskID]?.isEmpty == true {
                    attempts[key.taskID] = nil
                }
            }
        }
    }

    private enum ClaimAction {
        case resume(Bool)
        case wait
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    package init() {}

    /// Opens one concrete URLSession attempt. This is the only operation that
    /// can admit a new attempt after a pause/cancel/retry has closed the prior
    /// generation for the same logical task id.
    package func openAttempt(taskID: String, taskIdentifier: Int) {
        guard !taskID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        state.withLock { state in
            guard !state.journaledTaskIDs.contains(taskID) else { return }
            state[phase: AttemptKey(taskID: taskID, taskIdentifier: taskIdentifier)] = .open
        }
    }

    /// Claims the delegate's synchronous ownership-transfer interval.
    package func beginStaging(
        taskID: String,
        taskIdentifier: Int? = nil
    ) -> Bool {
        guard !taskID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return state.withLock { state in
            guard !state.journaledTaskIDs.contains(taskID) else { return false }
            let key = AttemptKey(taskID: taskID, taskIdentifier: taskIdentifier)
            guard Self.admitsCompletion(phase: state[phase: key], taskID: taskID, state: state) else {
                return false
            }
            state[phase: key] = .staging
            return true
        }
    }

    /// Completes synchronous staging and releases lifecycle waiters. `true`
    /// means the deterministic journal now owns the payload.
    package func finishStaging(
        taskID: String,
        taskIdentifier: Int? = nil,
        journaled: Bool
    ) {
        let result = state.withLock {
            state -> (
                [CheckedContinuation<Bool, Never>],
                [CheckedContinuation<Bool, Never>],
                Bool
            ) in
            let key = AttemptKey(taskID: taskID, taskIdentifier: taskIdentifier)
            guard case .some(.staging) = state[phase: key] else {
                return ([], [], state.journaledTaskIDs.contains(taskID))
            }
            state[phase: key] = .closed
            if journaled {
                state.journaledTaskIDs.insert(taskID)
            }
            guard !Self.hasStagingAttempt(taskID: taskID, state: state) else {
                return ([], [], state.journaledTaskIDs.contains(taskID))
            }
            let destructiveWaiters = state.destructiveWaiters.removeValue(forKey: taskID) ?? []
            let hasJournal = state.journaledTaskIDs.contains(taskID)
            return (
                destructiveWaiters,
                state.observationWaiters.removeValue(forKey: taskID) ?? [],
                hasJournal
            )
        }
        for waiter in result.0 {
            waiter.resume(returning: !result.2)
        }
        for waiter in result.1 {
            waiter.resume(returning: result.2)
        }
    }

    /// Waits for any in-progress delegate stage, then atomically closes future
    /// completion admission. Returns `false` when an existing journal won.
    ///
    /// The claim closes every attempt of the task, a reserved one included,
    /// so it also ends any reservation the inactivity watchdog holds; that
    /// reservation can then no longer commit.
    package func claimDestructiveLifecycle(taskID: String) async -> Bool {
        await withCheckedContinuation { continuation in
            let action = state.withLock { state -> ClaimAction in
                state.closesUnknownAttemptsForTaskIDs.insert(taskID)
                for (taskIdentifier, phase) in state.attempts[taskID] ?? [:] {
                    switch phase {
                    case .open, .reserved:
                        state.attempts[taskID]?[taskIdentifier] = .closed
                    case .staging, .closed:
                        break
                    }
                }
                if state.journaledTaskIDs.contains(taskID) {
                    return .resume(false)
                }
                if Self.hasStagingAttempt(taskID: taskID, state: state) {
                    state.destructiveWaiters[taskID, default: []].append(continuation)
                    return .wait
                }
                return .resume(true)
            }
            if case .resume(let admitted) = action {
                continuation.resume(returning: admitted)
            }
        }
    }

    /// Reserves one concrete attempt for cancellation by the inactivity
    /// watchdog, without closing its completion admission.
    ///
    /// A watchdog that closed admission first and then re-validated would
    /// refuse a file that finishes in between, and Foundation deletes a file
    /// whose staging was refused. While the attempt is reserved, its
    /// completion is staged as usual and
    /// ``commitReservation(taskID:taskIdentifier:)`` then fails, so the
    /// watchdog can still back out. The commit fails the same way once a
    /// journal or another command's claim has closed the reserved attempt.
    ///
    /// - Returns: `false` when a journal owns the task, a completion is
    ///   being staged, or another sweep holds the reservation, also after
    ///   the attempt it reserved was closed or retired. `true` otherwise,
    ///   including for an attempt whose admission is already closed and that
    ///   has nothing left to protect; the caller must then either commit or
    ///   release.
    package func reserveAttempt(taskID: String, taskIdentifier: Int) -> Bool {
        state.withLock { state in
            guard !state.journaledTaskIDs.contains(taskID),
                !Self.hasStagingAttempt(taskID: taskID, state: state)
            else {
                return false
            }
            let key = AttemptKey(taskID: taskID, taskIdentifier: taskIdentifier)
            // A sweep that took over a held reservation would release it, and
            // the sweep that made it would then commit an attempt that no
            // longer looks reserved.
            guard !state.heldReservations.contains(key) else { return false }
            switch state[phase: key] {
            case .some(.reserved):
                return false
            case .some(.open):
                state[phase: key] = .reserved(explicitlyOpened: true)
                state.heldReservations.insert(key)
            case nil where !state.closesUnknownAttemptsForTaskIDs.contains(taskID):
                state[phase: key] = .reserved(explicitlyOpened: false)
                state.heldReservations.insert(key)
            default:
                // Admission is closed already, so the attempt can deliver
                // nothing that a cancellation would lose.
                break
            }
            return true
        }
    }

    /// Commits a reservation: closes completion admission for the reserved
    /// attempt and for every attempt of the task that was never opened, as
    /// ``claimDestructiveLifecycle(taskID:)`` does, while an attempt opened
    /// later keeps its own.
    ///
    /// - Returns: `false`, changing nothing, when a journal owns the task, a
    ///   completion is being staged, or the reserved attempt left the
    ///   reservation: its completion staged or was discarded, a journal or
    ///   another command's claim closed it, or its admission was opened
    ///   again. The caller then releases the reservation and does not cancel.
    ///   An attempt whose admission was already closed when it was reserved
    ///   commits, as it has nothing left to protect.
    package func commitReservation(taskID: String, taskIdentifier: Int) -> Bool {
        state.withLock { state in
            guard !state.journaledTaskIDs.contains(taskID),
                !Self.hasStagingAttempt(taskID: taskID, state: state)
            else {
                return false
            }
            let key = AttemptKey(taskID: taskID, taskIdentifier: taskIdentifier)
            let phase = state[phase: key]
            if state.heldReservations.contains(key) {
                // A closed admission here is not this reservation's doing:
                // the outcome or command that closed it owns the attempt.
                guard case .some(.reserved) = phase else { return false }
                state.heldReservations.remove(key)
                state[phase: key] = .closed
            } else if Self.admitsCompletion(phase: phase, taskID: taskID, state: state) {
                return false
            }
            state.closesUnknownAttemptsForTaskIDs.insert(taskID)
            return true
        }
    }

    /// Gives a reserved attempt back the completion admission it had before
    /// ``reserveAttempt(taskID:taskIdentifier:)``. An attempt that left the
    /// reservation meanwhile, by staging its completion or because another
    /// lifecycle command closed it, is left as it is.
    package func releaseReservation(taskID: String, taskIdentifier: Int) {
        state.withLock { state in
            let key = AttemptKey(taskID: taskID, taskIdentifier: taskIdentifier)
            state.heldReservations.remove(key)
            guard case .some(.reserved(let explicitlyOpened)) = state[phase: key] else { return }
            state[phase: key] = explicitlyOpened ? .open : nil
        }
    }

    /// Observes whether synchronous staging established a journal without
    /// closing admission for a future retry attempt.
    package func hasJournalAfterStaging(taskID: String) async -> Bool {
        await withCheckedContinuation { continuation in
            let action = state.withLock { state -> ClaimAction in
                if state.journaledTaskIDs.contains(taskID) {
                    return .resume(true)
                }
                if Self.hasStagingAttempt(taskID: taskID, state: state) {
                    state.observationWaiters[taskID, default: []].append(continuation)
                    return .wait
                }
                return .resume(false)
            }
            if case .resume(let hasJournal) = action {
                continuation.resume(returning: hasJournal)
            }
        }
    }

    /// Registers journal evidence discovered from disk rather than the current
    /// process's delegate callback.
    package func registerJournal(taskID: String) {
        let waiters = state.withLock {
            state -> ([CheckedContinuation<Bool, Never>], [CheckedContinuation<Bool, Never>]) in
            state.journaledTaskIDs.insert(taskID)
            for (taskIdentifier, phase) in state.attempts[taskID] ?? [:] where phase != .staging {
                state.attempts[taskID]?[taskIdentifier] = .closed
            }
            guard !Self.hasStagingAttempt(taskID: taskID, state: state) else {
                return ([], [])
            }
            return (
                state.destructiveWaiters.removeValue(forKey: taskID) ?? [],
                state.observationWaiters.removeValue(forKey: taskID) ?? []
            )
        }
        for waiter in waiters.0 {
            waiter.resume(returning: false)
        }
        for waiter in waiters.1 {
            waiter.resume(returning: true)
        }
    }

    /// Removes completed/discarded journal ownership. Previously retired
    /// attempts remain closed; a later retry/resume is admitted only after
    /// ``openAttempt(taskID:taskIdentifier:)`` registers its concrete attempt.
    package func release(taskID: String) {
        let waiters = state.withLock {
            state -> ([CheckedContinuation<Bool, Never>], [CheckedContinuation<Bool, Never>]) in
            state.journaledTaskIDs.remove(taskID)
            guard !Self.hasStagingAttempt(taskID: taskID, state: state) else {
                return ([], [])
            }
            return (
                state.destructiveWaiters.removeValue(forKey: taskID) ?? [],
                state.observationWaiters.removeValue(forKey: taskID) ?? []
            )
        }
        for waiter in waiters.0 {
            waiter.resume(returning: true)
        }
        for waiter in waiters.1 {
            waiter.resume(returning: false)
        }
    }

    /// Forgets a task that left the manager for good, so a long-lived
    /// manager does not keep the admission of every task it ever ran.
    ///
    /// A completion that still arrives for the task is then admitted like
    /// one for any unknown task: the manager finds no task for it and
    /// discards its file, and a journal staged just before the process ends
    /// has no record, so the next launch removes it. A task that a completion
    /// is being staged for, that a journal owns, or that a lifecycle command
    /// waits for, is kept.
    package func forget(taskID: String) {
        state.withLock { state in
            guard !state.journaledTaskIDs.contains(taskID),
                !Self.hasStagingAttempt(taskID: taskID, state: state),
                state.destructiveWaiters[taskID]?.isEmpty ?? true,
                state.observationWaiters[taskID]?.isEmpty ?? true
            else { return }
            state.attempts[taskID] = nil
            state.heldReservations = state.heldReservations.filter { $0.taskID != taskID }
            state.closesUnknownAttemptsForTaskIDs.remove(taskID)
            state.destructiveWaiters[taskID] = nil
            state.observationWaiters[taskID] = nil
        }
    }

    /// Drops the record of one attempt whose completion the manager
    /// discarded because no task owns it, such as a late completion of a task
    /// the gate forgot. Admitting that completion recorded the attempt again.
    /// An attempt that a start opened for such a task is recorded too when
    /// the gate could not forget the task at that moment, because another
    /// completion of it was being staged; no lifecycle command closes that
    /// attempt any more.
    ///
    /// URLSession delivers one completion per attempt, so an attempt that
    /// delivered has nothing left to admit or refuse, whether it is closed,
    /// still open or reserved by the watchdog. Only that attempt goes: a
    /// stage in progress, the task's journal, its other attempts and its
    /// refusal of unknown attempts are kept.
    ///
    /// A reservation the watchdog holds on the attempt stays held. The
    /// delivered completion owns the attempt now, so the reservation can no
    /// longer commit, and ``commitReservation(taskID:taskIdentifier:)`` tells
    /// that only from the entry: without it, an attempt missing from a task
    /// that refuses unknown attempts reads as one that was closed before it
    /// was reserved, which commits. The watchdog's release drops the entry.
    package func retireDeliveredAttempt(taskID: String, taskIdentifier: Int) {
        state.withLock { state in
            let key = AttemptKey(taskID: taskID, taskIdentifier: taskIdentifier)
            guard let phase = state[phase: key], phase != .staging else { return }
            state[phase: key] = nil
        }
    }

    /// Visible for tests: whether the gate keeps any admission state for
    /// `taskID`.
    package func tracksAdmission(taskID: String) -> Bool {
        state.withLock { state in
            state.attempts[taskID] != nil
                || state.closesUnknownAttemptsForTaskIDs.contains(taskID)
                || state.journaledTaskIDs.contains(taskID)
        }
    }

    /// Visible for tests: how many lifecycle callers wait for a stage of
    /// `taskID` in progress, to claim the task or to learn whether the stage
    /// established a journal.
    package func stageWaiterCount(taskID: String) -> Int {
        state.withLock { state in
            (state.destructiveWaiters[taskID]?.count ?? 0)
                + (state.observationWaiters[taskID]?.count ?? 0)
        }
    }

    /// Whether an attempt in `phase` may stage its completion. A reserved
    /// attempt is admitted exactly as it was before the reservation.
    private static func admitsCompletion(phase: Phase?, taskID: String, state: State) -> Bool {
        switch phase {
        case .some(.open), .some(.reserved(explicitlyOpened: true)):
            return true
        case nil, .some(.reserved(explicitlyOpened: false)):
            return !state.closesUnknownAttemptsForTaskIDs.contains(taskID)
        case .some(.staging), .some(.closed):
            return false
        }
    }

    private static func hasStagingAttempt(taskID: String, state: State) -> Bool {
        state.attempts[taskID]?.values.contains(.staging) ?? false
    }
}
