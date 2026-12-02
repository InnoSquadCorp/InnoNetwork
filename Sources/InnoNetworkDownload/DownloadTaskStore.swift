import Foundation

package protocol DownloadTaskStore: Actor {
    func upsert(id: String, url: URL, destinationURL: URL, resumeData: Data?) async throws
    func beginStart(
        id: String,
        url: URL,
        destinationURL: URL,
        mode: DownloadTaskPersistence.StartMode,
        retryCount: Int,
        totalRetryCount: Int
    ) async throws -> Bool
    func updateResumeData(
        id: String,
        resumeData: Data?,
        lifecycle: DownloadTaskPersistence.Record.Lifecycle
    ) async throws
    /// Moves the record to `lifecycle` when its current phase is any of
    /// `expectedLifecycles`, as one compare-and-set.
    func transitionResumeState(
        id: String,
        fromAny expectedLifecycles: [DownloadTaskPersistence.Record.Lifecycle?],
        to lifecycle: DownloadTaskPersistence.Record.Lifecycle,
        resumeData: Data?
    ) async throws -> Bool
    func updateRetryState(
        id: String,
        retryCount: Int,
        totalRetryCount: Int,
        retryPlan: DownloadTaskPersistence.RetryPlan?,
        admitsResumingRecord: Bool
    ) async throws -> Bool
    func rewriteRetryPlan(
        id: String,
        replacing expectedPlan: DownloadTaskPersistence.RetryPlan,
        with retryPlan: DownloadTaskPersistence.RetryPlan,
        retryCount: Int,
        totalRetryCount: Int,
        resumeData: Data?
    ) async throws -> Bool
    func beginCommit(
        id: String,
        metadata: DownloadTaskPersistence.CommitMetadata
    ) async throws -> Bool
    /// Ends a `.committing` record whose metadata is exactly `metadata` with
    /// its finished receipt: a terminal record that keeps the metadata and
    /// records ``DownloadTaskPersistence/CommitOutcome/finished``.
    ///
    /// A record that already holds that receipt has it written again, and
    /// the call succeeds. A retry of the commit relies on this when the first
    /// write of the receipt reached the store but reported a failure.
    func finishCommit(
        id: String,
        metadata: DownloadTaskPersistence.CommitMetadata
    ) async throws -> Bool
    func abandonCommit(
        id: String,
        metadata: DownloadTaskPersistence.CommitMetadata?
    ) async throws -> Bool
    /// Ends a `.committing` record whose metadata is exactly `metadata` with
    /// a terminal record that keeps the metadata and has no commit outcome.
    ///
    /// The finished receipt of the same commit is discarded the same way, and
    /// a terminal record without an outcome is written again. A cancellation
    /// relies on this when the receipt or an earlier tombstone reached the
    /// store but its write reported a failure.
    func discardCommit(
        id: String,
        metadata: DownloadTaskPersistence.CommitMetadata?
    ) async throws -> Bool
    func acknowledgeCommitOutcome(
        id: String,
        metadata: DownloadTaskPersistence.CommitMetadata,
        outcome: DownloadTaskPersistence.CommitOutcome
    ) async throws -> Bool
    func markTerminal(
        ids: Set<String>,
        inserting records: [DownloadTaskPersistence.Record]
    ) async throws
    func remove(id: String) async throws
    func remove(ids: Set<String>) async throws
    func record(forID id: String) async -> DownloadTaskPersistence.Record?
    func allRecords() async -> [DownloadTaskPersistence.Record]
    func id(forURL url: URL?) async -> String?
    func prune(keeping ids: Set<String>) async throws
}
