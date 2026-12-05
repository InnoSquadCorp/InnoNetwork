import Foundation

// Split out of `DownloadManager.swift` so the watchdog poll loop and its
// stall-detection heuristics live next to each other rather than being
// interleaved with unrelated lifecycle / event-handling code. All methods
// stay actor-isolated. Inactivity is read from `DownloadTransferActivityLedger`,
// which the delegate callbacks stamp, never from the serial event consumer.
/// Fixed points of an inactivity sweep that package tests can observe to
/// place delegate activity deterministically.
enum DownloadInactivitySweepPoint: Sendable, Equatable {
    /// The sweep collected the attempts that currently have a runtime mapping.
    case liveAttemptsCollected
    /// The sweep judged `taskIdentifier` stalled and is about to claim it.
    case willClaimCancellation(taskIdentifier: Int)
    /// The destructive-lifecycle claim for `taskIdentifier` was admitted.
    case didClaimCancellation(taskIdentifier: Int)
}

extension DownloadManager {

    /// Installs or clears the sweep observer used by package tests.
    func setInactivitySweepObserver(
        _ observer: (@Sendable (DownloadInactivitySweepPoint) async -> Void)?
    ) {
        managerState.inactivitySweepObserver = observer
    }

    private func notifyInactivitySweep(_ point: DownloadInactivitySweepPoint) async {
        guard let observer = managerState.inactivitySweepObserver else { return }
        await observer(point)
    }

    func startInactivityWatchdog(timeout: Duration) {
        guard !isShutdown, managerState.inactivityWatchdogTask == nil else { return }
        managerState.inactivityWatchdogTask = Task { [weak self] in
            await self?.runInactivityWatchdog(timeout: timeout)
        }
    }

    func runInactivityWatchdog(timeout: Duration) async {
        // Poll at half the timeout so worst-case detection latency is
        // bounded by `timeout * 1.5` of running time for any stall.
        let cadence = max(Duration.milliseconds(50), timeout / 2)
        // The gap is measured from the start of one tick to the start of
        // the next, not as the lateness of the sleep alone, so a suspension
        // during a sweep shows in it just like one during the sleep. The
        // continuous clock keeps running while the process is suspended: a
        // pending sleep ends as soon as the process runs again, and the gap
        // holds the whole suspension.
        let clock = ContinuousClock()
        var previousTick = clock.now
        while !Task.isCancelled, !isShutdown {
            do {
                try await Task.sleep(for: cadence)
            } catch {
                return
            }
            if Task.isCancelled || isShutdown { return }
            let tick = clock.now
            await runInactivityWatchdogTick(
                timeout: timeout,
                cadence: cadence,
                sinceLastTick: tick - previousTick
            )
            previousTick = tick
        }
    }

    /// One watchdog tick. `sinceLastTick` is how long ago the previous tick
    /// started.
    ///
    /// Ticks start a cadence apart, so the part of the gap beyond one cadence
    /// is time the process was suspended, or that the previous sweep or the
    /// sleep overran. A background session keeps transferring while the app
    /// is suspended, but it reports no bytes to a process that is not
    /// running, so measuring across a suspension would cancel healthy
    /// downloads. Every tick therefore forgives each attempt that part of the
    /// gap before it judges inactivity, however short the suspension.
    ///
    /// A suspension that ends before the tick is due delays nothing and
    /// leaves no trace: no clock stops while a process is suspended on an
    /// awake device, so the watchdog cannot tell it from running time, and up
    /// to one cadence of it still counts. Waking more often would narrow that
    /// window at the cost of the wake-ups.
    ///
    /// A tick that follows a suspension long enough to cross
    /// ``inactivityTickFollowsSuspension(sinceLastTick:cadence:)`` also
    /// cancels nothing, so the session has time to report what it
    /// transferred meanwhile; a transfer that stays silent is cancelled by a
    /// later tick.
    ///
    /// Only the excess is forgiven, not the whole quiet time. A sweep that
    /// takes longer than a cadence widens the next gap, and restarting every
    /// measurement there could erase a real stall on every other tick
    /// forever; forgiving the excess still lets each tick add a cadence.
    func runInactivityWatchdogTick(
        timeout: Duration,
        cadence: Duration,
        sinceLastTick: Duration
    ) async {
        guard let activityLedger = transferActivityLedger else { return }
        activityLedger.discountInactivity(by: sinceLastTick - cadence, upTo: ContinuousClock.now)
        guard !Self.inactivityTickFollowsSuspension(sinceLastTick: sinceLastTick, cadence: cadence) else {
            Self.logger.notice(
                "Inactivity watchdog resumed \(String(describing: sinceLastTick), privacy: .public) after its previous tick; forgiving the time the process was not running instead of cancelling"
            )
            return
        }
        await cancelInactiveDownloads(timeout: timeout)
    }

    /// Whether a tick that starts `sinceLastTick` after the previous one
    /// follows a suspension long enough that the tick cancels nothing.
    ///
    /// Ticks are `cadence` apart, half the inactivity timeout. A tick that
    /// starts more than two cadences — a whole timeout — after the previous
    /// one means the process stood still for at least a cadence: it was
    /// suspended, or the device slept. A sweep longer than a cadence crosses
    /// this bound too; the tick then only delays a cancellation by one
    /// cadence.
    static func inactivityTickFollowsSuspension(
        sinceLastTick: Duration,
        cadence: Duration
    ) -> Bool {
        sinceLastTick > cadence * 2
    }

    func cancelInactiveDownloads(timeout: Duration) async {
        guard let activityLedger = transferActivityLedger else { return }
        let now = ContinuousClock().now
        // Taken before the live set is collected across the awaits below: an
        // attempt that registers and reports in the meantime is missing from
        // that set, and its entry (possibly a delivered-completion flag) must
        // survive this sweep's prune.
        let pruneMark = activityLedger.pruneMark()
        let tasks = await runtimeRegistry.allTasks()
        var liveTaskIdentifiers = Set<Int>()
        for task in tasks {
            if let urlTask = await runtimeRegistry.urlTask(for: task.id) {
                liveTaskIdentifiers.insert(urlTask.taskIdentifier)
            }
        }
        await notifyInactivitySweep(.liveAttemptsCollected)
        // Instants of attempts that ended, were paused, or were replaced by a
        // retry have no runtime mapping any more. A newer attempt always has a
        // new identifier, so it never inherits a stale instant.
        activityLedger.retainEntries(for: liveTaskIdentifiers, writtenAfter: pruneMark)

        for task in tasks {
            let expectedLifecycle = await task.lifecycleSnapshot()
            guard expectedLifecycle.state == .downloading else { continue }
            // Retry backoff and attempt replacement intentionally leave the
            // logical task in `.downloading` while no URLSession task is
            // active. Such a task cannot be stalled on the wire and must not
            // be cancelled by the inactivity watchdog.
            guard let expectedURLTask = await runtimeRegistry.urlTask(for: task.id) else { continue }
            let expectedTaskIdentifier = expectedURLTask.taskIdentifier
            // Inactivity is measured from what URLSession reported, stamped by
            // the delegate at callback time. The serial delegate consumer can
            // be busy committing another task's payload for seconds; progress
            // it has not applied yet still counts as activity.
            switch activityLedger.observe(taskIdentifier: expectedTaskIdentifier, now: now) {
            case .completionDelivered:
                // URLSession already handed over this attempt's outcome. Its
                // completion is queued or being consumed; it is not stalled.
                continue
            case .firstObserved:
                // Nothing reported yet: measure from the first observation,
                // which covers "server accepted the connection but never
                // sends bytes", the most common real-world stall.
                if await task.lastProgressAt == nil {
                    await task.setLastProgressAt(now)
                }
                continue
            case .lastActivity(let lastActivity):
                guard now - lastActivity > timeout else { continue }
            }
            // Re-check state right before cancel: the task may have raced to
            // `.paused` / `.completed` / `.failed` across the awaits above.
            guard await task.lifecycleSnapshot() == expectedLifecycle,
                let currentURLTask = await runtimeRegistry.urlTask(for: task.id),
                currentURLTask.taskIdentifier == expectedTaskIdentifier
            else { continue }
            Self.logger.notice(
                "Cancelling stalled download \(task.id, privacy: .private(mask: .hash)) — no progress for \(String(describing: timeout), privacy: .public)"
            )
            await cancelInactiveDownload(
                task,
                timeout: timeout,
                expectedLifecycle: expectedLifecycle,
                expectedTaskIdentifier: expectedTaskIdentifier,
                expectedURLTask: expectedURLTask
            )
        }
    }

    /// Whether URLSession reported activity for `taskIdentifier` within
    /// `timeout`. An attempt with no recorded activity is not active.
    private func hasRecentActivity(taskIdentifier: Int, timeout: Duration) -> Bool {
        guard let lastActivity = transferActivityLedger?.lastActivity(taskIdentifier: taskIdentifier) else {
            return false
        }
        return ContinuousClock().now - lastActivity <= timeout
    }

    private func cancelInactiveDownload(
        _ task: DownloadTask,
        timeout: Duration,
        expectedLifecycle: DownloadTaskLifecycleSnapshot,
        expectedTaskIdentifier: Int,
        expectedURLTask: any DownloadURLTask
    ) async {
        guard beginShutdownTrackedOperation() else { return }
        defer { finishShutdownTrackedOperation() }
        guard await waitForRestore() else { return }
        guard await runtimeRegistry.owns(task) else { return }
        // Same admission as `cancel(_:)`: the delegate may already have
        // journaled this attempt's finished payload while its completion event
        // waits behind the consumer. Completion wins then; cancelling would
        // make the queued completion discard a finished download. Only the
        // stalled attempt is closed, so a newer attempt keeps its admission.
        await notifyInactivitySweep(.willClaimCancellation(taskIdentifier: expectedTaskIdentifier))
        // URLSession may have reported bytes since the sweep read the ledger
        // (`waitForRestore()` and the ownership check await). Checking before
        // the claim keeps the usual revival from closing completion admission.
        guard !hasRecentActivity(taskIdentifier: expectedTaskIdentifier, timeout: timeout) else {
            return
        }
        guard
            await claimDestructiveLifecycle(
                taskID: task.id,
                attemptIdentifier: expectedTaskIdentifier
            )
        else {
            return
        }
        await notifyInactivitySweep(.didClaimCancellation(taskIdentifier: expectedTaskIdentifier))
        // The claim can wait for a delegate stage to finish. Re-validate that
        // the same attempt is still the live one and has no delivered outcome.
        guard
            transferActivityLedger?.hasDeliveredCompletion(
                taskIdentifier: expectedTaskIdentifier
            ) != true,
            await task.lifecycleSnapshot() == expectedLifecycle,
            let currentURLTask = await runtimeRegistry.urlTask(for: task.id),
            currentURLTask.taskIdentifier == expectedTaskIdentifier
        else {
            return
        }
        // Deliberately no activity check here. The claim has already closed
        // this attempt's completion admission, so a success callback arriving
        // from now on is refused and Foundation discards its file without any
        // completion event. Backing out (even with a reopen) could then leave
        // the task `.downloading` on a URLSession task that already finished.
        // Like `cancel(_:)`, the watchdog carries the cancel through once it
        // holds the claim; the aborts above only fire when the attempt is over
        // or another command owns the task.
        guard
            await task.requestCancellationClaimingPersistenceCleanup(
                ifMatching: expectedLifecycle
            ) == .transitioned
        else {
            return
        }

        managerState.pendingRestoreFailures.remove(task.id)
        await task.waitForStartPersistenceClaimRelease()
        do {
            try await persistence.markTerminal(task: task)
        } catch {
            Self.logger.fault(
                "Failed to persist inactivity-cancellation tombstone for task \(task.id, privacy: .private(mask: .hash)): \(String(describing: error), privacy: .private(mask: .hash))"
            )
        }
        await eventHub.publishTerminalAndFinish(
            .stateChanged(.cancelled),
            for: task.id
        )
        expectedURLTask.cancel()
        await runtimeRegistry.removeAttemptRuntime(taskIdentifier: expectedTaskIdentifier)

        do {
            try await persistence.remove(id: task.id)
        } catch {
            Self.logger.fault(
                "Failed to remove inactivity-cancelled task \(task.id, privacy: .private(mask: .hash)) from persistence: \(String(describing: error), privacy: .private(mask: .hash))"
            )
            await callbackDeliveryQueue.enqueueStateChanged(task, .cancelled)
            await task.releaseTerminalPersistenceCleanupClaim()
            return
        }
        await runtimeRegistry.remove(task)
        await callbackDeliveryQueue.enqueueStateChanged(task, .cancelled)
        await task.releaseTerminalPersistenceCleanupClaim()
    }
}
