import Foundation
import InnoNetwork

// A finished transfer whose commit to its destination failed keeps its
// completion journal, and the task fails with a filesystem error. The journal
// keeps destructive lifecycle admission closed, so `retry(_:)` installs it
// again and `cancel(_:)` and `cancelAll()` discard it here. A later launch
// replays it when neither happened. Every step leaves records and journals
// that launch reconciliation (`DownloadRestoreCoordinator+Journal`) resolves
// the same way, so a relaunch at any point finishes the work instead of
// contradicting it.
extension DownloadManager {
    /// What a retry left for the ordinary retry path after a completion
    /// journal refused its destructive lifecycle claim.
    enum DeferredCommitRetryOutcome: Sendable, Equatable {
        /// Nothing: the failed commit ran again, or the journal belongs to a
        /// commit in progress or a finished receipt and stays as it is.
        case settled
        /// The journal of the failed commit could never be installed and is
        /// gone. The retry downloads the file again.
        case journalDiscarded
    }

    /// What happened to a request to discard a failed commit's journal.
    enum DeferredCommitDiscardResult: Sendable, Equatable {
        /// The journal is gone.
        case discarded
        /// The discard failed. The journal or its tombstone stays for
        /// another cancellation or the next launch.
        case kept
        /// No failed commit owns the task: the journal belongs to a commit in
        /// progress, or another path already discarded it.
        case notDeferred
    }

    /// The completion journal of a task whose commit failed, as a retry
    /// finds it.
    private enum DeferredCommitJournal {
        /// The journal can be installed again.
        case installable(StagedCompletion)
        /// The journal or its record cannot be judged now. Both stay for a
        /// later retry or launch.
        case undecidable
        /// The journal can never be installed.
        case unusable
    }

    /// Retries the failed commit of a task: installs its completion journal
    /// again instead of downloading the file again.
    ///
    /// The task becomes a new generation in `.downloading`, the state of a
    /// finished transfer whose file is being committed, and ends
    /// `.completed`, or `.failed` with the journal kept for another retry,
    /// exactly as the commit after a transfer and its replay at launch do.
    func retryDeferredCommit(_ task: DownloadTask) async -> DeferredCommitRetryOutcome {
        guard await task.hasDeferredCommit else { return .settled }
        let record = await persistence.record(forID: task.id)
        switch deferredCommitJournal(of: task, record: record) {
        case .installable(let completion):
            await reinstallDeferredCommit(task, from: completion)
            return .settled
        case .undecidable:
            Self.logger.notice(
                "Kept the completion journal of task \(task.id, privacy: .private(mask: .hash)) for a later retry: it cannot be read now."
            )
            return .settled
        case .unusable:
            let discard = await discardDeferredCommit(task, endingTask: false)
            return discard == .discarded ? .journalDiscarded : .settled
        }
    }

    /// Discards the completion journal of a task whose commit failed.
    ///
    /// The durable decision comes first: the `.committing` record, or the
    /// finished receipt the commit wrote although that write reported a
    /// failure, becomes the tombstone of a discarded commit, and a record of
    /// a commit that never began becomes an ordinary terminal tombstone. The
    /// tombstone is written with the commit's durability even when an earlier
    /// discard left it, since that write may have reported a failure. From
    /// then on a launch removes the journal, the residue next to the
    /// destination, and the record without reporting anything, which is what
    /// the rest of this method does now. A failure after that point keeps
    /// the tombstone, so another cancellation or the next launch finishes the
    /// removal. A file the commit already installed stays at the destination.
    ///
    /// A discard already in progress, for example a retry's discard of an
    /// unusable journal, is waited for first. A cancellation that then finds
    /// no failed commit gets ``DeferredCommitDiscardResult/notDeferred`` and
    /// cancels the task as usual, so it is never lost to the other path.
    ///
    /// - Parameter endingTask: Whether the task ends with its journal, as a
    ///   cancellation of a failed task ends it: it leaves the manager and can
    ///   no longer be retried. A retry that found the journal unusable passes
    ///   `false` and downloads the file again afterwards. A cancellation that
    ///   meets such a discard after the journal stopped guarding the task
    ///   waits for it, then cancels the task before the retry can start.
    @discardableResult
    func discardDeferredCommit(
        _ task: DownloadTask,
        endingTask: Bool
    ) async -> DeferredCommitDiscardResult {
        // The commit's failure may still be publishing its events.
        await task.waitForFailureFinalization()
        guard await task.claimDeferredCommitDiscard(endingTask: endingTask) else { return .notDeferred }
        var record = await persistence.record(forID: task.id)
        do {
            if let live = record, Self.isLive(live.lifecycle) {
                try await persistence.markTerminal(task: task)
                // The record read above can predate the commit's begin or
                // receipt when that write reached the log but reported a
                // failure. markTerminal leaves both alone, and its write
                // reads the files again, so the record is read once more.
                record = await persistence.record(forID: task.id)
            }
            // Every tombstone is written durably before the journal goes,
            // including one an earlier discard wrote although that write
            // reported a failure.
            if let current = record, Self.endsAsDiscardedCommit(current) {
                guard
                    try await persistence.discardCommit(
                        id: task.id,
                        metadata: current.commitMetadata
                    )
                else {
                    // Another path ended the commit since the read; it
                    // owns the record and the journal now.
                    await task.releaseTerminalPersistenceCleanupClaim()
                    return .kept
                }
            }
        } catch {
            Self.logger.fault(
                "Failed to record the discard of the completion journal of task \(task.id, privacy: .private(mask: .hash)): \(String(describing: error), privacy: .private(mask: .hash)). The journal is kept."
            )
            await task.releaseTerminalPersistenceCleanupClaim()
            return .kept
        }
        if endingTask {
            await task.invalidateRetryAfterCommitDiscard()
        }
        managerState.provisionalBackgroundRestoreFailureIDs.remove(task.id)
        managerState.pendingRestoreFailures.remove(task.id)

        let stagingKey: String
        do {
            stagingKey =
                try record?.commitMetadata?.stagingKey
                ?? DownloadCompletionStager.stagingKey(forTaskID: task.id)
            try completionStager.cleanupArtifacts(forKey: stagingKey)
        } catch {
            Self.logger.fault(
                "Failed to remove the discarded completion journal of task \(task.id, privacy: .private(mask: .hash)): \(String(describing: error), privacy: .private(mask: .hash)). Its terminal record keeps it for another cancellation or the next launch."
            )
            await task.releaseTerminalPersistenceCleanupClaim()
            return .kept
        }
        // The copy next to the destination is residue. Its folder can be the
        // very thing that became unusable and failed the commit, so a failure
        // here keeps the tombstone for the next launch to retry instead of
        // keeping the task.
        var keepsTombstone = false
        do {
            try transferCoordinator.removeDestinationStage(
                for: task.destinationURL,
                stagingKey: stagingKey
            )
        } catch {
            Self.logger.fault(
                "Failed to remove the destination residue of the discarded commit of task \(task.id, privacy: .private(mask: .hash)): \(String(describing: error), privacy: .private(mask: .hash)). The tombstone stays for the next launch."
            )
            keepsTombstone = true
        }
        completionAdmissionGate.release(taskID: task.id)
        await task.endDeferredCommit()

        if !keepsTombstone {
            do {
                try await persistence.remove(id: task.id)
            } catch {
                // As for any cancellation, the handle stays registered so
                // another cancellation can remove the tombstone; a launch
                // removes it too.
                Self.logger.fault(
                    "Failed to remove the record of the discarded commit of task \(task.id, privacy: .private(mask: .hash)): \(String(describing: error), privacy: .private(mask: .hash)). The tombstone remains for the next launch."
                )
                await task.releaseTerminalPersistenceCleanupClaim()
                return .discarded
            }
        }
        if endingTask {
            await runtimeRegistry.removeTaskRuntime(taskId: task.id)
            await runtimeRegistry.remove(task)
        }
        await task.releaseTerminalPersistenceCleanupClaim()
        return .discarded
    }

    /// Whether `lifecycle` belongs to a task whose commit neither began nor
    /// ended.
    private static func isLive(
        _ lifecycle: DownloadTaskPersistence.Record.Lifecycle?
    ) -> Bool {
        switch lifecycle {
        case .committing, .terminal: false
        case nil, .active, .pausing, .paused, .resuming, .retryPending: true
        }
    }

    /// Whether the discard writes `record` as the tombstone of a discarded
    /// commit before the journal goes: the `.committing` record, the finished
    /// receipt the commit wrote, or a tombstone already there.
    private static func endsAsDiscardedCommit(_ record: DownloadTaskPersistence.Record) -> Bool {
        switch record.lifecycle {
        case .committing: true
        case .terminal: record.commitOutcome != .abandoned
        case nil, .active, .pausing, .paused, .resuming, .retryPending: false
        }
    }

    /// Judges the journal of a failed commit the way launch reconciliation
    /// judges it.
    private func deferredCommitJournal(
        of task: DownloadTask,
        record: DownloadTaskPersistence.Record?
    ) -> DeferredCommitJournal {
        // Without a record no commit can begin; a launch removes the journal.
        guard let record else { return .unusable }
        // The commit wrote its finished receipt although that write reported
        // a failure. A launch validates the destination against the receipt
        // and reports the outcome, so this journal is never discarded here.
        let hasFinishedReceipt = record.lifecycle == .terminal && record.commitOutcome == .finished
        let completion: StagedCompletion
        do {
            let stagingKey =
                try record.commitMetadata?.stagingKey
                ?? DownloadCompletionStager.stagingKey(forTaskID: task.id)
            completion = try completionStager.load(forKey: stagingKey)
        } catch DownloadCompletionStagingError.fileSystemFailure {
            return .undecidable
        } catch {
            return hasFinishedReceipt ? .undecidable : .unusable
        }
        guard completion.manifest.taskID == task.id,
            completion.manifest.originalRequestURL == task.url,
            completion.manifest.originalRequestURL == record.url,
            admitsDownloadURL(completion.manifest.currentRequestURL)
        else {
            return hasFinishedReceipt ? .undecidable : .unusable
        }
        let matchesRecord = restoreCoordinator.commitMetadataMatches(
            record.commitMetadata,
            completion: completion,
            record: record
        )
        switch record.lifecycle {
        case .committing:
            return matchesRecord ? .installable(completion) : .unusable
        case nil, .active, .pausing, .paused, .resuming:
            // The commit failed before its begin was durable and begins again.
            return .installable(completion)
        case .terminal where hasFinishedReceipt:
            // Running the commit again completes it from the receipt once
            // the destination still matches, without installing again.
            return matchesRecord ? .installable(completion) : .undecidable
        case .retryPending, .terminal:
            return .unusable
        }
    }

    /// Reopens the task as a new generation and runs the commit of its
    /// journal again.
    private func reinstallDeferredCommit(
        _ task: DownloadTask,
        from completion: StagedCompletion
    ) async {
        guard !isShutdown, let retryLifecycle = await task.beginCommitRetry() else { return }
        managerState.provisionalBackgroundRestoreFailureIDs.remove(task.id)
        managerState.pendingRestoreFailures.remove(task.id)
        await task.endRestoredSuccessAdmission()
        // The journal keeps destructive lifecycle admission closed while the
        // commit runs, as it does for the commit after a transfer.
        completionAdmissionGate.registerJournal(taskID: task.id)
        await runtimeRegistry.add(task)
        // As for an ordinary retry, the failed generation's event partition
        // detaches before the new generation publishes into the same id.
        await eventHub.finishAndWaitForClosure(taskID: task.id)
        await eventHub.publishIfCurrent(.stateChanged(.downloading), for: task.id) {
            await task.lifecycleSnapshot() == retryLifecycle
        }
        await callbackDeliveryQueue.enqueueStateChanged(task, .downloading)
        do {
            let committed = try await transferCoordinator.completeDownload(
                task: task,
                stagedCompletion: completion
            )
            guard !committed else { return }
            // A newer durable phase refused the journal. Never leave the task
            // downloading with neither an attempt nor a commit.
            await transferCoordinator.markCommitDeferredFailure(
                task,
                error: DownloadDeferredCommitError.journalRefused(task.id)
            )
        } catch {
            // The commit failed again. `completeDownload` reported the failure
            // and kept the journal for another retry.
        }
    }
}


private enum DownloadDeferredCommitError: Error {
    case journalRefused(String)
}
