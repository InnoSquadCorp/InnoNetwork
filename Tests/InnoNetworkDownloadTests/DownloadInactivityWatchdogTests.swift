import Foundation
import InnoNetworkTestSupport
import Testing

@testable import InnoNetwork
@testable import InnoNetworkDownload

@Suite("Download Inactivity Watchdog Tests")
struct DownloadInactivityWatchdogTests {

    @Test("Stalled task is cancelled after taskInactivityTimeout elapses")
    func stalledTaskIsCancelledAfterTimeout() async throws {
        let harness = try StubDownloadHarness(
            taskInactivityTimeout: .milliseconds(150),
            label: "inactivity-stall"
        )
        let task = await harness.startDownload()
        let taskIdentifier = try #require(
            await waitForRuntimeTaskIdentifier(manager: harness.manager, task: task)
        )

        // One progress event seeds `lastProgressAt`; no further progress
        // arrives, so the watchdog should observe a stall.
        harness.injectDelegateProgress(
            taskIdentifier: taskIdentifier,
            bytesWritten: 32,
            totalBytesWritten: 32,
            totalBytesExpectedToWrite: 1024
        )

        let cancelled = await waitFor(timeout: 2.0) {
            harness.stubTask.cancelCount >= 1
        }
        #expect(cancelled, "watchdog should cancel the stalled URLSession task")
        #expect(await task.state == .cancelled, "watchdog cancellation should terminally mark the task as cancelled")

        await harness.manager.shutdown()
    }

    @Test("Task with no first progress callback is cancelled after timeout")
    func taskWithoutFirstProgressIsCancelledAfterTimeout() async throws {
        let harness = try StubDownloadHarness(
            taskInactivityTimeout: .milliseconds(150),
            label: "inactivity-no-first-progress"
        )
        let task = await harness.startDownload()
        _ = try #require(
            await waitForRuntimeTaskIdentifier(manager: harness.manager, task: task)
        )

        let cancelled = await waitFor(timeout: 2.0) {
            harness.stubTask.cancelCount >= 1
        }
        #expect(cancelled, "watchdog should cancel a task that never reports initial progress")
        #expect(await task.state == .cancelled, "watchdog cancellation should not leave the task stuck downloading")

        await harness.manager.shutdown()
    }

    @Test("Watchdog leaves an actively-progressing task alone")
    func activeTaskIsNotCancelledByWatchdog() async throws {
        let harness = try StubDownloadHarness(
            taskInactivityTimeout: .seconds(1),
            label: "inactivity-active"
        )
        let task = await harness.startDownload()
        let taskIdentifier = try #require(
            await waitForRuntimeTaskIdentifier(manager: harness.manager, task: task)
        )

        // Keep refreshing lastProgressAt at a cadence well below the timeout
        // for longer than the timeout itself. The larger timeout avoids
        // turning hosted-runner scheduling stalls into false inactivity.
        for tick in 0..<12 {
            harness.injectDelegateProgress(
                taskIdentifier: taskIdentifier,
                bytesWritten: 16,
                totalBytesWritten: Int64(16 * (tick + 1)),
                totalBytesExpectedToWrite: 1024
            )
            try await Task.sleep(for: .milliseconds(100))
        }

        #expect(
            harness.stubTask.cancelCount == 0,
            "watchdog must not cancel a task that is still making progress")

        await harness.manager.shutdown()
    }

    @Test("Resume after long pause does not trigger watchdog cancel on the fresh attempt")
    func resumeAfterPauseDoesNotImmediatelyCancel() async throws {
        let downloadURL = URL(string: "https://example.invalid/file.zip")!
        let resumedStub = StubDownloadURLTask(request: URLRequest(url: downloadURL))
        let harness = try StubDownloadHarness(
            taskInactivityTimeout: .milliseconds(150),
            label: "inactivity-pause-resume",
            prequeuedStubs: [resumedStub]
        )
        let resumeData = Data("resume-payload".utf8)
        harness.stubTask.scriptCancelResumeData(resumeData)

        let task = await harness.startDownload(url: downloadURL)
        let initialIdentifier = try #require(
            await waitForRuntimeTaskIdentifier(manager: harness.manager, task: task)
        )

        // Seed `lastProgressAt` with a real timestamp, then pause for
        // *longer than the inactivity timeout*. Without resetting the
        // timestamp on resume, the next watchdog tick would compare
        // `now` to the pre-pause instant and cancel the resumed task
        // before its first progress callback arrives.
        harness.injectDelegateProgress(
            taskIdentifier: initialIdentifier,
            bytesWritten: 32,
            totalBytesWritten: 32,
            totalBytesExpectedToWrite: 1024
        )
        await harness.manager.pause(task)
        try await Task.sleep(for: .milliseconds(300))

        await harness.manager.resume(task)

        // Give the watchdog at least one tick post-resume (cadence is
        // `timeout / 2 == 75ms`) to attempt a stale cancellation.
        try await Task.sleep(for: .milliseconds(100))

        #expect(
            resumedStub.cancelCount == 0,
            "watchdog must not cancel a freshly resumed task before its first progress callback"
        )

        await harness.manager.cancel(task)
        await harness.manager.shutdown()
    }

    @Test("Retry backoff without a live URL task is not treated as inactivity")
    func retryBackoffIsNotCancelledAsInactive() async throws {
        let retryStub = StubDownloadURLTask()
        let harness = try StubDownloadHarness(
            maxRetryCount: 1,
            maxTotalRetries: 1,
            retryDelay: 0.5,
            taskInactivityTimeout: .milliseconds(150),
            label: "inactivity-retry-backoff",
            prequeuedStubs: [retryStub]
        )
        let task = await harness.startDownload()
        let firstIdentifier = try #require(
            await waitForRuntimeTaskIdentifier(manager: harness.manager, task: task)
        )

        let failure = Task {
            await harness.injectCompletion(
                taskIdentifier: firstIdentifier,
                error: SendableUnderlyingError(
                    domain: NSURLErrorDomain,
                    code: URLError.networkConnectionLost.rawValue,
                    message: "retry after backoff"
                )
            )
        }

        try await Task.sleep(for: .milliseconds(300))
        #expect(await task.state == .downloading)
        #expect(await task.error == nil)

        await failure.value
        let retryIdentifier = try #require(
            await waitForRuntimeTaskIdentifier(manager: harness.manager, task: task)
        )
        #expect(retryIdentifier == retryStub.taskIdentifier)
        #expect(await task.state == .downloading)
        await harness.manager.cancel(task)
        await harness.manager.shutdown()
    }

    @Test("Watchdog is disabled when configuration sets a nil timeout")
    func watchdogStaysOffWhenTimeoutIsNil() async throws {
        let harness = try StubDownloadHarness(
            taskInactivityTimeout: nil,
            label: "inactivity-disabled"
        )
        let task = await harness.startDownload()
        let taskIdentifier = try #require(
            await waitForRuntimeTaskIdentifier(manager: harness.manager, task: task)
        )

        harness.injectDelegateProgress(
            taskIdentifier: taskIdentifier,
            bytesWritten: 8,
            totalBytesWritten: 8,
            totalBytesExpectedToWrite: 1024
        )
        try await Task.sleep(for: .milliseconds(300))

        #expect(
            harness.stubTask.cancelCount == 0,
            "no watchdog should run when taskInactivityTimeout is nil")

        await harness.manager.shutdown()
    }

    // MARK: - Busy consumer and journaled completions
    //
    // These tests drive the watchdog sweep directly with a short timeout. The
    // configured timeout is long, so the background poll never ticks during a
    // test. Barriers decide what has happened; the only sleep lets more than
    // the sweep's timeout elapse.

    @Test("Progress reported while the consumer is blocked on another commit keeps a task alive")
    func progressReportedDuringBlockedCommitKeepsTaskAlive() async throws {
        let fixture = try WatchdogCommitFixture(label: "inactivity-busy-consumer")
        defer { fixture.cleanup() }
        let blocker = try await fixture.startDownload(name: "blocker")
        let healthy = try await fixture.startDownload(name: "healthy")
        await fixture.harness.manager.cancelInactiveDownloads(timeout: fixture.sweepTimeout)

        fixture.harness.injectDelegateProgress(
            taskIdentifier: healthy.identifier,
            bytesWritten: 16,
            totalBytesWritten: 16,
            totalBytesExpectedToWrite: 1024
        )
        #expect(
            await waitForWatchdogCondition {
                await healthy.task.progress.totalBytesWritten == 16
            }
        )

        // Block the single delegate consumer inside the blocker's commit.
        await fixture.harness.store.suspendUpserts()
        try fixture.finish(blocker)
        #expect(
            await waitForWatchdogCondition {
                await fixture.harness.store.pendingUpsertCount == 1
            }
        )

        try await Task.sleep(for: fixture.sweepTimeout * 3)
        // URLSession keeps reporting bytes; the blocked consumer cannot apply
        // them yet.
        fixture.harness.injectDelegateProgress(
            taskIdentifier: healthy.identifier,
            bytesWritten: 16,
            totalBytesWritten: 32,
            totalBytesExpectedToWrite: 1024
        )
        await fixture.harness.manager.cancelInactiveDownloads(timeout: fixture.sweepTimeout)

        #expect(
            await healthy.task.progress.totalBytesWritten == 16,
            "the consumer must still be blocked when the watchdog sweeps"
        )
        #expect(await healthy.task.state == .downloading)
        #expect(healthy.urlTask.cancelCount == 0, "reported progress must keep the task alive")

        await fixture.harness.store.resumeUpserts()
        #expect(await waitForTaskState(blocker.task, timeout: 5.0) { $0.isTerminal })
        #expect(await blocker.task.state == .completed)
        #expect(
            await waitForWatchdogCondition {
                await healthy.task.progress.totalBytesWritten == 32
            }
        )
        #expect(await healthy.task.state == .downloading)

        await fixture.harness.manager.cancel(healthy.task)
        await fixture.harness.manager.shutdown()
    }

    @Test("A finished payload queued behind a blocked consumer is not cancelled and completes")
    func queuedJournaledCompletionIsNotCancelled() async throws {
        let fixture = try WatchdogCommitFixture(label: "inactivity-queued-journal")
        defer { fixture.cleanup() }
        let blocker = try await fixture.startDownload(name: "blocker")
        let finished = try await fixture.startDownload(name: "finished")
        await fixture.harness.manager.cancelInactiveDownloads(timeout: fixture.sweepTimeout)

        await fixture.harness.store.suspendUpserts()
        try fixture.finish(blocker)
        #expect(
            await waitForWatchdogCondition {
                await fixture.harness.store.pendingUpsertCount == 1
            }
        )
        // The delegate journals the finished payload synchronously; its
        // completion event waits behind the blocked consumer.
        try fixture.finish(finished)
        #expect(try fixture.harness.completionStager.hasArtifacts(forTaskID: finished.task.id))

        try await Task.sleep(for: fixture.sweepTimeout * 3)
        await fixture.harness.manager.cancelInactiveDownloads(timeout: fixture.sweepTimeout)

        #expect(await finished.task.state == .downloading)
        #expect(finished.urlTask.cancelCount == 0)

        await fixture.harness.store.resumeUpserts()
        #expect(await waitForTaskState(blocker.task, timeout: 5.0) { $0.isTerminal })
        #expect(await waitForTaskState(finished.task, timeout: 5.0) { $0.isTerminal })
        #expect(await blocker.task.state == .completed)
        #expect(await finished.task.state == .completed)
        #expect(try Data(contentsOf: finished.task.destinationURL) == fixture.body(for: finished))

        await fixture.harness.manager.shutdown()
    }

    @Test("A journal written before the completion event is delivered wins over the watchdog")
    func journalBeforeDeliveredCompletionIsNotCancelled() async throws {
        let fixture = try WatchdogCommitFixture(label: "inactivity-undelivered-journal")
        defer { fixture.cleanup() }
        let started = try await fixture.startDownload(name: "journaled")
        await fixture.harness.manager.cancelInactiveDownloads(timeout: fixture.sweepTimeout)

        // Reproduce the delegate between journaling the payload and handing
        // its completion to the manager.
        let gate = fixture.harness.completionAdmissionGate
        #expect(gate.beginStaging(taskID: started.task.id, taskIdentifier: started.identifier))
        let bodyURL = try fixture.writeBody(for: started)
        let staged = try fixture.harness.completionStager.stage(
            bodyURL,
            taskID: started.task.id,
            originalRequestURL: started.sourceURL,
            currentRequestURL: started.sourceURL
        )
        gate.finishStaging(taskID: started.task.id, taskIdentifier: started.identifier, journaled: true)

        try await Task.sleep(for: fixture.sweepTimeout * 3)
        await fixture.harness.manager.cancelInactiveDownloads(timeout: fixture.sweepTimeout)

        #expect(await started.task.state == .downloading)
        #expect(started.urlTask.cancelCount == 0)

        fixture.harness.injectDelegateCompletion(
            taskIdentifier: started.identifier,
            taskDescription: started.task.id,
            requestURL: started.sourceURL,
            journaled: staged
        )
        #expect(await waitForTaskState(started.task, timeout: 5.0) { $0.isTerminal })
        #expect(await started.task.state == .completed)
        #expect(try Data(contentsOf: started.task.destinationURL) == fixture.body(for: started))

        await fixture.harness.manager.shutdown()
    }

    // MARK: - Activity between the stall decision and the final cancel

    @Test("Bytes reported before the cancellation claim keep a stalled-looking attempt alive")
    func activityBeforeClaimPreventsCancel() async throws {
        let fixture = try WatchdogCommitFixture(label: "inactivity-activity-before-claim")
        defer { fixture.cleanup() }
        let started = try await fixture.startDownload(name: "revived-before-claim")
        let points = try await fixture.sweepWithActivity(
            for: started,
            at: .willClaimCancellation(taskIdentifier: started.identifier)
        )

        #expect(points == [.willClaimCancellation(taskIdentifier: started.identifier)])
        #expect(await started.task.state == .downloading)
        #expect(started.urlTask.cancelCount == 0)
        try await fixture.expectCompletionAdmitted(for: started)
        await fixture.harness.manager.shutdown()
    }

    @Test("Bytes reported while the attempt is reserved for cancellation keep it alive")
    func activityAfterReservationPreventsCancel() async throws {
        let fixture = try WatchdogCommitFixture(label: "inactivity-activity-after-reservation")
        defer { fixture.cleanup() }
        let started = try await fixture.startDownload(name: "revived-after-reservation")
        let points = try await fixture.sweepWithActivity(
            for: started,
            at: .didReserveCancellation(taskIdentifier: started.identifier)
        )

        // The reservation leaves completion admission open, so the sweep can
        // still back out when URLSession reports bytes before it commits.
        #expect(
            points == [
                .willClaimCancellation(taskIdentifier: started.identifier),
                .didReserveCancellation(taskIdentifier: started.identifier),
            ]
        )
        #expect(await started.task.state == .downloading)
        #expect(started.urlTask.cancelCount == 0)
        try await fixture.expectCompletionAdmitted(for: started)
        await fixture.harness.manager.shutdown()
    }

    @Test("A completion that arrives while the attempt is reserved for cancellation completes the task")
    func completionAfterReservationCompletes() async throws {
        let fixture = try WatchdogCommitFixture(label: "inactivity-completion-after-reservation")
        defer { fixture.cleanup() }
        let started = try await fixture.startDownload(name: "finished-after-reservation")
        let harness = fixture.harness
        let identifier = started.identifier
        await harness.manager.cancelInactiveDownloads(timeout: fixture.sweepTimeout)
        try await Task.sleep(for: fixture.sweepTimeout * 3)

        // Once the sweep has reserved the attempt, URLSession finishes it
        // without reporting more bytes. The finished file must win.
        let finishedAfterReservation = WatchdogProbe<Bool>()
        await harness.manager.setInactivitySweepObserver { point in
            guard point == .didReserveCancellation(taskIdentifier: identifier) else { return }
            do {
                try fixture.finish(started)
                await finishedAfterReservation.set(true)
            } catch {
                Issue.record("Could not deliver the finished attempt: \(error)")
            }
        }
        await harness.manager.cancelInactiveDownloads(timeout: fixture.sweepTimeout)
        await harness.manager.setInactivitySweepObserver(nil)

        #expect(await finishedAfterReservation.value == true)
        #expect(started.urlTask.cancelCount == 0)
        #expect(await waitForTaskState(started.task, timeout: 5.0) { $0.isTerminal })
        #expect(await started.task.state == .completed, "the watchdog must not lose a file that finished in time")
        #expect(try Data(contentsOf: started.task.destinationURL) == fixture.body(for: started))
        await harness.manager.shutdown()
    }

    @Test("A pause in flight when the sweep would commit keeps the task paused with its resume data")
    func pauseInFlightWinsOverReservation() async throws {
        let fixture = try WatchdogCommitFixture(label: "inactivity-pause-in-flight")
        defer { fixture.cleanup() }
        let started = try await fixture.startDownload(name: "paused-while-reserved")
        let harness = fixture.harness
        let identifier = started.identifier
        let resumeData = Data("resume-of-paused-while-reserved".utf8)
        started.urlTask.suspendCancelByProducingResumeData()
        await harness.manager.cancelInactiveDownloads(timeout: fixture.sweepTimeout)
        try await Task.sleep(for: fixture.sweepTimeout * 3)

        // Once the sweep has reserved the attempt, a pause takes it and waits
        // for URLSession's resume data. The pause began first, so it must
        // win: the sweep may not cancel the attempt and remove the record.
        let pause = WatchdogProbe<Task<Void, Never>>()
        let pauseWaitsForResumeData = WatchdogProbe<Bool>()
        await harness.manager.setInactivitySweepObserver { point in
            guard point == .didReserveCancellation(taskIdentifier: identifier) else { return }
            await pause.set(Task { await harness.manager.pause(started.task) })
            await pauseWaitsForResumeData.set(
                await waitForCancelByProducingResumeDataCount(started.urlTask, atLeast: 1, timeout: 5.0)
            )
        }
        await harness.manager.cancelInactiveDownloads(timeout: fixture.sweepTimeout)
        await harness.manager.setInactivitySweepObserver(nil)

        #expect(await pauseWaitsForResumeData.value == true)
        started.urlTask.completeCancelByProducingResumeData(with: resumeData)
        let pauseTask = try #require(await pause.value)
        await pauseTask.value

        #expect(started.urlTask.cancelCount == 0, "the sweep must not cancel an attempt that a pause owns")
        #expect(await started.task.state == .paused)
        #expect(await started.task.resumeData == resumeData)
        #expect(await harness.store.record(forID: started.task.id) != nil)
        await harness.manager.shutdown()
    }

    @Test("Bytes reported after the cancellation is committed do not stop it in that sweep")
    func activityAfterCommitStillCancels() async throws {
        let fixture = try WatchdogCommitFixture(label: "inactivity-activity-after-commit")
        defer { fixture.cleanup() }
        let started = try await fixture.startDownload(name: "revived-after-commit")
        let points = try await fixture.sweepWithActivity(
            for: started,
            at: .didCommitCancellation(taskIdentifier: started.identifier)
        )

        #expect(points.last == .didCommitCancellation(taskIdentifier: started.identifier))
        // Like `cancel(_:)`, the watchdog never backs out once it committed:
        // the attempt's completion admission is closed by then.
        #expect(await started.task.state == .cancelled)
        #expect(started.urlTask.cancelCount >= 1)
        await fixture.harness.manager.shutdown()
    }

    @Test("A success completion refused after the cancellation is committed ends the task cancelled")
    func completionRefusedAfterCommitEndsCancelled() async throws {
        let fixture = try WatchdogCommitFixture(label: "inactivity-completion-after-commit")
        defer { fixture.cleanup() }
        let started = try await fixture.startDownload(name: "finished-after-commit")
        let harness = fixture.harness
        let identifier = started.identifier
        await harness.manager.cancelInactiveDownloads(timeout: fixture.sweepTimeout)
        try await Task.sleep(for: fixture.sweepTimeout * 3)

        // After the commit, URLSession finishes the attempt. The closed
        // admission refuses the stage, so no completion event is ever sent
        // for it, and the task must not be left downloading.
        let finishedAfterCommit = WatchdogProbe<Bool>()
        await harness.manager.setInactivitySweepObserver { point in
            guard point == .didCommitCancellation(taskIdentifier: identifier) else { return }
            do {
                try fixture.finish(started)
                await finishedAfterCommit.set(true)
            } catch {
                Issue.record("Could not deliver the finished attempt: \(error)")
            }
        }
        await harness.manager.cancelInactiveDownloads(timeout: fixture.sweepTimeout)
        await harness.manager.setInactivitySweepObserver(nil)

        #expect(await finishedAfterCommit.value == true)
        #expect(try harness.completionStager.hasArtifacts(forTaskID: started.task.id) == false)
        #expect(await started.task.state == .cancelled)
        #expect(started.urlTask.cancelCount >= 1)
        await harness.manager.shutdown()
    }

    // MARK: - Pruning during a sweep

    @Test("A failure delivered for an attempt registered during a sweep is not pruned into a cancel")
    func failureDeliveredDuringSweepSurvivesPrune() async throws {
        let fixture = try WatchdogCommitFixture(label: "inactivity-prune-late-attempt")
        defer { fixture.cleanup() }
        let harness = fixture.harness
        let blocker = try await fixture.startDownload(name: "blocker")

        // Block the single delegate consumer inside the blocker's commit.
        await harness.store.suspendTerminalWrites()
        try fixture.finish(blocker)
        #expect(
            await waitForWatchdogCondition {
                await harness.store.pendingTerminalWriteCount == 1
            }
        )

        // Right after the sweep collected its live attempts, a new attempt
        // registers and URLSession delivers its retryable failure.
        let late = WatchdogProbe<WatchdogCommitFixture.StartedDownload>()
        await harness.manager.setInactivitySweepObserver { point in
            guard point == .liveAttemptsCollected, await late.value == nil else { return }
            guard let download = try? await fixture.startDownload(name: "late") else { return }
            harness.injectDelegateCompletion(
                taskIdentifier: download.identifier,
                error: SendableUnderlyingError(URLError(.timedOut))
            )
            await late.set(download)
        }
        await harness.manager.cancelInactiveDownloads(timeout: fixture.sweepTimeout)
        await harness.manager.setInactivitySweepObserver(nil)
        let lateDownload = try #require(await late.value)

        await harness.manager.cancelInactiveDownloads(timeout: fixture.sweepTimeout)
        try await Task.sleep(for: fixture.sweepTimeout * 3)
        // A cancel would block in the suspended terminal write, so the final
        // sweep runs aside and the test waits for it to return or to cancel.
        let sweepFinished = WatchdogProbe<Bool>()
        let sweep = Task {
            await harness.manager.cancelInactiveDownloads(timeout: fixture.sweepTimeout)
            await sweepFinished.set(true)
        }
        #expect(
            await waitForWatchdogCondition {
                let finished = await sweepFinished.value == true
                let cancelled = await lateDownload.task.state == .cancelled
                return finished || cancelled
            }
        )
        #expect(await lateDownload.task.state == .downloading)
        #expect(lateDownload.urlTask.cancelCount == 0)

        await harness.store.resumeTerminalWrites()
        await sweep.value
        #expect(await waitForTaskState(blocker.task, timeout: 5.0) { $0.isTerminal })
        #expect(await blocker.task.state == .completed)
        // The delivered failure is handled as a retry, not a terminal cancel.
        #expect(
            await waitForWatchdogCondition {
                await lateDownload.task.totalRetryCount == 1
            }
        )
        #expect(await lateDownload.task.state == .downloading)

        await harness.manager.cancel(lateDownload.task)
        await harness.manager.shutdown()
    }

    // MARK: - Process suspension

    @Test("The first tick after the process was suspended forgives the suspension instead of cancelling")
    func tickAfterSuspensionForgivesSuspension() async throws {
        let fixture = try WatchdogCommitFixture(label: "inactivity-suspended")
        defer { fixture.cleanup() }
        let harness = fixture.harness
        let started = try await fixture.startDownload(name: "suspended")
        let timeout = fixture.sweepTimeout
        let cadence = timeout / 2
        // URLSession reported bytes, then the process stopped running for
        // longer than the timeout while the system kept the transfer going.
        harness.injectDelegateProgress(
            taskIdentifier: started.identifier,
            bytesWritten: 16,
            totalBytesWritten: 16,
            totalBytesExpectedToWrite: 1024
        )
        try await Task.sleep(for: timeout * 3)

        // The first tick after the process resumes starts long after the
        // previous one.
        let resumedAt = ContinuousClock.now
        await harness.manager.runInactivityWatchdogTick(
            timeout: timeout,
            cadence: cadence,
            sinceLastTick: timeout * 30
        )

        #expect(started.urlTask.cancelCount == 0)
        #expect(await started.task.state == .downloading)
        // A gap this long is forgiven up to the present.
        let ledger = try #require(await harness.manager.transferActivityLedger)
        let lastActivity = try #require(ledger.lastActivity(taskIdentifier: started.identifier))
        #expect(lastActivity >= resumedAt)

        // A transfer that stays silent after the restart is still cancelled.
        try await Task.sleep(for: timeout * 3)
        await harness.manager.runInactivityWatchdogTick(
            timeout: timeout,
            cadence: cadence,
            sinceLastTick: cadence
        )
        #expect(await started.task.state == .cancelled)
        #expect(started.urlTask.cancelCount >= 1)
        await harness.manager.shutdown()
    }

    @Test("A tick that is late only because the previous sweep was long does not erase a stall")
    func longSweepDoesNotEraseStall() async throws {
        let fixture = try WatchdogCommitFixture(label: "inactivity-long-sweep")
        defer { fixture.cleanup() }
        let harness = fixture.harness
        let started = try await fixture.startDownload(name: "stalled")
        let timeout = fixture.sweepTimeout
        let cadence = timeout / 2
        await harness.manager.cancelInactiveDownloads(timeout: timeout)
        try await Task.sleep(for: timeout * 3)

        // A sweep that took longer than a cadence pushes the next tick past
        // two cadences, which looks like a suspension.
        await harness.manager.runInactivityWatchdogTick(
            timeout: timeout,
            cadence: cadence,
            sinceLastTick: cadence * 3
        )
        #expect(started.urlTask.cancelCount == 0)

        // Only the time beyond one cadence was forgiven, so the next tick on
        // schedule still finds the attempt silent for longer than the timeout.
        await harness.manager.runInactivityWatchdogTick(
            timeout: timeout,
            cadence: cadence,
            sinceLastTick: cadence
        )
        #expect(await started.task.state == .cancelled)
        #expect(started.urlTask.cancelCount >= 1)
        await harness.manager.shutdown()
    }

    @Test("A tick after a suspension shorter than a cadence counts only running time")
    func shortSuspensionCountsOnlyRunningTime() async throws {
        let fixture = try WatchdogCommitFixture(label: "inactivity-short-suspension")
        defer { fixture.cleanup() }
        let harness = fixture.harness
        let quiet = try await fixture.startDownload(name: "quiet")
        let stalled = try await fixture.startDownload(name: "stalled")
        let timeout = Duration.seconds(10)
        let cadence = timeout / 2
        let ledger = try #require(await harness.manager.transferActivityLedger)
        // The tick comes 8 seconds after the previous one, short of the two
        // cadences that mark a suspension: the process stood still for the 3
        // seconds beyond the cadence. Without them, one attempt has been
        // silent for 9 seconds of running time and the other for 11.
        let now = ContinuousClock.now
        ledger.recordActivity(taskIdentifier: quiet.identifier, at: now.advanced(by: .seconds(-12)))
        ledger.recordActivity(taskIdentifier: stalled.identifier, at: now.advanced(by: .seconds(-14)))

        await harness.manager.runInactivityWatchdogTick(
            timeout: timeout,
            cadence: cadence,
            sinceLastTick: .seconds(8)
        )

        #expect(quiet.urlTask.cancelCount == 0)
        #expect(await quiet.task.state == .downloading)
        #expect(ledger.lastActivity(taskIdentifier: quiet.identifier) == now.advanced(by: .seconds(-9)))
        #expect(await stalled.task.state == .cancelled)
        #expect(stalled.urlTask.cancelCount >= 1)
        await harness.manager.shutdown()
    }

    // MARK: - Helpers

    private func waitForWatchdogCondition(
        timeout: TimeInterval = 5.0,
        _ condition: @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(TestWaitBudget.upperBound(timeout))
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await condition()
    }

    private func waitForRuntimeTaskIdentifier(
        manager: DownloadManager,
        task: DownloadTask,
        timeout: TimeInterval = 2.0
    ) async -> Int? {
        let deadline = Date().addingTimeInterval(TestWaitBudget.upperBound(timeout))
        while Date() < deadline {
            if let identifier = await manager.runtimeTaskIdentifier(for: task) {
                return identifier
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return nil
    }

    private func waitFor(
        timeout: TimeInterval,
        condition: @Sendable () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(TestWaitBudget.upperBound(timeout))
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }
}


@Suite("Download Transfer Activity Ledger Tests")
struct DownloadTransferActivityLedgerTests {

    @Test("An entry written after the prune mark survives a prune computed from an older live set")
    func entryWrittenAfterMarkSurvivesPrune() {
        let ledger = DownloadTransferActivityLedger()
        let start = ContinuousClock.now
        ledger.recordActivity(taskIdentifier: 1, at: start)
        ledger.recordActivity(taskIdentifier: 2, at: start)

        let mark = ledger.pruneMark()
        // Attempt 3 registers and delivers its failure after the mark, so the
        // live set below does not contain it.
        ledger.recordCompletionDelivered(taskIdentifier: 3, at: start)
        ledger.retainEntries(for: [2], writtenAfter: mark)

        #expect(ledger.lastActivity(taskIdentifier: 1) == nil, "a retired entry written before the mark is pruned")
        #expect(ledger.lastActivity(taskIdentifier: 2) == start)
        #expect(ledger.hasDeliveredCompletion(taskIdentifier: 3))
        #expect(ledger.observe(taskIdentifier: 3, now: start) == .completionDelivered)

        // The next sweep's mark covers attempt 3; once it is retired, it goes.
        ledger.retainEntries(for: [2], writtenAfter: ledger.pruneMark())
        #expect(ledger.hasDeliveredCompletion(taskIdentifier: 3) == false)
        #expect(ledger.entryCount == 1)
    }

    @Test("A write to an existing entry after the mark also protects it from that prune")
    func rewrittenEntrySurvivesPrune() {
        let ledger = DownloadTransferActivityLedger()
        let start = ContinuousClock.now
        ledger.recordActivity(taskIdentifier: 7, at: start)
        let mark = ledger.pruneMark()
        ledger.recordCompletionDelivered(taskIdentifier: 7, at: start)

        ledger.retainEntries(for: [], writtenAfter: mark)

        #expect(ledger.hasDeliveredCompletion(taskIdentifier: 7))
    }

    @Test("Discounting inactivity moves pending attempts forward, never past now, and leaves delivered ones")
    func discountMovesPendingEntriesForward() {
        let ledger = DownloadTransferActivityLedger()
        let start = ContinuousClock.now
        let now = start.advanced(by: .seconds(20))
        ledger.recordActivity(taskIdentifier: 1, at: start)
        ledger.recordActivity(taskIdentifier: 2, at: start.advanced(by: .seconds(15)))
        ledger.recordCompletionDelivered(taskIdentifier: 3, at: start)

        ledger.discountInactivity(by: .seconds(10), upTo: now)

        #expect(ledger.lastActivity(taskIdentifier: 1) == start.advanced(by: .seconds(10)))
        #expect(ledger.lastActivity(taskIdentifier: 2) == now, "a discounted instant never passes now")
        #expect(ledger.lastActivity(taskIdentifier: 3) == start)
        #expect(ledger.observe(taskIdentifier: 3, now: now) == .completionDelivered)
    }

    @Test("Only a tick more than two cadences after the previous one follows a suspension")
    func suspensionNeedsMoreThanTwoCadences() {
        let cadence = Duration.seconds(5)
        #expect(DownloadManager.inactivityTickFollowsSuspension(sinceLastTick: cadence, cadence: cadence) == false)
        #expect(
            DownloadManager.inactivityTickFollowsSuspension(sinceLastTick: cadence * 2, cadence: cadence) == false
        )
        #expect(
            DownloadManager.inactivityTickFollowsSuspension(
                sinceLastTick: cadence * 2 + .milliseconds(1),
                cadence: cadence
            )
        )
    }
}


/// A stub harness whose watchdog is configured but never ticks on its own, so
/// a test drives each sweep with ``sweepTimeout`` and finishes attempts
/// through the production delegate.
struct WatchdogCommitFixture {
    struct StartedDownload {
        let task: DownloadTask
        let identifier: Int
        let urlTask: StubDownloadURLTask
        let sourceURL: URL
        let name: String
    }

    let harness: StubDownloadHarness
    let rootURL: URL
    let sweepTimeout: Duration = .milliseconds(100)

    init(label: String) throws {
        let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "inno-download-watchdog-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        self.rootURL = rootURL
        self.harness = try StubDownloadHarness(
            taskInactivityTimeout: .seconds(3600),
            label: label,
            persistenceBaseDirectoryURL: rootURL
        )
    }

    func startDownload(name: String) async throws -> StartedDownload {
        let sourceURL = try #require(URL(string: "https://example.invalid/\(name).bin"))
        let task = await harness.startDownload(
            url: sourceURL,
            destinationURL: rootURL.appendingPathComponent("\(name).bin", isDirectory: false)
        )
        let identifier = try #require(
            await waitForRuntimeTaskIdentifier(manager: harness.manager, task: task, timeout: 5.0)
        )
        let urlTask = try #require(
            harness.stubSession.createdTasks.first { $0.taskIdentifier == identifier }
        )
        #expect(await waitForTaskState(task, timeout: 5.0) { $0 == .downloading })
        return StartedDownload(
            task: task,
            identifier: identifier,
            urlTask: urlTask,
            sourceURL: sourceURL,
            name: name
        )
    }

    func body(for download: StartedDownload) -> Data {
        Data("payload-of-\(download.name)".utf8)
    }

    /// Writes the file Foundation would hand to `didFinishDownloadingTo`.
    func writeBody(for download: StartedDownload) throws -> URL {
        let bodyURL = rootURL.appendingPathComponent(
            "CFNetworkDownload-\(download.name).tmp",
            isDirectory: false
        )
        try body(for: download).write(to: bodyURL)
        return bodyURL
    }

    /// Reports the attempt finished through the production delegate, which
    /// journals the payload synchronously and queues the completion event.
    func finish(_ download: StartedDownload) throws {
        let attempt = StubDownloadURLTask(
            taskIdentifier: download.identifier,
            request: URLRequest(url: download.sourceURL)
        )
        attempt.taskDescription = download.task.id
        harness.delegate.handleFinishedDownload(attempt, location: try writeBody(for: download))
    }

    /// Makes `download` look stalled, then runs one sweep in which URLSession
    /// reports bytes for it exactly when the sweep reaches `point`. Returns
    /// the sweep points observed for the attempt.
    func sweepWithActivity(
        for download: StartedDownload,
        at point: DownloadInactivitySweepPoint
    ) async throws -> [DownloadInactivitySweepPoint] {
        await harness.manager.cancelInactiveDownloads(timeout: sweepTimeout)
        try await Task.sleep(for: sweepTimeout * 3)
        let observed = WatchdogProbe<[DownloadInactivitySweepPoint]>()
        let harness = self.harness
        let identifier = download.identifier
        await harness.manager.setInactivitySweepObserver { reached in
            switch reached {
            case .willClaimCancellation(identifier), .didReserveCancellation(identifier),
                .didCommitCancellation(identifier):
                await observed.append(reached)
            default:
                return
            }
            guard reached == point else { return }
            harness.injectDelegateProgress(
                taskIdentifier: identifier,
                bytesWritten: 8,
                totalBytesWritten: 8,
                totalBytesExpectedToWrite: 1024
            )
        }
        await harness.manager.cancelInactiveDownloads(timeout: sweepTimeout)
        await harness.manager.setInactivitySweepObserver(nil)
        return await observed.value ?? []
    }

    /// Finishes `download` through the delegate and expects its payload to be
    /// staged and committed.
    func expectCompletionAdmitted(for download: StartedDownload) async throws {
        try finish(download)
        #expect(await waitForTaskState(download.task, timeout: 5.0) { $0.isTerminal })
        #expect(await download.task.state == .completed)
        #expect(try Data(contentsOf: download.task.destinationURL) == body(for: download))
    }

    /// Puts a regular file where the completion staging directory belongs,
    /// so looking there for a completion journal fails.
    func makeCompletionStagingUnreadable() throws {
        let fileManager = FileManager.default
        let stagingURL = harness.completionStager.directoryURL
        if fileManager.fileExists(atPath: stagingURL.path) {
            #expect(try fileManager.contentsOfDirectory(atPath: stagingURL.path).isEmpty)
            try fileManager.removeItem(at: stagingURL)
        }
        try fileManager.createDirectory(
            at: stagingURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("not a directory".utf8).write(to: stagingURL)
        #expect(throws: (any Error).self) {
            try harness.completionStager.hasArtifacts(forTaskID: "inspection-probe")
        }
    }

    /// Undoes ``makeCompletionStagingUnreadable()``; the stager creates the
    /// directory again when it next stages a payload.
    func restoreCompletionStaging() throws {
        try FileManager.default.removeItem(at: harness.completionStager.directoryURL)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: rootURL)
    }
}


actor WatchdogProbe<Value: Sendable> {
    private(set) var value: Value?

    func set(_ newValue: Value) {
        value = newValue
    }

    func append<Element: Sendable>(_ element: Element) where Value == [Element] {
        value = (value ?? []) + [element]
    }
}
