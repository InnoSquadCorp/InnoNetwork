import Foundation

/// Mutable coordination state owned exclusively by ``DownloadManager``'s
/// actor executor. Collaborators such as the runtime registry and persistence
/// store own their own state; this value contains only cross-step manager
/// bookkeeping that must move atomically with manager lifecycle decisions.
struct DownloadManagerState {
    // Restoration acknowledgement and background-session boundary state.
    var pendingRestoreFailures: Set<String> = []
    var drainingRestoreFailureTaskIDs: Set<String> = []
    var restoreFailureDrainWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    var pendingRestoreCompletions: Set<String> = []
    var drainingRestoreCompletionTaskIDs: Set<String> = []
    var provisionalBackgroundRestoreFailureIDs: Set<String> = []
    var backgroundRestoreSnapshotPrepared = false
    var backgroundRestoreBoundaryPending = false
    var backgroundRestoreEventsFinished = false
    /// Publishes provisional restore failures if Foundation never sends
    /// `urlSessionDidFinishEvents`; cancelled once the boundary closes.
    var backgroundRestoreBoundaryDeadlineTask: Task<Void, Never>?
    var pendingBackgroundSessionCompletions: [@Sendable () -> Void] = []

    // Transfer command serialization and manager-owned workers.
    var inactivityWatchdogTask: Task<Void, Never>?
    /// Test seam: awaited at fixed points of an inactivity sweep. Internal so
    /// only `@testable` package tests can install it; `nil` in production.
    var inactivitySweepObserver: (@Sendable (DownloadInactivitySweepPoint) async -> Void)?
    var pausingTaskIDs: Set<String> = []
    var resumingTaskIDs: Set<String> = []
    var pausingTaskIdentifiers: [String: Int] = [:]
    /// Tasks whose attempt completion the delegate consumer is handling. The
    /// handling retires the attempt's runtime before it admits the outcome,
    /// so `pause(_:)` waits for it instead of deciding from the gap between.
    var completionHandlingTaskIDs: [String: Int] = [:]
    var completionHandlingWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    /// Tasks whose retry-wait pause is already visible in memory but not yet
    /// durable. `resume(_:)` treats them as still pausing.
    var retryWaitPausingTaskIDs: Set<String> = []
    var deferredFailureTasks: [UUID: Task<Void, Never>] = [:]

    // Shutdown admission and drain state.
    var shutdownTrackedOperationCount = 0
    var shutdownTrackedOperationWaiters: [CheckedContinuation<Void, Never>] = []
}
