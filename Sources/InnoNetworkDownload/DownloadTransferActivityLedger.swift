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

    private struct Entry: Sendable {
        var lastActivity: ContinuousClock.Instant
        var hasDeliveredCompletion = false
    }

    private let entries = OSAllocatedUnfairLock<[Int: Entry]>(initialState: [:])

    init() {}

    /// Stamps progress reported by URLSession for `taskIdentifier`.
    func recordActivity(
        taskIdentifier: Int,
        at instant: ContinuousClock.Instant = ContinuousClock.now
    ) {
        entries.withLock { entries in
            if var entry = entries[taskIdentifier] {
                entry.lastActivity = max(entry.lastActivity, instant)
                entries[taskIdentifier] = entry
            } else {
                entries[taskIdentifier] = Entry(lastActivity: instant)
            }
        }
    }

    /// Marks that URLSession delivered the outcome of `taskIdentifier`.
    func recordCompletionDelivered(
        taskIdentifier: Int,
        at instant: ContinuousClock.Instant = ContinuousClock.now
    ) {
        entries.withLock { entries in
            var entry = entries[taskIdentifier] ?? Entry(lastActivity: instant)
            entry.lastActivity = max(entry.lastActivity, instant)
            entry.hasDeliveredCompletion = true
            entries[taskIdentifier] = entry
        }
    }

    /// The most recent activity URLSession reported for `taskIdentifier`.
    func lastActivity(taskIdentifier: Int) -> ContinuousClock.Instant? {
        entries.withLock { $0[taskIdentifier]?.lastActivity }
    }

    /// Reads the attempt's state for the watchdog, recording `now` as its
    /// first activity when nothing was reported yet. Seeding covers the
    /// common real-world stall: a server that accepts the connection and
    /// never sends a byte.
    func observe(
        taskIdentifier: Int,
        now: ContinuousClock.Instant
    ) -> Observation {
        entries.withLock { entries in
            guard let entry = entries[taskIdentifier] else {
                entries[taskIdentifier] = Entry(lastActivity: now)
                return .firstObserved
            }
            if entry.hasDeliveredCompletion {
                return .completionDelivered
            }
            return .lastActivity(entry.lastActivity)
        }
    }

    /// Whether URLSession delivered the outcome of `taskIdentifier`.
    func hasDeliveredCompletion(taskIdentifier: Int) -> Bool {
        entries.withLock { $0[taskIdentifier]?.hasDeliveredCompletion == true }
    }

    /// Drops entries of attempts that no longer have a runtime mapping.
    func retainEntries(for liveTaskIdentifiers: Set<Int>) {
        entries.withLock { entries in
            entries = entries.filter { liveTaskIdentifiers.contains($0.key) }
        }
    }
}
