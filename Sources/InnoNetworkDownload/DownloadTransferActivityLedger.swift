import Foundation
import os

/// Records when URLSession last reported activity for each concrete attempt,
/// independent of the manager's serial delegate-event consumer.
///
/// The delegate callbacks stamp entries synchronously, under this lock, at the
/// moment URLSession reports bytes or hands over an outcome. The inactivity
/// watchdog reads them. Measuring from the consumer instead would make every
/// running transfer look stalled while that consumer awaits a long commit of
/// another task (hashing, copying, and syncing a large payload), and the
/// watchdog would then cancel healthy downloads.
///
/// Entries are keyed by the URLSession task identifier, never by the logical
/// task id, so each attempt is measured on its own:
/// - a retry, a resume after pause, or a replacement attempt has a new
///   identifier and starts without an instant until it reports activity or
///   the watchdog first observes it;
/// - an attempt that ended (completed, failed, cancelled, paused) loses its
///   runtime mapping, and the watchdog prunes its entry on the next sweep.
///
/// Every write stamps the entry with a monotonically increasing sequence
/// number. A sweep takes ``pruneMark()`` before it collects live attempts and
/// prunes only entries last written up to that mark, so an attempt that
/// registered and reported (for example, delivered its failure) while the
/// sweep was collecting survives that sweep. The ledger therefore holds at
/// most the live attempts plus the attempts written since the latest sweep
/// began; a retired attempt is dropped by the first sweep that starts after
/// its last callback.
final class DownloadTransferActivityLedger: Sendable {
    /// What the watchdog learns about one attempt.
    enum Observation: Equatable, Sendable {
        /// URLSession already delivered this attempt's outcome. The attempt
        /// is not stalled; its completion is queued or being consumed.
        case completionDelivered
        /// The attempt had no recorded instant. The observation instant was
        /// recorded as its first activity.
        case firstObserved
        /// The most recent activity URLSession reported for the attempt.
        case lastActivity(ContinuousClock.Instant)
    }

    /// Opaque position in the ledger's write order, taken by a sweep before
    /// it collects live attempts.
    struct PruneMark: Sendable, Equatable {
        fileprivate let sequence: UInt64
    }

    private struct Entry: Sendable {
        var lastActivity: ContinuousClock.Instant
        var hasDeliveredCompletion = false
        /// Sequence number of the latest write to this entry.
        var writeSequence: UInt64
    }

    private struct State: Sendable {
        var entries: [Int: Entry] = [:]
        var lastSequence: UInt64 = 0

        mutating func nextSequence() -> UInt64 {
            lastSequence &+= 1
            return lastSequence
        }
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    init() {}

    /// Stamps progress reported by URLSession for `taskIdentifier`.
    func recordActivity(
        taskIdentifier: Int,
        at instant: ContinuousClock.Instant = ContinuousClock.now
    ) {
        state.withLock { state in
            let sequence = state.nextSequence()
            if var entry = state.entries[taskIdentifier] {
                entry.lastActivity = max(entry.lastActivity, instant)
                entry.writeSequence = sequence
                state.entries[taskIdentifier] = entry
            } else {
                state.entries[taskIdentifier] = Entry(lastActivity: instant, writeSequence: sequence)
            }
        }
    }

    /// Marks that URLSession delivered the outcome of `taskIdentifier`.
    func recordCompletionDelivered(
        taskIdentifier: Int,
        at instant: ContinuousClock.Instant = ContinuousClock.now
    ) {
        state.withLock { state in
            let sequence = state.nextSequence()
            var entry =
                state.entries[taskIdentifier]
                ?? Entry(lastActivity: instant, writeSequence: sequence)
            entry.lastActivity = max(entry.lastActivity, instant)
            entry.hasDeliveredCompletion = true
            entry.writeSequence = sequence
            state.entries[taskIdentifier] = entry
        }
    }

    /// The most recent activity URLSession reported for `taskIdentifier`.
    func lastActivity(taskIdentifier: Int) -> ContinuousClock.Instant? {
        state.withLock { $0.entries[taskIdentifier]?.lastActivity }
    }

    /// Reads the attempt's state for the watchdog, recording `now` as its
    /// first activity when nothing was reported yet. Seeding covers the
    /// common real-world stall: a server that accepts the connection and
    /// never sends a byte.
    func observe(
        taskIdentifier: Int,
        now: ContinuousClock.Instant
    ) -> Observation {
        state.withLock { state in
            guard let entry = state.entries[taskIdentifier] else {
                state.entries[taskIdentifier] = Entry(
                    lastActivity: now,
                    writeSequence: state.nextSequence()
                )
                return .firstObserved
            }
            if entry.hasDeliveredCompletion {
                return .completionDelivered
            }
            return .lastActivity(entry.lastActivity)
        }
    }

    /// Moves the last activity of every attempt that has not delivered its
    /// outcome forward by `duration`, never past `now`, so that time no
    /// longer counts as inactivity.
    ///
    /// The watchdog calls this for time the process was not running:
    /// URLSession could not report activity then, so that time says nothing
    /// about whether a transfer stalled. Inactivity observed before and after
    /// it still adds up. The entries keep their write sequence: this is not a
    /// URLSession write, and a later sweep still prunes the entries of
    /// retired attempts.
    func discountInactivity(by duration: Duration, upTo now: ContinuousClock.Instant) {
        guard duration > .zero else { return }
        state.withLock { state in
            state.entries = state.entries.mapValues { entry in
                guard !entry.hasDeliveredCompletion else { return entry }
                var discounted = entry
                discounted.lastActivity = max(
                    entry.lastActivity,
                    min(now, entry.lastActivity + duration)
                )
                return discounted
            }
        }
    }

    /// Whether URLSession delivered the outcome of `taskIdentifier`.
    func hasDeliveredCompletion(taskIdentifier: Int) -> Bool {
        state.withLock { $0.entries[taskIdentifier]?.hasDeliveredCompletion == true }
    }

    /// Marks the current end of the write order. Take it before collecting
    /// the live attempts a prune is computed from.
    func pruneMark() -> PruneMark {
        state.withLock { PruneMark(sequence: $0.lastSequence) }
    }

    /// Drops entries of attempts that had no runtime mapping, but only those
    /// last written at or before `mark`. An entry written after the mark may
    /// belong to an attempt that registered after `liveTaskIdentifiers` was
    /// collected, so it survives until a later sweep.
    func retainEntries(
        for liveTaskIdentifiers: Set<Int>,
        writtenAfter mark: PruneMark
    ) {
        state.withLock { state in
            state.entries = state.entries.filter { identifier, entry in
                liveTaskIdentifiers.contains(identifier) || entry.writeSequence > mark.sequence
            }
        }
    }

    /// Number of attempts the ledger currently tracks.
    var entryCount: Int {
        state.withLock { $0.entries.count }
    }
}
