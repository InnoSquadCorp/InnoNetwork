import Darwin
import Foundation
import InnoNetworkTestSupport
import Testing
import os

@testable import InnoNetwork
@testable import InnoNetworkDownload

/// A finished transfer whose commit to the destination failed keeps its
/// completion journal. `retry(_:)` installs that journal again instead of
/// downloading the file again, and `cancel(_:)` discards it.
@Suite("Download deferred commit retry and cancel")
struct DownloadDeferredCommitTests {
    @Test("Retry installs a failed commit from its preserved journal without a new transfer")
    func retryInstallsPreservedJournal() async throws {
        let fixture = try await DeferredCommitFixture(label: "retry-install")
        defer { fixture.cleanup() }
        try await fixture.failCommit()
        let transferCount = fixture.harness.stubSession.createdTasks.count
        try fixture.unblockDestination()

        await fixture.harness.manager.retry(fixture.task)

        #expect(await waitForTaskState(fixture.task, timeout: 2.0) { $0 == .completed })
        #expect(try Data(contentsOf: fixture.destinationURL) == fixture.payload)
        #expect(fixture.harness.stubSession.createdTasks.count == transferCount)
        #expect(await fixture.harness.persistence.record(forID: fixture.task.id) == nil)
        #expect(try fixture.hasJournal() == false)
        #expect(await fixture.harness.manager.task(withId: fixture.task.id) == nil)
        await fixture.harness.manager.shutdown()
    }

    @Test("Retry of a commit that fails again reports the failure and keeps the journal")
    func retryOfFailingCommitKeepsJournal() async throws {
        let fixture = try await DeferredCommitFixture(label: "retry-fails-again")
        defer { fixture.cleanup() }
        try await fixture.failCommit()
        let failedGeneration = await fixture.task.generation
        let recorder = DeferredCommitStateRecorder()
        await fixture.harness.manager.setOnStateChangedHandler { _, state in
            await recorder.record(state)
        }

        await fixture.harness.manager.retry(fixture.task)

        #expect(
            await waitForDeferredCommitCondition {
                await recorder.states.suffix(2) == [.downloading, .failed]
            }
        )
        #expect(await fixture.task.state == .failed)
        #expect(await fixture.task.generation == failedGeneration + 1)
        guard case .fileSystemError? = await fixture.task.error else {
            Issue.record("Expected the repeated commit failure to be a filesystem error")
            await fixture.harness.manager.shutdown()
            return
        }
        #expect(await fixture.harness.persistence.record(forID: fixture.task.id)?.lifecycle == .committing)
        #expect(try fixture.hasJournal())
        #expect(await fixture.harness.manager.task(withId: fixture.task.id) === fixture.task)

        // The journal is still installable once the destination is usable.
        try fixture.unblockDestination()
        await fixture.harness.manager.retry(fixture.task)
        #expect(await waitForTaskState(fixture.task, timeout: 2.0) { $0 == .completed })
        #expect(try Data(contentsOf: fixture.destinationURL) == fixture.payload)
        await fixture.harness.manager.shutdown()
    }

    @Test("Retry downloads the file again when the kept file of a failed commit is gone")
    func retryDownloadsAgainWhenJournalIsUnusable() async throws {
        let fixture = try await DeferredCommitFixture(label: "retry-unusable")
        defer { fixture.cleanup() }
        try await fixture.failCommit()
        // The system can purge the staging directory under storage pressure,
        // the very condition that makes a commit fail.
        let key = try DownloadCompletionStager.stagingKey(forTaskID: fixture.task.id)
        try FileManager.default.removeItem(at: fixture.harness.completionStager.artifactURLs(forKey: key).payloadURL)
        try fixture.unblockDestination()
        let transferCount = fixture.harness.stubSession.createdTasks.count

        await fixture.harness.manager.retry(fixture.task)

        #expect(fixture.harness.stubSession.createdTasks.count == transferCount + 1)
        #expect(await fixture.harness.manager.runtimeTaskIdentifier(for: fixture.task) != nil)
        #expect(await fixture.task.state == .downloading)
        #expect(await fixture.task.error == nil)
        #expect(await fixture.harness.persistence.record(forID: fixture.task.id)?.lifecycle == .active)
        #expect(try fixture.hasJournal() == false)
        await fixture.harness.manager.cancel(fixture.task)
        await fixture.harness.manager.shutdown()
    }

    @Test("Cancel of a failed commit discards its journal and residue and ends the task")
    func cancelDiscardsFailedCommit() async throws {
        let fixture = try await DeferredCommitFixture(label: "cancel-discard")
        defer { fixture.cleanup() }
        try await fixture.failCommit()
        // Residue an interrupted install of the same journal can leave.
        let stageURL = try fixture.destinationStageURL()
        try Data("partial".utf8).write(to: stageURL)

        await fixture.harness.manager.cancel(fixture.task)

        #expect(await fixture.harness.persistence.record(forID: fixture.task.id) == nil)
        #expect(try fixture.hasJournal() == false)
        #expect(FileManager.default.fileExists(atPath: stageURL.path) == false)
        #expect(await fixture.harness.manager.task(withId: fixture.task.id) == nil)
        #expect(await fixture.task.state == .failed)

        // Nothing is left to install, and a cancelled task is not retried.
        try fixture.unblockDestination()
        let transferCount = fixture.harness.stubSession.createdTasks.count
        await fixture.harness.manager.retry(fixture.task)
        #expect(await fixture.task.state == .failed)
        #expect(fixture.harness.stubSession.createdTasks.count == transferCount)
        #expect(FileManager.default.fileExists(atPath: fixture.destinationURL.path) == false)
        await fixture.harness.manager.shutdown()
    }

    @Test("A cancel during the retried commit leaves it to complete")
    func cancelDuringRetriedCommitLetsItComplete() async throws {
        let fixture = try await DeferredCommitFixture(label: "cancel-during-retry")
        defer { fixture.cleanup() }
        try await fixture.failCommit()
        try fixture.unblockDestination()
        // Hold the retried commit in its terminal write, after the install.
        await fixture.harness.store.suspendTerminalWrites()
        let retry = Task { await fixture.harness.manager.retry(fixture.task) }
        #expect(
            await waitForDeferredCommitCondition {
                await fixture.harness.store.pendingTerminalWriteCount == 1
            }
        )
        #expect(await fixture.task.state == .downloading)

        // As during the commit after a transfer, the journal wins, and the
        // cancel returns without waiting for the commit. The writes resume
        // whether it returned or not, so a cancel that waits fails here
        // instead of waiting for the held write forever.
        let cancelReturned = OSAllocatedUnfairLock(initialState: false)
        let cancel = Task {
            await fixture.harness.manager.cancel(fixture.task)
            cancelReturned.withLock { $0 = true }
        }
        #expect(await waitForDeferredCommitCondition { cancelReturned.withLock { $0 } })
        #expect(await fixture.task.state == .downloading)

        await fixture.harness.store.resumeTerminalWrites()
        await cancel.value
        await retry.value
        #expect(await fixture.task.state == .completed)
        #expect(try Data(contentsOf: fixture.destinationURL) == fixture.payload)
        #expect(await fixture.harness.persistence.record(forID: fixture.task.id) == nil)
        await fixture.harness.manager.shutdown()
    }

    @Test("A retry during the discard of a failed commit finds it cancelled")
    func retryDuringDiscardFindsTaskCancelled() async throws {
        let fixture = try await DeferredCommitFixture(label: "retry-during-discard")
        defer { fixture.cleanup() }
        try await fixture.failCommit()
        try fixture.unblockDestination()
        // Hold the discard in its durable write.
        await fixture.harness.store.suspendTerminalWrites()
        let cancel = Task { await fixture.harness.manager.cancel(fixture.task) }
        #expect(
            await waitForDeferredCommitCondition {
                await fixture.harness.store.pendingTerminalWriteCount == 1
            }
        )
        let transferCount = fixture.harness.stubSession.createdTasks.count
        let retry = Task { await fixture.harness.manager.retry(fixture.task) }
        // The retry waits for the discard instead of reopening the task.
        #expect(
            await waitForDeferredCommitCondition {
                await fixture.task.terminalPersistenceCleanupWaiterCount == 1
            }
        )

        await fixture.harness.store.resumeTerminalWrites()
        await cancel.value
        await retry.value
        #expect(await fixture.task.state == .failed)
        #expect(fixture.harness.stubSession.createdTasks.count == transferCount)
        #expect(await fixture.harness.persistence.record(forID: fixture.task.id) == nil)
        #expect(try fixture.hasJournal() == false)
        #expect(FileManager.default.fileExists(atPath: fixture.destinationURL.path) == false)
        await fixture.harness.manager.shutdown()
    }

    @Test("cancelAll discards a failed commit the way cancel does")
    func cancelAllDiscardsFailedCommit() async throws {
        let fixture = try await DeferredCommitFixture(label: "cancel-all-discard")
        defer { fixture.cleanup() }
        try await fixture.failCommit()

        await fixture.harness.manager.cancelAll()

        #expect(await fixture.harness.persistence.record(forID: fixture.task.id) == nil)
        #expect(try fixture.hasJournal() == false)
        #expect(await fixture.harness.manager.task(withId: fixture.task.id) == nil)
        #expect(await fixture.task.state == .failed)
        await fixture.harness.manager.shutdown()
    }

    @Test("A cancel during the discard of an unusable journal by a retry still wins")
    func cancelDuringRetryDiscardOfUnusableJournalWins() async throws {
        let fixture = try await DeferredCommitFixture(label: "cancel-during-retry-discard")
        defer { fixture.cleanup() }
        try await fixture.failCommit()
        let key = try DownloadCompletionStager.stagingKey(forTaskID: fixture.task.id)
        try FileManager.default.removeItem(at: fixture.harness.completionStager.artifactURLs(forKey: key).payloadURL)
        try fixture.unblockDestination()
        // Hold the retry's discard of the unusable journal in its durable write.
        await fixture.harness.store.suspendTerminalWrites()
        let retry = Task { await fixture.harness.manager.retry(fixture.task) }
        #expect(
            await waitForDeferredCommitCondition {
                await fixture.harness.store.pendingTerminalWriteCount == 1
            }
        )
        let cancel = Task { await fixture.harness.manager.cancel(fixture.task) }
        #expect(
            await waitForDeferredCommitCondition {
                await fixture.task.terminalPersistenceCleanupWaiterCount == 1
            }
        )

        await fixture.harness.store.resumeTerminalWrites()
        await retry.value
        await cancel.value

        // Whichever of the two reached the task first, the cancellation holds.
        #expect(await fixture.task.state.isTerminal)
        #expect(await fixture.harness.manager.task(withId: fixture.task.id) == nil)
        #expect(await fixture.harness.persistence.record(forID: fixture.task.id) == nil)
        #expect(await fixture.harness.manager.runtimeTaskIdentifier(for: fixture.task) == nil)
        let laterTransfers = fixture.harness.stubSession.createdTasks.dropFirst()
        #expect(laterTransfers.allSatisfy { $0.cancelCount >= 1 })
        await fixture.harness.manager.shutdown()
    }

    @Test("A cancel while a retry removes the record of an unusable journal still wins")
    func cancelWhileRetryRemovesDiscardedRecordWins() async throws {
        let fixture = try await DeferredCommitFixture(label: "cancel-during-discard-removal")
        defer { fixture.cleanup() }
        try await fixture.failCommit()
        let key = try DownloadCompletionStager.stagingKey(forTaskID: fixture.task.id)
        try FileManager.default.removeItem(at: fixture.harness.completionStager.artifactURLs(forKey: key).payloadURL)
        try fixture.unblockDestination()
        // Hold the retry's discard in its removal of the record. The journal
        // no longer guards the task, so the cancel passes the completion
        // admission and finds the discard still holding the task.
        await fixture.harness.store.suspendSingleRemoves()
        let retry = Task { await fixture.harness.manager.retry(fixture.task) }
        #expect(
            await waitForDeferredCommitCondition {
                await fixture.harness.store.pendingSingleRemoveCount == 1
            }
        )
        let cancel = Task { await fixture.harness.manager.cancel(fixture.task) }
        // The cancel waits for the discard instead of giving up to it.
        #expect(
            await waitForDeferredCommitCondition {
                await fixture.task.terminalPersistenceCleanupWaiterCount == 1
            }
        )

        await fixture.harness.store.resumeSingleRemoves()
        await retry.value
        await cancel.value

        #expect(await fixture.task.state.isTerminal)
        #expect(await fixture.harness.manager.task(withId: fixture.task.id) == nil)
        #expect(await fixture.harness.persistence.record(forID: fixture.task.id) == nil)
        #expect(await fixture.harness.manager.runtimeTaskIdentifier(for: fixture.task) == nil)
        let laterTransfers = fixture.harness.stubSession.createdTasks.dropFirst()
        #expect(laterTransfers.allSatisfy { $0.cancelCount >= 1 })
        await fixture.harness.manager.shutdown()
    }

    @Test("A commit failure holds a retry until the failure is published")
    func commitFailureHoldsRetryUntilPublished() async {
        let task = DownloadTask(
            url: URL(string: "https://example.invalid/held.bin")!,
            destinationURL: URL(fileURLWithPath: "/tmp/inno-held-\(UUID().uuidString).bin")
        )
        await task.restoreState(.downloading)
        #expect(await task.claimTerminalTransition())
        let failure = DownloadError.fileSystemError(
            SendableUnderlyingError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC), message: "full")
        )
        #expect(await task.finishDeferredCommitFailure(error: failure, terminalClaimHeld: true))

        // Its events are not out yet, so the task cannot become a new generation.
        #expect(await task.beginCommitRetry() == nil)
        #expect(await task.state == .failed)

        await task.finishFailureFinalization()
        #expect(await task.beginCommitRetry() != nil)
        #expect(await task.state == .downloading)
    }

    @Test("A retry that waited for another retries the task only when it is still failed")
    func waitingRetryJudgesTaskAgain() async {
        let task = DownloadTask(
            url: URL(string: "https://example.invalid/waiting.bin")!,
            destinationURL: URL(fileURLWithPath: "/tmp/inno-waiting-\(UUID().uuidString).bin")
        )
        await task.restoreState(.failed)
        #expect(await task.claimManualRetry())

        // The first retry left the task failed, for example because its
        // commit failed again: the waiting retry runs.
        let retriesAgain = Task { await task.claimManualRetry() }
        #expect(await waitForDeferredCommitCondition { await task.manualRetryWaiterCount == 1 })
        await task.releaseManualRetry()
        #expect(await retriesAgain.value)

        // The first retry restarted the task: the waiting retry leaves it at
        // once, before that retry returns. The restarting retry may wait for
        // a state callback, such as `onFailed`, that awaits the waiting one.
        let leftAfterRestart = OSAllocatedUnfairLock(initialState: false)
        let leavesTask = Task {
            let claimed = await task.claimManualRetry()
            leftAfterRestart.withLock { $0 = true }
            return claimed
        }
        #expect(await waitForDeferredCommitCondition { await task.manualRetryWaiterCount == 1 })
        #expect(await task.beginManualRetry() != nil)
        #expect(await waitForDeferredCommitCondition { leftAfterRestart.withLock { $0 } })
        #expect(await task.manualRetryWaiterCount == 0)
        await task.releaseManualRetry()
        #expect(await leavesTask.value == false)

        // A task that is not failed is never waited for, even while a retry
        // holds the claim: that retry may wait for the very state callback
        // that asks for this retry. The claim is released either way, so a
        // retry that waits fails here instead of waiting forever.
        await task.restoreState(.failed)
        #expect(await task.claimManualRetry())
        #expect(await task.beginManualRetry() != nil)
        let returned = OSAllocatedUnfairLock(initialState: false)
        let fromCallback = Task {
            let claimed = await task.claimManualRetry()
            returned.withLock { $0 = true }
            return claimed
        }
        #expect(await waitForDeferredCommitCondition { returned.withLock { $0 } })
        await task.releaseManualRetry()
        #expect(await fromCallback.value == false)
    }

    @Test("Retry completes a commit whose receipt reached the log although its write reported a failure")
    func retryCompletesCommitWhoseReceiptIsDurable() async throws {
        let wiring = try await DeferredCommitDiskWiring(label: "durable-receipt")
        defer { wiring.cleanup() }
        try FileManager.default.createDirectory(at: wiring.destinationURL, withIntermediateDirectories: false)
        try wiring.finishTransfer()
        #expect(await waitForTaskState(wiring.task, timeout: 5.0) { $0 == .failed })
        try FileManager.default.removeItem(at: wiring.destinationURL)

        // The install succeeds; the receipt's append reaches the log, then
        // its fsync fails, so the write reports a failure.
        wiring.fsyncFailure.arm()
        await wiring.manager.retry(wiring.task)
        #expect(await wiring.task.state == .failed)
        #expect(try Data(contentsOf: wiring.destinationURL) == wiring.payload)

        await wiring.manager.retry(wiring.task)

        #expect(await wiring.task.state == .completed)
        #expect(try Data(contentsOf: wiring.destinationURL) == wiring.payload)
        #expect(try await wiring.makeReader().record(forID: wiring.task.id) == nil)
        await wiring.manager.shutdown()
    }

    @Test("Retry completes a commit whose durable receipt the store has already read back")
    func retryCompletesCommitWhoseReceiptWasReadBack() async throws {
        let wiring = try await DeferredCommitDiskWiring(label: "read-back-receipt")
        defer { wiring.cleanup() }
        try FileManager.default.createDirectory(at: wiring.destinationURL, withIntermediateDirectories: false)
        try wiring.finishTransfer()
        #expect(await waitForTaskState(wiring.task, timeout: 5.0) { $0 == .failed })
        try FileManager.default.removeItem(at: wiring.destinationURL)
        wiring.fsyncFailure.arm()
        await wiring.manager.retry(wiring.task)
        #expect(await wiring.task.state == .failed)

        // Another write makes the store replay the log, so it now reports
        // the finished receipt instead of the commit it remembered.
        try await wiring.persistence.upsert(
            id: "unrelated",
            url: try #require(URL(string: "https://example.invalid/unrelated.bin")),
            destinationURL: wiring.rootURL.appendingPathComponent("unrelated.bin")
        )
        let receipt = await wiring.persistence.record(forID: wiring.task.id)
        #expect(receipt?.lifecycle == .terminal)
        #expect(receipt?.commitOutcome == .finished)

        await wiring.manager.retry(wiring.task)

        #expect(await wiring.task.state == .completed)
        #expect(try Data(contentsOf: wiring.destinationURL) == wiring.payload)
        #expect(try await wiring.makeReader().record(forID: wiring.task.id) == nil)
        await wiring.manager.shutdown()
    }

    @Test("Retry writes a finished receipt again before it removes the journal")
    func retryRewritesFinishedReceiptBeforeRemovingJournal() async throws {
        let wiring = try await DeferredCommitDiskWiring(label: "rewritten-receipt")
        defer { wiring.cleanup() }
        try FileManager.default.createDirectory(at: wiring.destinationURL, withIntermediateDirectories: false)
        try wiring.finishTransfer()
        #expect(await waitForTaskState(wiring.task, timeout: 5.0) { $0 == .failed })
        try FileManager.default.removeItem(at: wiring.destinationURL)
        // The install succeeds and the receipt reaches the log, but its fsync
        // fails, so nothing says the receipt survives a power loss.
        wiring.fsyncFailure.arm()
        await wiring.manager.retry(wiring.task)
        #expect(await wiring.task.state == .failed)

        // The retry writes the receipt again first. When that write fails too,
        // the journal stays, as it does for the commit after a transfer.
        wiring.fsyncFailure.arm()
        await wiring.manager.retry(wiring.task)
        #expect(await wiring.task.state == .failed)
        #expect(try wiring.hasJournal())

        await wiring.manager.retry(wiring.task)
        #expect(await wiring.task.state == .completed)
        #expect(try Data(contentsOf: wiring.destinationURL) == wiring.payload)
        #expect(try wiring.hasJournal() == false)
        #expect(try await wiring.makeReader().record(forID: wiring.task.id) == nil)
        await wiring.manager.shutdown()
    }

    @Test("Cancel ends a commit whose begin reached the log although its write reported a failure")
    func cancelEndsCommitWhoseBeginWriteFailed() async throws {
        let wiring = try await DeferredCommitDiskWiring(label: "cancel-failed-begin")
        defer { wiring.cleanup() }
        // The begin of the commit reaches the log, then its fsync fails, so
        // the commit fails while the store still remembers an active record.
        wiring.fsyncFailure.arm()
        try wiring.finishTransfer()
        #expect(await waitForTaskState(wiring.task, timeout: 5.0) { $0 == .failed })
        #expect(await wiring.persistence.record(forID: wiring.task.id)?.lifecycle != .committing)

        await wiring.manager.cancel(wiring.task)

        // No `.committing` record outlives its journal, so a launch has no
        // abandoned commit to report as failed.
        #expect(await wiring.manager.task(withId: wiring.task.id) == nil)
        #expect(try wiring.hasJournal() == false)
        #expect(try await wiring.makeReader().record(forID: wiring.task.id) == nil)
        await wiring.manager.shutdown()
    }

    @Test("Cancel discards a finished receipt whose write reported a failure")
    func cancelDiscardsFinishedReceiptWhoseWriteFailed() async throws {
        let wiring = try await DeferredCommitDiskWiring(label: "cancel-failed-receipt")
        defer { wiring.cleanup() }
        try FileManager.default.createDirectory(at: wiring.destinationURL, withIntermediateDirectories: false)
        try wiring.finishTransfer()
        #expect(await waitForTaskState(wiring.task, timeout: 5.0) { $0 == .failed })
        try FileManager.default.removeItem(at: wiring.destinationURL)
        // The install succeeds and the receipt reaches the log, but its fsync
        // fails, so the task fails with its journal kept.
        wiring.fsyncFailure.arm()
        await wiring.manager.retry(wiring.task)
        #expect(await wiring.task.state == .failed)

        await wiring.manager.cancel(wiring.task)

        // The receipt becomes a discarded commit's tombstone before the
        // journal goes, so a launch at any point never reports the task
        // completed; here the tombstone is gone too.
        #expect(await wiring.manager.task(withId: wiring.task.id) == nil)
        #expect(try wiring.hasJournal() == false)
        #expect(try await wiring.makeReader().record(forID: wiring.task.id) == nil)
        // The file the commit installed stays at the destination.
        #expect(try Data(contentsOf: wiring.destinationURL) == wiring.payload)
        await wiring.manager.shutdown()
    }

    @Test("Cancel writes a discard tombstone again before it removes the journal")
    func cancelRewritesTombstoneBeforeRemovingJournal() async throws {
        let wiring = try await DeferredCommitDiskWiring(label: "cancel-rewritten-tombstone")
        defer { wiring.cleanup() }
        try FileManager.default.createDirectory(at: wiring.destinationURL, withIntermediateDirectories: false)
        try wiring.finishTransfer()
        #expect(await waitForTaskState(wiring.task, timeout: 5.0) { $0 == .failed })
        // The tombstone reaches the log, but its fsync fails, so the cancel
        // keeps the journal and the task.
        wiring.fsyncFailure.arm()
        await wiring.manager.cancel(wiring.task)
        #expect(await wiring.manager.task(withId: wiring.task.id) != nil)
        #expect(try wiring.hasJournal())

        // Another write makes the store read the tombstone back.
        try await wiring.persistence.upsert(
            id: "unrelated",
            url: try #require(URL(string: "https://example.invalid/unrelated.bin")),
            destinationURL: wiring.rootURL.appendingPathComponent("unrelated.bin")
        )
        let tombstone = await wiring.persistence.record(forID: wiring.task.id)
        #expect(tombstone?.lifecycle == .terminal)
        #expect(tombstone?.commitOutcome == nil)

        // Nothing says the tombstone survives a power loss, so the next cancel
        // writes it again first, and keeps the journal when that write fails.
        wiring.fsyncFailure.arm()
        await wiring.manager.cancel(wiring.task)
        #expect(await wiring.manager.task(withId: wiring.task.id) != nil)
        #expect(try wiring.hasJournal())

        await wiring.manager.cancel(wiring.task)
        #expect(await wiring.manager.task(withId: wiring.task.id) == nil)
        #expect(try wiring.hasJournal() == false)
        #expect(try await wiring.makeReader().record(forID: wiring.task.id) == nil)
        await wiring.manager.shutdown()
    }

    @Test("Cancel of a failed commit ends the task when the copy next to the destination cannot be removed")
    func cancelEndsTaskWhenDestinationStageCannotBeRemoved() async throws {
        let fixture = try await DeferredCommitFixture(label: "cancel-stuck-stage")
        defer { fixture.cleanup() }
        try await fixture.failCommit()
        // An entry the store never deletes sits where the install writes its
        // copy, as a destination folder that turned unreadable would.
        let stageURL = try fixture.destinationStageURL()
        try FileManager.default.createDirectory(at: stageURL, withIntermediateDirectories: false)

        await fixture.harness.manager.cancel(fixture.task)

        #expect(try fixture.hasJournal() == false)
        #expect(await fixture.harness.manager.task(withId: fixture.task.id) == nil)
        // The tombstone stays, so a launch removes the residue once it can.
        let tombstone = await fixture.harness.persistence.record(forID: fixture.task.id)
        #expect(tombstone?.lifecycle == .terminal)
        #expect(tombstone?.commitOutcome == nil)

        try fixture.unblockDestination()
        let transferCount = fixture.harness.stubSession.createdTasks.count
        await fixture.harness.manager.retry(fixture.task)
        #expect(await fixture.task.state == .failed)
        #expect(fixture.harness.stubSession.createdTasks.count == transferCount)
        await fixture.harness.manager.shutdown()
    }

    @Test("Retry of a running download leaves its finished file admitted")
    func retryOfRunningDownloadKeepsCompletionAdmission() async throws {
        let fixture = try await DeferredCommitFixture(label: "retry-running")
        defer { fixture.cleanup() }

        await fixture.harness.manager.retry(fixture.task)
        #expect(await fixture.task.state == .downloading)
        try fixture.finishTransfer()

        #expect(await waitForTaskState(fixture.task, timeout: 2.0) { $0 == .completed })
        #expect(try Data(contentsOf: fixture.destinationURL) == fixture.payload)
        await fixture.harness.manager.shutdown()
    }

    @Test("A retry while another retry of the same task runs waits for it")
    func retryDuringRetryWaitsForIt() async throws {
        let fixture = try await DeferredCommitFixture(label: "retry-during-retry")
        defer { fixture.cleanup() }
        await fixture.harness.injectCompletion(
            taskIdentifier: fixture.identifier,
            location: nil,
            error: SendableUnderlyingError(
                domain: NSURLErrorDomain,
                code: URLError.networkConnectionLost.rawValue,
                message: "network lost"
            )
        )
        #expect(await waitForTaskState(fixture.task, timeout: 5.0) { $0 == .failed })
        // A stage in progress for the same task id holds the first retry
        // before it claims the task.
        let gate = fixture.harness.completionAdmissionGate
        gate.openAttempt(taskID: fixture.task.id, taskIdentifier: 9_999)
        #expect(gate.beginStaging(taskID: fixture.task.id, taskIdentifier: 9_999))
        let first = Task { await fixture.harness.manager.retry(fixture.task) }
        #expect(
            await waitForDeferredCommitCondition {
                gate.stageWaiterCount(taskID: fixture.task.id) == 1
            }
        )

        // The second retry waits for the first instead of claiming too. A
        // claim of its own could land after the first retry opened its
        // attempt and close it, so the file that attempt finishes would be
        // refused.
        let transferCount = fixture.harness.stubSession.createdTasks.count
        let second = Task { await fixture.harness.manager.retry(fixture.task) }
        #expect(
            await waitForDeferredCommitCondition {
                await fixture.task.manualRetryWaiterCount == 1
            }
        )
        #expect(gate.stageWaiterCount(taskID: fixture.task.id) == 1)

        gate.finishStaging(taskID: fixture.task.id, taskIdentifier: 9_999, journaled: false)
        await first.value
        await second.value
        // The first retry restarted the task, so the second left it alone.
        #expect(fixture.harness.stubSession.createdTasks.count == transferCount + 1)
        let attemptIdentifier = try #require(
            await waitForRuntimeTaskIdentifier(
                manager: fixture.harness.manager,
                task: fixture.task,
                timeout: 5.0
            )
        )
        #expect(attemptIdentifier != fixture.identifier)
        try fixture.finishTransfer(identifier: attemptIdentifier)
        #expect(await waitForTaskState(fixture.task, timeout: 5.0) { $0 == .completed })
        #expect(try Data(contentsOf: fixture.destinationURL) == fixture.payload)
        await fixture.harness.manager.shutdown()
    }
}


/// One started download whose finished payload the production delegate
/// journals. ``failCommit()`` makes the destination unusable first, so the
/// commit fails after the journal and the `.committing` record are durable.
private struct DeferredCommitFixture {
    let harness: StubDownloadHarness
    let rootURL: URL
    let sourceURL: URL
    let destinationURL: URL
    let task: DownloadTask
    let identifier: Int
    let payload: Data

    init(label: String) async throws {
        let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "inno-deferred-commit-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        let outputURL = rootURL.appendingPathComponent("Output", isDirectory: true)
        try FileManager.default.createDirectory(at: outputURL, withIntermediateDirectories: true)
        let harness = try StubDownloadHarness(
            maxRetryCount: 0,
            label: label,
            persistenceBaseDirectoryURL: rootURL
        )
        let sourceURL = try #require(URL(string: "https://example.invalid/\(label).bin"))
        let destinationURL = outputURL.appendingPathComponent("\(label).bin", isDirectory: false)
        let task = await harness.startDownload(url: sourceURL, destinationURL: destinationURL)
        let identifier = try #require(
            await waitForRuntimeTaskIdentifier(manager: harness.manager, task: task, timeout: 5.0)
        )
        #expect(await waitForTaskState(task, timeout: 5.0) { $0 == .downloading })

        self.harness = harness
        self.rootURL = rootURL
        self.sourceURL = sourceURL
        self.destinationURL = destinationURL
        self.task = task
        self.identifier = identifier
        self.payload = Data("payload-of-\(label)".utf8)
    }

    /// A directory at the destination path fails the install's destination
    /// check, as a full volume or a revoked folder fails it in an app.
    func blockDestination() throws {
        try FileManager.default.createDirectory(at: destinationURL, withIntermediateDirectories: false)
    }

    func unblockDestination() throws {
        try FileManager.default.removeItem(at: destinationURL)
    }

    /// Reports the attempt finished through the production delegate, which
    /// journals the payload and queues the completion event.
    ///
    /// - Parameter attemptIdentifier: The attempt that finished; the first
    ///   one when `nil`.
    func finishTransfer(identifier attemptIdentifier: Int? = nil) throws {
        let bodyURL = rootURL.appendingPathComponent(
            "CFNetworkDownload-\(UUID().uuidString).tmp",
            isDirectory: false
        )
        try payload.write(to: bodyURL)
        let attempt = StubDownloadURLTask(
            taskIdentifier: attemptIdentifier ?? identifier,
            request: URLRequest(url: sourceURL)
        )
        attempt.taskDescription = task.id
        harness.delegate.handleFinishedDownload(attempt, location: bodyURL)
    }

    func failCommit() async throws {
        try blockDestination()
        try finishTransfer()
        #expect(await waitForTaskState(task, timeout: 5.0) { $0 == .failed })
        guard case .fileSystemError? = await task.error else {
            Issue.record("Expected the commit to fail with a filesystem error")
            return
        }
        #expect(await harness.persistence.record(forID: task.id)?.lifecycle == .committing)
        #expect(try hasJournal())
    }

    func hasJournal() throws -> Bool {
        try harness.completionStager.hasArtifacts(forTaskID: task.id)
    }

    /// The temporary file an install writes next to the destination.
    func destinationStageURL() throws -> URL {
        let key = try DownloadCompletionStager.stagingKey(forTaskID: task.id)
        return destinationURL.deletingLastPathComponent().appendingPathComponent(
            ".\(destinationURL.lastPathComponent).innonetwork-\(key).commit",
            isDirectory: false
        )
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: rootURL)
    }
}


/// A started download on an append-log store whose next fsync can be made to
/// fail, with the production delegate, so a finished attempt runs the real
/// commit path on real files.
private struct DeferredCommitDiskWiring {
    let manager: DownloadManager
    let persistence: DownloadTaskPersistence
    let delegate: DownloadSessionDelegate
    let rootURL: URL
    let sessionIdentifier: String
    let destinationURL: URL
    let task: DownloadTask
    let identifier: Int
    let payload: Data
    let stager: DownloadCompletionStager
    let fsyncFailure = ArmedFsyncFailure()

    init(label: String) async throws {
        let token = UUID().uuidString
        let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "inno-deferred-commit-disk-\(label)-\(token)",
            isDirectory: true
        )
        let outputURL = rootURL.appendingPathComponent("Output", isDirectory: true)
        try FileManager.default.createDirectory(at: outputURL, withIntermediateDirectories: true)
        let sessionIdentifier = "test.download.deferred-disk.\(label).\(token)"
        let configuration = DownloadConfiguration(
            maxRetryCount: 0,
            maxTotalRetries: 0,
            sessionIdentifier: sessionIdentifier,
            networkMonitor: nil,
            persistenceBaseDirectoryURL: rootURL
        )
        let persistence = try DownloadTaskPersistence(
            sessionIdentifier: sessionIdentifier,
            baseDirectoryURL: rootURL,
            fsync: fsyncFailure.fsync
        )
        let session = StubDownloadURLSession()
        session.enqueue(StubDownloadURLTask())
        let stager = DownloadCompletionStager(
            directoryURL: DownloadCompletionStager.directoryURL(for: configuration)
        )
        let callbacks = DownloadSessionDelegateCallbacks()
        let backgroundCompletionStore = BackgroundCompletionStore()
        let delegate = DownloadSessionDelegate(
            callbacks: callbacks,
            backgroundCompletionStore: backgroundCompletionStore,
            completionStager: stager,
            completionAdmissionGate: DownloadCompletionAdmissionGate(),
            allowsInsecureHTTP: false,
            acceptableStatusCodes: configuration.acceptableStatusCodes
        )
        session.setInvalidationHandler {
            callbacks.handleInvalidation(nil)
        }
        let manager = try DownloadManager(
            configuration: configuration,
            persistence: persistence,
            urlSession: session,
            delegate: delegate,
            callbacks: callbacks,
            backgroundCompletionStore: backgroundCompletionStore,
            completionStager: stager
        )
        let sourceURL = try #require(URL(string: "https://example.invalid/\(label).bin"))
        let destinationURL = outputURL.appendingPathComponent("\(label).bin", isDirectory: false)
        let task = await manager.download(url: sourceURL, to: destinationURL)
        let identifier = try #require(
            await waitForRuntimeTaskIdentifier(manager: manager, task: task, timeout: 5.0)
        )
        #expect(await waitForTaskState(task, timeout: 5.0) { $0 == .downloading })

        self.manager = manager
        self.persistence = persistence
        self.delegate = delegate
        self.rootURL = rootURL
        self.sessionIdentifier = sessionIdentifier
        self.destinationURL = destinationURL
        self.task = task
        self.identifier = identifier
        self.payload = Data("payload-of-\(label)".utf8)
        self.stager = stager
    }

    func hasJournal() throws -> Bool {
        try stager.hasArtifacts(forTaskID: task.id)
    }

    func finishTransfer() throws {
        let bodyURL = rootURL.appendingPathComponent(
            "CFNetworkDownload-\(UUID().uuidString).tmp",
            isDirectory: false
        )
        try payload.write(to: bodyURL)
        let attempt = StubDownloadURLTask(
            taskIdentifier: identifier,
            request: URLRequest(url: task.url)
        )
        attempt.taskDescription = task.id
        delegate.handleFinishedDownload(attempt, location: bodyURL)
    }

    /// A second store on the same files, as the next launch opens them.
    func makeReader() throws -> DownloadTaskPersistence {
        try DownloadTaskPersistence(sessionIdentifier: sessionIdentifier, baseDirectoryURL: rootURL)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: rootURL)
    }
}


/// Fails the next fsync once it is armed, after the bytes it was to make
/// durable have been written.
private final class ArmedFsyncFailure: Sendable {
    private let isArmed = OSAllocatedUnfairLock(initialState: false)

    func arm() {
        isArmed.withLock { $0 = true }
    }

    var fsync: @Sendable (Int32) -> Int32 {
        { [isArmed] descriptor in
            let fails = isArmed.withLock { armed -> Bool in
                defer { armed = false }
                return armed
            }
            guard fails else { return Darwin.fsync(descriptor) }
            errno = EIO
            return -1
        }
    }
}


private actor DeferredCommitStateRecorder {
    private(set) var states: [DownloadState] = []

    func record(_ state: DownloadState) {
        states.append(state)
    }
}


private func waitForDeferredCommitCondition(
    timeout: TimeInterval = 2.0,
    _ condition: @escaping @Sendable () async -> Bool
) async -> Bool {
    // A monotonic deadline: a wall-clock change during the run cannot cut
    // the wait short or stretch it.
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(TestWaitBudget.upperBound(timeout)))
    while clock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}
