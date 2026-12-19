import Foundation
import InnoNetwork
import OSLog
import os

/// Manager for the download lifecycle.
///
/// ## Isolation contract
///
/// `DownloadManager` is a `public actor`. All mutable state lives inside the
/// actor's isolation, plus isolated or lock-backed collaborators:
///
/// 1. **`DownloadRuntimeRegistry`** — actor that owns the live mapping
///    between `DownloadTask`, `URLSessionDownloadTask`, and runtime
///    callbacks.
/// 2. **`DownloadTaskPersistence`** — actor that owns the on-disk task log.
/// 3. **`BackgroundCompletionStore`** — lock-backed storage that synchronously
///    registers the system-supplied background completion handler.
/// 4. **`DownloadCallbackDeliveryQueue`** — actor that preserves per-task app
///    callback order without holding the Foundation delegate FIFO.
///
/// Foundation-driven delegate callbacks (URL session's serial queue) cross
/// into the actor through a single delegate-event stream. The synchronous
/// callbacks only enqueue immutable events, and one consumer task drains them
/// into the actor so progress/completion ordering follows delegate order. App
/// callbacks then move to their per-task delivery lane; the system background
/// completion handler therefore does not wait for arbitrary app code.
///
/// `handleBackgroundSessionCompletion(_:completion:)` is `nonisolated` so
/// `application(_:handleEventsForBackgroundURLSession:completionHandler:)`
/// (a synchronous Foundation entry point) can call it without `await`.
public actor DownloadManager {
    // Internal so the same-module extension files (DownloadManager+DelegateEvents,
    // DownloadManager+InactivityWatchdog, DownloadManager+RestorationDrain) can
    // share the same os.log category. Not part of the public API surface.
    static let logger = Logger(subsystem: "innosquad.network.download", category: "DownloadManager")

    private static let activeSessionIdentifiers = OSAllocatedUnfairLock(initialState: Set<String>())

    // Several stored properties below drop `private` (defaulting to `internal`)
    // so the same-module extension files split out of this actor can read
    // them. The actor's public API surface is unchanged — `internal` keeps
    // them hidden from external modules.
    let configuration: DownloadConfiguration
    let session: any DownloadURLSession
    private let delegate: DownloadSessionDelegate
    let backgroundCompletionStore: BackgroundCompletionStore
    let persistence: DownloadTaskPersistence
    let completionStager: DownloadCompletionStager
    let completionAdmissionGate: DownloadCompletionAdmissionGate

    let runtimeRegistry: DownloadRuntimeRegistry
    let callbackDeliveryQueue: DownloadCallbackDeliveryQueue
    let restoreBarrier: RestoreBarrier
    let invalidationBarrier: InvalidationBarrier
    let shutdownBarrier: InvalidationBarrier
    let transferCoordinator: DownloadTransferCoordinator
    let restoreCoordinator: DownloadRestoreCoordinator
    let failureCoordinator: DownloadFailureCoordinator
    /// Actor-owned manager bookkeeping. Runtime, persistence, event delivery,
    /// and completion staging remain owned by their dedicated collaborators.
    var managerState = DownloadManagerState()
    /// Tracks the one-shot shutdown latch. Kept `nonisolated` (and behind
    /// an `OSAllocatedUnfairLock`) so the `deinit` warning path and the
    /// actor-isolated ``shutdown()`` agree on a single state without
    /// requiring re-entry into the actor — mirrors the pattern in
    /// `InnoNetworkWebSocket.WebSocketManager`.
    nonisolated let lifecycleGate: DownloadLifecycleGate
    let eventHub: TaskEventHub<DownloadEvent>
    let delegateEventChannel: DownloadDelegateEventChannel
    /// Per-attempt URLSession activity stamped at delegate-callback time.
    /// Present only when the inactivity watchdog is configured.
    let transferActivityLedger: DownloadTransferActivityLedger?
    /// Drains delegate events into actor-isolated handlers; finished and
    /// awaited in ``shutdown()`` so buffered completion files are consumed
    /// before teardown returns. Stored behind a nonisolated lock because it
    /// is assigned from the nonisolated init.
    nonisolated let delegateConsumerTaskHandle =
        OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    /// Runs the one-shot persistence restoration; cancelled in ``shutdown()``
    /// to prevent late completions from racing the invalidation barrier.
    nonisolated let restorationTaskHandle =
        OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    /// Creates a download manager bound to `configuration.sessionIdentifier`.
    ///
    /// Each manager owns an actor-isolated runtime registry, append-log
    /// persistence store, event hub, and background `URLSession`. The session
    /// identifier must be unique within the process. This throwing initializer
    /// surfaces duplicate-identifier and persistence setup failures directly.
    ///
    /// - Parameter configuration: Session, retry, event, and persistence
    ///   settings for this download domain.
    /// - Throws: `NetworkError.configuration(reason: .invalidRequest(_:))` if
    ///   the configuration's acceptable status codes are empty or include a
    ///   status outside `200...299`;
    ///   ``DownloadManagerError/duplicateSessionIdentifier(_:)`` if
    ///   another live manager has already claimed the same session identifier,
    ///   or the underlying persistence directory cannot be created, locked,
    ///   or read. Transient access failures preserve existing state so a later
    ///   initialization attempt can restore it.
    public init(configuration: DownloadConfiguration = .safeDefaults()) throws {
        // Reject the configuration before the persistence store is opened.
        try Self.validate(configuration)
        try self.init(
            configuration: configuration,
            persistence: try DownloadTaskPersistence(
                sessionIdentifier: configuration.sessionIdentifier,
                baseDirectoryURL: configuration.persistenceBaseDirectoryURL,
                fsyncPolicy: configuration.persistenceFsyncPolicy,
                compactionPolicy: configuration.persistenceCompactionPolicy
            )
        )
    }

    package init(
        configuration: DownloadConfiguration = .safeDefaults(),
        persistence: DownloadTaskPersistence,
        clock: any InnoNetworkClock = SystemClock()
    ) throws {
        try Self.validate(configuration)
        // Claim the session identifier before constructing the URLSession so a
        // duplicate-identifier failure cannot leak a delegate-attached session
        // (its deinit would otherwise outlive the throwing init).
        try Self.registerSessionIdentifier(configuration.sessionIdentifier)

        let callbacks = DownloadSessionDelegateCallbacks()
        let backgroundCompletionStore = BackgroundCompletionStore()
        let completionStager = DownloadCompletionStager(
            directoryURL: DownloadCompletionStager.directoryURL(for: configuration)
        )
        let completionAdmissionGate = DownloadCompletionAdmissionGate()
        completionStager.removeStaleFiles()
        let delegate = DownloadSessionDelegate(
            callbacks: callbacks,
            backgroundCompletionStore: backgroundCompletionStore,
            completionStager: completionStager,
            completionAdmissionGate: completionAdmissionGate,
            allowsInsecureHTTP: configuration.allowsInsecureHTTP,
            acceptableStatusCodes: configuration.acceptableStatusCodes
        )

        let sessionConfig = configuration.makeURLSessionConfiguration()
        let urlSession = URLSession(
            configuration: sessionConfig,
            delegate: delegate,
            delegateQueue: nil
        )

        try self.init(
            configuration: configuration,
            persistence: persistence,
            urlSession: urlSession,
            delegate: delegate,
            callbacks: callbacks,
            backgroundCompletionStore: backgroundCompletionStore,
            completionStager: completionStager,
            registersSessionIdentifier: false,
            clock: clock
        )
    }

    /// Package-level designated initializer allowing tests to inject a
    /// `DownloadURLSession` stub.
    package init(
        configuration: DownloadConfiguration,
        persistence: DownloadTaskPersistence,
        urlSession: any DownloadURLSession,
        delegate: DownloadSessionDelegate,
        callbacks: DownloadSessionDelegateCallbacks,
        backgroundCompletionStore: BackgroundCompletionStore,
        completionStager: DownloadCompletionStager? = nil,
        registersSessionIdentifier: Bool = true,
        clock: any InnoNetworkClock = SystemClock()
    ) throws {
        try Self.validate(configuration)
        let completionStager =
            completionStager
            ?? DownloadCompletionStager(
                directoryURL: DownloadCompletionStager.directoryURL(for: configuration)
            )
        let completionAdmissionGate = delegate.completionAdmissionGate
        let delegateEventChannel = DownloadDelegateEventChannel()
        let transferActivityLedger =
            configuration.taskInactivityTimeout == nil ? nil : DownloadTransferActivityLedger()
        let invalidationBarrier = InvalidationBarrier()
        let shutdownBarrier = InvalidationBarrier()
        let runtimeRegistry = DownloadRuntimeRegistry(completionAdmissionGate: completionAdmissionGate)
        let callbackDeliveryQueue = DownloadCallbackDeliveryQueue(
            runtimeRegistry: runtimeRegistry
        )
        let restoreBarrier = RestoreBarrier()
        let lifecycleGate = DownloadLifecycleGate()
        let eventHub = TaskEventHub<DownloadEvent>(
            policy: configuration.eventDeliveryPolicy,
            metricsReporter: configuration.eventMetricsReporter,
            hubKind: .downloadTask,
            clock: clock
        )
        let transferCoordinator = DownloadTransferCoordinator(
            session: urlSession,
            runtimeRegistry: runtimeRegistry,
            callbackDeliveryQueue: callbackDeliveryQueue,
            persistence: persistence,
            eventHub: eventHub,
            lifecycleGate: lifecycleGate,
            completionStager: completionStager,
            completionAdmissionGate: completionAdmissionGate,
            allowsInsecureHTTP: configuration.allowsInsecureHTTP
        )
        let restoreCoordinator = DownloadRestoreCoordinator(
            configuration: configuration,
            session: urlSession,
            runtimeRegistry: runtimeRegistry,
            persistence: persistence,
            transferCoordinator: transferCoordinator,
            completionStager: completionStager,
            completionAdmissionGate: completionAdmissionGate
        )
        let failureCoordinator = DownloadFailureCoordinator(
            configuration: configuration,
            runtimeRegistry: runtimeRegistry,
            callbackDeliveryQueue: callbackDeliveryQueue,
            persistence: persistence,
            eventHub: eventHub,
            lifecycleGate: lifecycleGate,
            clock: clock
        )
        if registersSessionIdentifier {
            try Self.registerSessionIdentifier(configuration.sessionIdentifier)
        }
        callbacks.setInvalidationHandler {
            [identifier = configuration.sessionIdentifier, invalidationBarrier, lifecycleGate] _ in
            // Explicit shutdown holds the claim through delegate drain and
            // the authoritative persistence sweep. The deinit fallback has no
            // such worker, so it releases when Foundation invalidates.
            if !lifecycleGate.isShutdown {
                Self.unregisterSessionIdentifier(identifier)
            }
            Task {
                await invalidationBarrier.complete()
            }
        }
        self.configuration = configuration
        self.delegate = delegate
        self.backgroundCompletionStore = backgroundCompletionStore
        self.persistence = persistence
        self.completionStager = completionStager
        self.completionAdmissionGate = completionAdmissionGate
        self.runtimeRegistry = runtimeRegistry
        self.callbackDeliveryQueue = callbackDeliveryQueue
        self.restoreBarrier = restoreBarrier
        self.lifecycleGate = lifecycleGate
        self.invalidationBarrier = invalidationBarrier
        self.shutdownBarrier = shutdownBarrier
        self.transferCoordinator = transferCoordinator
        self.restoreCoordinator = restoreCoordinator
        self.failureCoordinator = failureCoordinator
        self.eventHub = eventHub
        self.session = urlSession
        self.delegateEventChannel = delegateEventChannel
        self.transferActivityLedger = transferActivityLedger

        // Delegate boundary: URL session's serial delegate queue invokes the
        // closures below synchronously. They enqueue value events into one
        // channel. Its single consumer awaits actor-isolated handling in FIFO
        // order; pending progress is coalesced per task while completions stay
        // lossless. The activity ledger is stamped here, at callback time, so
        // the inactivity watchdog never mistakes a busy consumer for a stall.
        callbacks.setHandlers(
            onProgress: {
                [delegateEventChannel, transferActivityLedger]
                taskIdentifier, bytesWritten, totalBytesWritten, totalBytesExpectedToWrite in
                transferActivityLedger?.recordActivity(taskIdentifier: taskIdentifier)
                delegateEventChannel.sendProgress(
                    taskIdentifier: taskIdentifier,
                    bytesWritten: bytesWritten,
                    totalBytesWritten: totalBytesWritten,
                    totalBytesExpectedToWrite: totalBytesExpectedToWrite
                )
            },
            onCompletion: {
                [delegateEventChannel, transferActivityLedger]
                taskIdentifier,
                taskDescription,
                originalRequestURL,
                currentRequestURL,
                payload,
                error,
                resumeData in
                transferActivityLedger?.recordCompletionDelivered(taskIdentifier: taskIdentifier)
                delegateEventChannel.sendCompletion(
                    taskIdentifier: taskIdentifier,
                    taskDescription: taskDescription,
                    originalRequestURL: originalRequestURL,
                    currentRequestURL: currentRequestURL,
                    payload: payload,
                    error: error,
                    resumeData: resumeData
                )
            },
            onBackgroundEventsFinished: { [delegateEventChannel] completion in
                delegateEventChannel.sendBackgroundEventsFinished(completion: completion)
            }
        )
        let consumerTask: Task<Void, Never> = Task { [weak self, delegateEventChannel, restoreBarrier] in
            _ = try? await restoreBarrier.wait()
            while let event = await delegateEventChannel.next() {
                if Task.isCancelled {
                    DownloadManager.removeStagedLocationIfNeeded(from: event)
                    continue
                }
                await DownloadManager.consumeDelegateEvent(event, manager: self)
            }
        }
        delegateConsumerTaskHandle.withLock { $0 = consumerTask }

        // Restoration runs on a detached Task so the actor init returns
        // immediately. waitForRestore() gates every public entry point on the
        // restoreBarrier, so callers that issue downloads before restoration
        // completes block until the barrier opens.
        let restoreTask: Task<Void, Never> = Task { [weak self, restoreBarrier, delegateEventChannel] in
            guard let self else {
                await restoreBarrier.complete()
                return
            }
            let restoreResult = await self.restoreCoordinator.restorePendingDownloads()
            // The regular delegate consumer waits on restoreBarrier. Drain a
            // FIFO snapshot here first so staged completions delivered during
            // session reattachment cannot be discarded before their logical
            // tasks are registered. The boundary separates later live events.
            delegateEventChannel.sendRestorationBoundary()
            while let event = await delegateEventChannel.next() {
                if case .restorationBoundary = event { break }
                if Task.isCancelled {
                    DownloadManager.removeStagedLocationIfNeeded(from: event)
                } else {
                    await self.handleDelegateEvent(event)
                }
            }
            if !Task.isCancelled, !self.isShutdown {
                if self.configuration.sessionMode == .background {
                    await self.prepareBackgroundRestoreBoundary(restoreResult)
                } else {
                    // Foreground URLSession delegate callbacks are in-process;
                    // the FIFO marker is the complete restoration snapshot.
                    for task in await self.runtimeRegistry.allTasks() {
                        await task.endRestoredSuccessAdmission()
                    }
                    let pending = await self.remainingRestoreFailures(
                        from: restoreResult.failedTaskIDs
                    )
                    await self.recordPendingRestoreCompletions(
                        restoreResult.completedTaskIDs
                    )
                    await self.recordPendingRestoreFailures(pending)
                    await self.scheduleRestoredRetries(
                        restoreResult.deferredRetries
                    )
                }
            }
            // Always release callers, including the shutdown path that
            // cancelled restoration while Foundation task enumeration was in
            // flight. `RestoreBarrier.complete()` is idempotent.
            await restoreBarrier.complete()
        }
        restorationTaskHandle.withLock { $0 = restoreTask }

        if let timeout = configuration.taskInactivityTimeout {
            Task { [weak self] in
                await self?.startInactivityWatchdog(timeout: timeout)
            }
        }
    }

    static func consumeDelegateEvent(_ event: DelegateEvent, manager: DownloadManager?) async {
        guard let manager else {
            removeStagedLocationIfNeeded(from: event)
            return
        }
        await manager.handleDelegateEvent(event)
    }

    /// Releases resources carried by a delegate event that cannot be consumed.
    /// Deterministic production journals deliberately remain on disk:
    /// persistence restoration is the only authority allowed to commit or
    /// discard them after shutdown, channel rejection, or manager loss. A
    /// synchronously claimed UIKit completion handler is returned on the main
    /// actor so an invalidated manager cannot strand the system wake-up.
    static func removeStagedLocationIfNeeded(from event: DelegateEvent) {
        switch event {
        case .completion(_, _, _, _, let payload, _, _):
            guard let payload else { return }
            switch payload {
            case .journaled:
                break
            case .legacy(let location):
                DownloadCompletionStager.removeIfPresent(location)
            }
        case .backgroundEventsFinished(let completion):
            guard let completion else { return }
            Task { @MainActor in
                completion()
            }
        case .progress, .restorationBoundary:
            break
        }
    }

    /// Retries a failed download.
    ///
    /// When the transfer itself failed, the retry starts a new transfer of
    /// the task's URL with a fresh retry budget, as a new
    /// ``DownloadTask/generation``.
    ///
    /// When the transfer finished but moving the file to the destination
    /// failed, the task failed with ``DownloadError/fileSystemError(_:)`` and
    /// the downloaded file stays in the manager's completion journal. The
    /// retry then installs that file again without downloading it: the task
    /// becomes a new generation in ``DownloadState/downloading`` and ends
    /// ``DownloadState/completed``, or ``DownloadState/failed`` with the file
    /// kept for another retry when the destination is still unusable. Fix
    /// the cause first, for example by freeing storage. Only when the kept
    /// file can no longer be installed — it is missing or no longer matches
    /// its record — is it discarded and the file downloaded again.
    ///
    /// Tasks that did not fail, and failed tasks that were cancelled, are
    /// left as they are. A retry that meets another retry of the same task
    /// waits until that retry restarts the task or gives up, then retries
    /// only a task that is still failed.
    public func retry(_ task: DownloadTask) async {
        guard beginShutdownTrackedOperation() else { return }
        defer { finishShutdownTrackedOperation() }
        guard await waitForRestore() else { return }
        guard await runtimeRegistry.owns(task) else { return }
        await waitForRestoreFailureDrain(taskID: task.id)
        await task.waitForFailureFinalization()
        // Only a failed task is retried, by one retry at a time. The
        // destructive claim closes completion admission for every attempt of
        // the task, so a claim for a running attempt, or for the attempt a
        // concurrent retry just opened, would refuse its finished file.
        // A retry that meets another waits until the task stops being failed
        // or that retry returns, then judges the task again.
        guard await task.claimManualRetry() else { return }
        await retryClaimedTask(task)
        await task.releaseManualRetry()
    }

    /// The rest of ``retry(_:)`` once the task's retry is claimed.
    private func retryClaimedTask(_ task: DownloadTask) async {
        if !(await claimDestructiveLifecycle(of: task)) {
            // A completion journal owns the task. The journal of a failed
            // commit is installed again; one that can never be installed is
            // discarded so the transfer can run again.
            guard await retryDeferredCommit(task) == .journalDiscarded,
                await task.state == .failed,
                await claimDestructiveLifecycle(of: task)
            else { return }
        }
        await task.endRestoredSuccessAdmission()
        managerState.provisionalBackgroundRestoreFailureIDs.remove(task.id)
        managerState.pendingRestoreFailures.remove(task.id)
        // A rejected task remains public so the caller can inspect its typed
        // failure. Re-check before resetting it: otherwise `retry(_:)` could
        // turn that terminal object into a transport-policy bypass.
        guard admitsDownloadURL(task.url) else { return }
        guard let retryLifecycle = await task.beginManualRetry() else { return }
        await runtimeRegistry.add(task)
        // The failed attempt atomically closes its event partition. Wait for
        // that partition to detach before the same logical task ID publishes
        // a new generation; otherwise a fast retry can send its waiting and
        // downloading events into the still-closed predecessor partition.
        await eventHub.finishAndWaitForClosure(taskID: task.id)
        guard await task.lifecycleSnapshot() == retryLifecycle, !isShutdown else { return }
        await transferCoordinator.startDownload(task, mode: .manualRetry)
    }

    func admitsDownloadURL(_ url: URL) -> Bool {
        do {
            try NetworkURLAdmission.validate(
                url,
                policy: .http(allowsInsecure: configuration.allowsInsecureHTTP)
            )
            return true
        } catch {
            return false
        }
    }

    /// Whether a completion journal, a commit in progress, or a finished
    /// receipt owns `taskID`, so that no lifecycle command may end it.
    ///
    /// A failure to inspect the completion staging area counts as such
    /// evidence: the task's records are kept rather than risk deleting what a
    /// later launch needs to recover a finished file.
    func isCommitRecoveryProtected(taskID: String) async -> Bool {
        if await completionAdmissionGate.hasJournalAfterStaging(taskID: taskID) {
            return true
        }
        if let record = await persistence.record(forID: taskID),
            record.lifecycle == .committing
        {
            completionAdmissionGate.registerJournal(taskID: taskID)
            return true
        }
        if let record = await persistence.record(forID: taskID),
            record.lifecycle == .terminal,
            record.commitOutcome == .finished
        {
            completionAdmissionGate.registerJournal(taskID: taskID)
            return true
        }
        do {
            let hasArtifacts = try completionStager.hasArtifacts(forTaskID: taskID)
            if hasArtifacts {
                completionAdmissionGate.registerJournal(taskID: taskID)
            }
            return hasArtifacts
        } catch {
            Self.logger.fault(
                "Failed to inspect completion journal for task \(taskID, privacy: .private(mask: .hash)): \(String(describing: error), privacy: .private(mask: .hash)). Lifecycle mutation is denied to preserve recovery evidence."
            )
            return true
        }
    }

    /// Claims destructive lifecycle admission for `taskID`, closing the
    /// completion admission of every attempt of the task.
    ///
    /// The recovery evidence is inspected before the claim closes anything,
    /// so a failed inspection refuses the claim and leaves a running attempt
    /// able to deliver its file. Inspecting after the claim would leave that
    /// attempt's completion refused with nothing to cancel it, and the task
    /// `.downloading` for good. Evidence that appears between the two comes
    /// from a completion this process stages, which the gate linearizes with
    /// the claim.
    ///
    /// - Parameter checksRecoveryEvidence: `false` skips the inspection for a
    ///   caller that already made it before it began, as a pause does before
    ///   it cancels the attempt.
    func claimDestructiveLifecycle(
        taskID: String,
        checksRecoveryEvidence: Bool = true
    ) async -> Bool {
        if checksRecoveryEvidence, await isCommitRecoveryProtected(taskID: taskID) {
            return false
        }
        return await completionAdmissionGate.claimDestructiveLifecycle(taskID: taskID)
    }

    /// Claims the destructive lifecycle of `task` for a public command, as
    /// ``claimDestructiveLifecycle(taskID:checksRecoveryEvidence:)`` does.
    ///
    /// The claim records the task in the admission gate, also when it is
    /// refused. A command can reach it after its task left the manager for
    /// good — the task completed, or a cancellation finished, while the
    /// command was suspended — and the gate has forgotten the task by then.
    /// Such a command does nothing more with the task, so the record its
    /// claim made would stay for as long as the manager lives. The registry
    /// forgets a retired task again instead.
    func claimDestructiveLifecycle(
        of task: DownloadTask,
        checksRecoveryEvidence: Bool = true
    ) async -> Bool {
        let claimed = await claimDestructiveLifecycle(
            taskID: task.id,
            checksRecoveryEvidence: checksRecoveryEvidence
        )
        await runtimeRegistry.forgetAdmissionIfRetired(task)
        return claimed
    }

    func commitRecoveryProtectedTaskIDs(
        in records: [DownloadTaskPersistence.Record],
        additionalTaskIDs: Set<String> = []
    ) async -> Set<String> {
        var protected = Set<String>()
        let taskIDs = Set(records.map(\.id)).union(additionalTaskIDs)
        protected.reserveCapacity(taskIDs.count)
        for taskID in taskIDs {
            if !(await claimDestructiveLifecycle(taskID: taskID)) {
                protected.insert(taskID)
            }
        }
        return protected
    }

    func admitsResumedURLTask(
        _ urlTask: any DownloadURLTask,
        expectedURL: URL
    ) -> Bool {
        DownloadAttemptResumeData.admits(
            urlTask,
            expectedURL: expectedURL,
            allowsInsecureHTTP: configuration.allowsInsecureHTTP
        )
    }

    /// Wired into the host app's
    /// `application(_:handleEventsForBackgroundURLSession:completionHandler:)`
    /// entry point. That method is synchronous, so this entry point is
    /// `nonisolated` to avoid forcing callers to await.
    ///
    /// The completion is called on the main thread once the session reports
    /// that it delivered every queued event. ``shutdown()`` calls a
    /// completion that is still waiting, and a completion supplied after
    /// shutdown is called at once, because an invalidated session reports no
    /// more events.
    public nonisolated func handleBackgroundSessionCompletion(
        _ identifier: String, completion: @escaping @Sendable () -> Void
    ) {
        guard configuration.sessionMode == .background,
            identifier == configuration.sessionIdentifier
        else {
            completion()
            return
        }
        guard backgroundCompletionStore.set(completion) else {
            // Shutdown already invalidated the session, which reports no
            // more finished events, and returned the handlers it held.
            completion()
            return
        }
    }

    deinit {
        delegateEventChannel.finish()
        if !isShutdown {
            // Apps that drop the manager without calling `shutdown()` get a
            // visible warning so the leak shows up in os_log instead of as
            // a silent background session lingering past the manager's
            // lifetime. We can't `await shutdown()` from `deinit`, so the
            // best we can do is finish the session and rely on Foundation
            // to drain in-flight transfers in the background.
            Self.logger.warning(
                "DownloadManager deinit reached without shutdown() — call shutdown() explicitly for bounded teardown of session '\(self.configuration.sessionIdentifier, privacy: .public)'"
            )
        }
        // URLSession retains its delegate until explicitly invalidated; without
        // this call the underlying session and its DownloadSessionDelegate (and
        // every callback closure they retain) outlive the manager. Background
        // sessions also stay registered with the OS. `finishTasksAndInvalidate`
        // lets in-flight transfers complete before tearing down, and is
        // idempotent against any earlier ``shutdown()`` call. Apps that need
        // bounded teardown latency should call `shutdown()` explicitly so the
        // session identifier is released before this fallback runs.
        session.finishTasksAndInvalidate()
    }

    /// Rejects a configuration the manager cannot honour, before anything
    /// is claimed or opened.
    static func validate(_ configuration: DownloadConfiguration) throws {
        let statusCodes = configuration.acceptableStatusCodes
        guard !statusCodes.isEmpty, statusCodes.allSatisfy({ (200...299).contains($0) }) else {
            let listed = statusCodes.sorted().map(String.init).joined(separator: ", ")
            throw NetworkError.configuration(
                reason: .invalidRequest(
                    "DownloadTransferPack acceptableStatusCodes must be a non-empty subset of 200...299; got [\(listed)]."
                )
            )
        }
    }

    private static func registerSessionIdentifier(_ identifier: String) throws {
        let inserted = activeSessionIdentifiers.withLock { identifiers in
            identifiers.insert(identifier).inserted
        }
        guard inserted else {
            throw DownloadManagerError.duplicateSessionIdentifier(identifier)
        }
    }

    static func unregisterSessionIdentifier(_ identifier: String) {
        _ = activeSessionIdentifiers.withLock { identifiers in
            identifiers.remove(identifier)
        }
    }

}
