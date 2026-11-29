import Foundation

// Split out of `DownloadManager.swift` so the watchdog poll loop and its
// stall-detection heuristics live next to each other rather than being
// interleaved with unrelated lifecycle / event-handling code. All methods
// stay actor-isolated. Inactivity is read from `DownloadTransferActivityLedger`,
// which the delegate callbacks stamp, never from the serial event consumer.
extension DownloadManager {

    func startInactivityWatchdog(timeout: Duration) {
        guard !isShutdown, managerState.inactivityWatchdogTask == nil else { return }
        managerState.inactivityWatchdogTask = Task { [weak self] in
            await self?.runInactivityWatchdog(timeout: timeout)
        }
    }

    func runInactivityWatchdog(timeout: Duration) async {
        // Poll at half the timeout so worst-case detection latency is
        // bounded by `timeout * 1.5` for any stall.
        let cadence = max(Duration.milliseconds(50), timeout / 2)
        while !Task.isCancelled, !isShutdown {
            do {
                try await Task.sleep(for: cadence)
            } catch {
                return
            }
            if Task.isCancelled || isShutdown { return }
            await cancelInactiveDownloads(timeout: timeout)
        }
    }

    func cancelInactiveDownloads(timeout: Duration) async {
        guard let activityLedger = transferActivityLedger else { return }
        let now = ContinuousClock().now
        let tasks = await runtimeRegistry.allTasks()
        var liveTaskIdentifiers = Set<Int>()
        for task in tasks {
            if let urlTask = await runtimeRegistry.urlTask(for: task.id) {
                liveTaskIdentifiers.insert(urlTask.taskIdentifier)
            }
        }
        // Instants of attempts that ended, were paused, or were replaced by a
        // retry have no runtime mapping any more. A newer attempt always has a
        // new identifier, so it never inherits a stale instant.
        activityLedger.retainEntries(for: liveTaskIdentifiers)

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
                expectedLifecycle: expectedLifecycle,
                expectedTaskIdentifier: expectedTaskIdentifier,
                expectedURLTask: expectedURLTask
            )
        }
    }

    private func cancelInactiveDownload(
        _ task: DownloadTask,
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
        guard
            await claimDestructiveLifecycle(
                taskID: task.id,
                attemptIdentifier: expectedTaskIdentifier
            )
        else {
            return
        }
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
