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
        var phases: [AttemptKey: Phase] = [:]
        /// Attempts that ``reserveAttempt(taskID:taskIdentifier:)`` moved to
        /// `.reserved` and that the watchdog has not yet committed or
        /// released. Such a reservation commits only while the attempt is
        /// still `.reserved`: once its completion stages, a journal closes it
        /// or another command's claim closes it, that outcome or command owns
        /// the attempt.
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
            state.phases[
                AttemptKey(taskID: taskID, taskIdentifier: taskIdentifier)
            ] = .open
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
            guard Self.admitsCompletion(phase: state.phases[key], taskID: taskID, state: state) else {
                return false
            }
            state.phases[key] = .staging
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
            guard case .some(.staging) = state.phases[key] else {
                return ([], [], state.journaledTaskIDs.contains(taskID))
            }
            state.phases[key] = .closed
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
                for (key, phase) in state.phases where key.taskID == taskID {
                    switch phase {
                    case .open, .reserved:
                        state.phases[key] = .closed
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
    ///   being staged, or another sweep holds the reservation. `true`
    ///   otherwise, including for an attempt whose admission is already
    ///   closed and that has nothing left to protect; the caller must then
    ///   either commit or release.
    package func reserveAttempt(taskID: String, taskIdentifier: Int) -> Bool {
        state.withLock { state in
            guard !state.journaledTaskIDs.contains(taskID),
                !Self.hasStagingAttempt(taskID: taskID, state: state)
            else {
                return false
            }
            let key = AttemptKey(taskID: taskID, taskIdentifier: taskIdentifier)
            switch state.phases[key] {
            case .some(.reserved):
                return false
            case .some(.open):
                state.phases[key] = .reserved(explicitlyOpened: true)
                state.heldReservations.insert(key)
            case nil where !state.closesUnknownAttemptsForTaskIDs.contains(taskID):
                state.phases[key] = .reserved(explicitlyOpened: false)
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
    ///   reservation: its completion staged, a journal or another command's
    ///   claim closed it, or its admission was opened again. The caller then
    ///   releases the reservation and does not cancel. An attempt whose
    ///   admission was already closed when it was reserved commits, as it has
    ///   nothing left to protect.
    package func commitReservation(taskID: String, taskIdentifier: Int) -> Bool {
        state.withLock { state in
            guard !state.journaledTaskIDs.contains(taskID),
                !Self.hasStagingAttempt(taskID: taskID, state: state)
            else {
                return false
            }
            let key = AttemptKey(taskID: taskID, taskIdentifier: taskIdentifier)
            let phase = state.phases[key]
            if state.heldReservations.contains(key) {
                // A closed admission here is not this reservation's doing:
                // the outcome or command that closed it owns the attempt.
                guard case .some(.reserved) = phase else { return false }
                state.heldReservations.remove(key)
                state.phases[key] = .closed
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
            guard case .some(.reserved(let explicitlyOpened)) = state.phases[key] else { return }
            state.phases[key] = explicitlyOpened ? .open : nil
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
            for key in state.phases.keys where key.taskID == taskID {
                if state.phases[key] != .staging {
                    state.phases[key] = .closed
                }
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
        state.phases.contains { key, phase in
            key.taskID == taskID && phase == .staging
        }
    }
}
