import Foundation
import os

/// Marks execution inside a public download callback.
///
/// A callback may legitimately call `DownloadManager.shutdown()`. The active
/// token lets shutdown hand teardown to its dedicated worker and return from
/// the reentrant call instead of awaiting the callback that invoked it.
enum DownloadUserCallbackContext {
    @TaskLocal static var token: DownloadUserCallbackToken?
}


/// A TaskLocal token is inherited by unstructured child tasks. Active state is
/// kept in lock-backed storage so children that outlive a handler stop being
/// classified as reentrant as soon as that handler returns.
final class DownloadUserCallbackToken: Sendable {
    let managerID: UUID
    let taskID: String
    let parent: DownloadUserCallbackToken?
    private let active = OSAllocatedUnfairLock<Bool>(initialState: true)

    init(managerID: UUID, taskID: String, parent: DownloadUserCallbackToken?) {
        self.managerID = managerID
        self.taskID = taskID
        self.parent = parent
    }

    private var isActive: Bool {
        active.withLock { $0 }
    }

    func deactivate() {
        active.withLock { $0 = false }
    }

    /// Returns the innermost active callback task for this manager.
    ///
    /// Inline admission callbacks install another token above their caller, so
    /// walking from `self` toward `parent` identifies the callback that is
    /// currently making a synchronous lifecycle request. Inactive inherited
    /// tokens are skipped so child tasks that outlive a callback do not create
    /// false delivery dependencies.
    func activeTaskID(for managerID: UUID) -> String? {
        var candidate: DownloadUserCallbackToken? = self
        while let token = candidate {
            if token.managerID == managerID, token.isActive {
                return token.taskID
            }
            candidate = token.parent
        }
        return nil
    }

    func containsActiveCallback(for managerID: UUID) -> Bool {
        activeTaskID(for: managerID) != nil
    }
}

package actor DownloadRuntimeRegistry {
    /// Distinguishes callback reentrancy for this manager from callbacks that
    /// happen to be running for another manager on the same task.
    package nonisolated let callbackContextID = UUID()
    /// Stable ownership token for every logical handle admitted to this
    /// registry. It is intentionally distinct from callbackContextID so the
    /// two contracts cannot be coupled accidentally.
    package nonisolated let ownershipID = UUID()

    private var tasks: [String: DownloadTask] = [:]
    private var identifierToTask: [Int: DownloadTask] = [:]
    private var taskIdToIdentifier: [String: Int] = [:]
    private var taskIdToURLTask: [String: any DownloadURLTask] = [:]
    private var taskIdToTag: [String: CancellationTag] = [:]

    private var _onProgress: (@Sendable (DownloadTask, DownloadProgress) async -> Void)?
    private var _onStateChanged: (@Sendable (DownloadTask, DownloadState) async -> Void)?
    private var _onCompleted: (@Sendable (DownloadTask, URL) async -> Void)?
    private var _onFailed: (@Sendable (DownloadTask, DownloadError) async -> Void)?

    /// The manager's completion admission, told about tasks that leave for
    /// good. `nil` for a registry used without one.
    private let completionAdmissionGate: DownloadCompletionAdmissionGate?

    package init(completionAdmissionGate: DownloadCompletionAdmissionGate? = nil) {
        self.completionAdmissionGate = completionAdmissionGate
    }

    package func setOnProgress(_ callback: (@Sendable (DownloadTask, DownloadProgress) async -> Void)?) {
        _onProgress = callback
    }

    package func setOnStateChanged(_ callback: (@Sendable (DownloadTask, DownloadState) async -> Void)?) {
        _onStateChanged = callback
    }

    package func setOnCompleted(_ callback: (@Sendable (DownloadTask, URL) async -> Void)?) {
        _onCompleted = callback
    }

    package func setOnFailed(_ callback: (@Sendable (DownloadTask, DownloadError) async -> Void)?) {
        _onFailed = callback
    }

    package var hasRestoreFailureHandler: Bool {
        _onStateChanged != nil || _onFailed != nil
    }

    package var hasRestoreCompletionHandler: Bool {
        _onStateChanged != nil || _onCompleted != nil
    }

    package func prepareProgressCallback(
        _ task: DownloadTask,
        _ progress: DownloadProgress
    ) -> (@Sendable () async -> Void)? {
        guard let callback = _onProgress else { return nil }
        return { [self] in
            await invokeUserCallback(taskID: task.id) {
                await callback(task, progress)
            }
        }
    }

    package func prepareStateChangedCallback(
        _ task: DownloadTask,
        _ state: DownloadState
    ) -> (@Sendable () async -> Void)? {
        guard let callback = _onStateChanged else { return nil }
        return { [self] in
            await invokeUserCallback(taskID: task.id) {
                await callback(task, state)
            }
        }
    }

    package func prepareCompletedCallback(
        _ task: DownloadTask,
        _ location: URL
    ) -> (@Sendable () async -> Void)? {
        guard let callback = _onCompleted else { return nil }
        return { [self] in
            await invokeUserCallback(taskID: task.id) {
                await callback(task, location)
            }
        }
    }

    package func prepareFailedCallback(
        _ task: DownloadTask,
        _ error: DownloadError
    ) -> (@Sendable () async -> Void)? {
        guard let callback = _onFailed else { return nil }
        return { [self] in
            await invokeUserCallback(taskID: task.id) {
                await callback(task, error)
            }
        }
    }

    private func invokeUserCallback(
        taskID: String,
        _ operation: @Sendable () async -> Void
    ) async {
        let token = DownloadUserCallbackToken(
            managerID: callbackContextID,
            taskID: taskID,
            parent: DownloadUserCallbackContext.token
        )
        await DownloadUserCallbackContext.$token.withValue(token) {
            await operation()
        }
        token.deactivate()
    }

    @discardableResult
    package func add(_ task: DownloadTask, tag: CancellationTag? = nil) async -> Bool {
        guard await task.claimOwnership(ownershipID) else { return false }
        tasks[task.id] = task
        // Tags group live tasks for per-feature teardown. They are
        // runtime-scoped on purpose: restored tasks re-enter through the
        // restore coordinators without a tag, so persisted state stays free
        // of caller grouping concerns.
        if let tag {
            taskIdToTag[task.id] = tag
        }
        return true
    }

    package func remove(_ task: DownloadTask) async {
        if let registered = tasks[task.id] {
            guard registered === task else { return }
            tasks.removeValue(forKey: task.id)
            taskIdToTag.removeValue(forKey: task.id)
        }
        // A failure unregisters its task, so the cancellation that later
        // ends its retry finds it unregistered.
        await forgetAdmissionIfRetired(task)
    }

    /// Drops the completion admission of a task that left this manager for
    /// good: it is no longer registered and never runs again — completed,
    /// cancelled, or failed with its retry ended by a cancellation. A
    /// long-lived manager would otherwise keep the admission of every task
    /// it ran. A failed task that `retry(_:)` may restart keeps it.
    ///
    /// ``remove(_:)`` does this when the task leaves. Whatever records the
    /// task in the gate afterwards does it again: a lifecycle command after
    /// it claimed the task, and a start after it opened an attempt. For a
    /// task that left while that command or start was suspended, nothing
    /// else would drop the record.
    package func forgetAdmissionIfRetired(_ task: DownloadTask) async {
        guard let completionAdmissionGate, tasks[task.id] == nil, await owns(task) else { return }
        guard await task.isRetired, tasks[task.id] == nil else { return }
        completionAdmissionGate.forget(taskID: task.id)
    }

    package func tasks(matching tag: CancellationTag) -> [DownloadTask] {
        tasks.values.filter { taskIdToTag[$0.id] == tag }
    }

    package func owns(_ task: DownloadTask) async -> Bool {
        await task.isOwned(by: ownershipID)
    }

    package func task(withId id: String) -> DownloadTask? {
        tasks[id]
    }

    package func allTasks() -> [DownloadTask] {
        Array(tasks.values)
    }

    package func setMapping(downloadTask: DownloadTask, for identifier: Int) {
        if let previousIdentifier = taskIdToIdentifier[downloadTask.id],
            previousIdentifier != identifier
        {
            identifierToTask.removeValue(forKey: previousIdentifier)
        }
        if let displacedTask = identifierToTask[identifier], displacedTask !== downloadTask {
            if taskIdToIdentifier[displacedTask.id] == identifier {
                taskIdToIdentifier.removeValue(forKey: displacedTask.id)
            }
            if taskIdToURLTask[displacedTask.id]?.taskIdentifier == identifier {
                taskIdToURLTask.removeValue(forKey: displacedTask.id)
            }
        }
        identifierToTask[identifier] = downloadTask
        taskIdToIdentifier[downloadTask.id] = identifier
    }

    /// Installs the complete logical-task ↔ concrete-attempt relationship in
    /// one actor-isolated operation. Returning the displaced attempt lets the
    /// caller retire its physical URLSession task after the registry has
    /// already made the new attempt authoritative.
    package func register(
        urlTask: any DownloadURLTask,
        for downloadTask: DownloadTask
    ) -> (any DownloadURLTask)? {
        let identifier = urlTask.taskIdentifier
        let displacedURLTask = taskIdToURLTask[downloadTask.id]

        if let previousIdentifier = taskIdToIdentifier[downloadTask.id],
            previousIdentifier != identifier
        {
            identifierToTask.removeValue(forKey: previousIdentifier)
        }
        if let displacedTask = identifierToTask[identifier], displacedTask !== downloadTask {
            if taskIdToIdentifier[displacedTask.id] == identifier {
                taskIdToIdentifier.removeValue(forKey: displacedTask.id)
            }
            if taskIdToURLTask[displacedTask.id]?.taskIdentifier == identifier {
                taskIdToURLTask.removeValue(forKey: displacedTask.id)
            }
        }

        identifierToTask[identifier] = downloadTask
        taskIdToIdentifier[downloadTask.id] = identifier
        taskIdToURLTask[downloadTask.id] = urlTask

        guard displacedURLTask?.taskIdentifier != identifier else { return nil }
        return displacedURLTask
    }

    package func downloadTask(for identifier: Int) -> DownloadTask? {
        identifierToTask[identifier]
    }

    package func urlTask(for taskId: String) -> (any DownloadURLTask)? {
        taskIdToURLTask[taskId]
    }

    package func taskIdentifier(for taskId: String) -> Int? {
        taskIdToIdentifier[taskId]
    }

    /// Removes one concrete URLSession attempt without touching a newer
    /// attempt registered for the same logical download task.
    package func removeAttemptRuntime(taskIdentifier: Int) {
        let mappedTask = identifierToTask.removeValue(forKey: taskIdentifier)
        let taskIDsWithURLTask = taskIdToURLTask.compactMap { taskID, urlTask in
            urlTask.taskIdentifier == taskIdentifier ? taskID : nil
        }
        let affectedTaskIDs = Set(taskIDsWithURLTask + [mappedTask?.id].compactMap { $0 })

        for taskID in affectedTaskIDs {
            if taskIdToIdentifier[taskID] == taskIdentifier {
                taskIdToIdentifier.removeValue(forKey: taskID)
            }
            if taskIdToURLTask[taskID]?.taskIdentifier == taskIdentifier {
                taskIdToURLTask.removeValue(forKey: taskID)
            }
        }
    }

    package func removeTaskRuntime(taskId: String) {
        taskIdToURLTask.removeValue(forKey: taskId)
        if let identifier = taskIdToIdentifier.removeValue(forKey: taskId) {
            identifierToTask.removeValue(forKey: identifier)
        } else {
            identifierToTask = identifierToTask.filter { entry in
                let isTarget = entry.value.id == taskId
                if isTarget {
                    taskIdToIdentifier.removeValue(forKey: taskId)
                }
                return !isTarget
            }
        }
    }
}
