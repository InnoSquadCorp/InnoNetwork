import Foundation
import Testing

@testable import InnoNetwork
@testable import InnoNetworkDownload

/// A task that left the manager for good drops its completion admission, so a
/// long-lived manager does not keep a record of every task it ever ran. These
/// tests cover the ways such a record could come back afterwards.
@Suite("Download admission of tasks that left the manager")
struct DownloadForgottenTaskAdmissionTests {
    private static let cancelled = SendableUnderlyingError(
        domain: NSURLErrorDomain,
        code: URLError.cancelled.rawValue,
        message: "cancelled"
    )

    @Test("Retrying a failed task that a cancellation ended records no admission again")
    func retryOfCancelledFailureLeavesNoAdmission() async throws {
        let harness = try StubDownloadHarness(
            maxRetryCount: 0,
            maxTotalRetries: 0,
            label: "retry-cancelled-failure"
        )
        let task = await harness.startDownload()
        let taskIdentifier = try #require(
            await waitForRuntimeTaskIdentifier(manager: harness.manager, task: task)
        )
        await harness.injectCompletion(
            taskIdentifier: taskIdentifier,
            error: SendableUnderlyingError(
                domain: NSURLErrorDomain,
                code: URLError.networkConnectionLost.rawValue,
                message: "network lost"
            )
        )
        #expect(await waitForTaskState(task) { $0 == .failed })
        await harness.manager.cancel(task)
        #expect(harness.completionAdmissionGate.tracksAdmission(taskID: task.id) == false)

        // The cancellation ended the task's retry, so this call leaves the
        // task as it is. It must not record the task in the gate again.
        await harness.manager.retry(task)

        #expect(await task.state == .failed)
        #expect(harness.stubSession.createdTasks.count == 1)
        #expect(harness.completionAdmissionGate.tracksAdmission(taskID: task.id) == false)
        await harness.manager.shutdown()
    }

    @Test("A pause that outlives the cancellation of its task records no admission again")
    func pauseOutlivingCancellationLeavesNoAdmission() async throws {
        let harness = try StubDownloadHarness(
            maxRetryCount: 0,
            maxTotalRetries: 0,
            label: "pause-outlives-cancel"
        )
        harness.stubTask.suspendCancelByProducingResumeData()
        let task = await harness.startDownload()
        _ = try #require(
            await waitForRuntimeTaskIdentifier(manager: harness.manager, task: task)
        )
        #expect(await waitForTaskState(task) { $0 == .downloading })

        // The pause waits for the attempt's resume data.
        let pause = Task { await harness.manager.pause(task) }
        #expect(await waitForCancelByProducingResumeDataCount(harness.stubTask, atLeast: 1))

        // The cancellation ends the task and forgets its admission meanwhile.
        await harness.manager.cancel(task)
        #expect(await task.state == .cancelled)
        #expect(harness.completionAdmissionGate.tracksAdmission(taskID: task.id) == false)

        // The pause goes on, claims the task it finds cancelled and gives up.
        harness.stubTask.completeCancelByProducingResumeData(with: nil)
        await pause.value

        #expect(await task.state == .cancelled)
        #expect(harness.completionAdmissionGate.tracksAdmission(taskID: task.id) == false)
        await harness.manager.shutdown()
    }

    @Test("An attempt registered after its task was cancelled leaves no admission")
    func attemptRegisteredAfterCancellationLeavesNoAdmission() async throws {
        let harness = try StubDownloadHarness(
            maxRetryCount: 0,
            maxTotalRetries: 0,
            label: "attempt-after-cancel"
        )
        let task = await harness.startDownload()
        _ = try #require(
            await waitForRuntimeTaskIdentifier(manager: harness.manager, task: task)
        )
        await harness.manager.cancel(task)
        #expect(harness.completionAdmissionGate.tracksAdmission(taskID: task.id) == false)

        // A start that checked the task just before the cancellation goes on
        // to register the attempt it created. Registering opens the attempt
        // in the gate, which has forgotten the task by then.
        let lateAttempt = StubDownloadURLTask()
        await harness.manager.transferCoordinator.register(urlTask: lateAttempt, for: task)
        #expect(harness.completionAdmissionGate.tracksAdmission(taskID: task.id) == false)

        // The start then finds the task cancelled and cancels the attempt,
        // and URLSession reports it. Neither records the task again.
        lateAttempt.cancel()
        await harness.manager.runtimeRegistry.removeAttemptRuntime(
            taskIdentifier: lateAttempt.taskIdentifier
        )
        await harness.injectCompletion(
            taskIdentifier: lateAttempt.taskIdentifier,
            taskDescription: task.id,
            error: Self.cancelled
        )

        #expect(harness.completionAdmissionGate.tracksAdmission(taskID: task.id) == false)
        await harness.manager.shutdown()
    }

    @Test("A completion that no task owns takes the record of its open attempt with it")
    func unownedCompletionDropsItsOpenAttempt() async throws {
        let harness = try StubDownloadHarness(
            maxRetryCount: 0,
            maxTotalRetries: 0,
            label: "unowned-open-attempt"
        )
        let task = await harness.startDownload()
        _ = try #require(
            await waitForRuntimeTaskIdentifier(manager: harness.manager, task: task)
        )
        await harness.manager.cancel(task)
        #expect(harness.completionAdmissionGate.tracksAdmission(taskID: task.id) == false)

        // An attempt of the forgotten task that stayed recorded as open: the
        // gate could not forget the task when the attempt was registered,
        // because another completion of the task was being staged.
        let lateAttempt = StubDownloadURLTask()
        harness.completionAdmissionGate.openAttempt(
            taskID: task.id,
            taskIdentifier: lateAttempt.taskIdentifier
        )
        #expect(harness.completionAdmissionGate.tracksAdmission(taskID: task.id))

        // URLSession reports the cancelled attempt. No task owns it, and its
        // one completion is all it will ever deliver.
        await harness.injectCompletion(
            taskIdentifier: lateAttempt.taskIdentifier,
            taskDescription: task.id,
            error: Self.cancelled
        )

        #expect(harness.completionAdmissionGate.tracksAdmission(taskID: task.id) == false)
        await harness.manager.shutdown()
    }
}
