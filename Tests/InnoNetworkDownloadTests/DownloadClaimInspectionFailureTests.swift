import Foundation
import Testing

@testable import InnoNetworkDownload

/// A lifecycle command that cannot tell whether a finished file awaits
/// recovery, because looking for a completion journal fails, must refuse
/// without touching the running attempt: the attempt still finishes, and its
/// file still completes the task.
@Suite("Download Claim Inspection Failure Tests")
struct DownloadClaimInspectionFailureTests {

    @Test("A cancel refused because the journal cannot be inspected leaves the attempt able to complete")
    func refusedCancelKeepsCompletionAdmission() async throws {
        let fixture = try WatchdogCommitFixture(label: "inspection-failure-cancel")
        defer { fixture.cleanup() }
        let started = try await fixture.startDownload(name: "cancel-refused")

        try fixture.makeCompletionStagingUnreadable()
        await fixture.harness.manager.cancel(started.task)

        #expect(await started.task.state == .downloading)
        #expect(started.urlTask.cancelCount == 0)
        try fixture.restoreCompletionStaging()
        try await fixture.expectCompletionAdmitted(for: started)
        await fixture.harness.manager.shutdown()
    }

    @Test("A pause refused because the journal cannot be inspected leaves the attempt running")
    func refusedPauseKeepsAttemptRunning() async throws {
        let fixture = try WatchdogCommitFixture(label: "inspection-failure-pause")
        defer { fixture.cleanup() }
        let started = try await fixture.startDownload(name: "pause-refused")

        try fixture.makeCompletionStagingUnreadable()
        await fixture.harness.manager.pause(started.task)

        #expect(await started.task.state == .downloading)
        // Nothing would resume or finish an attempt the pause cancelled and
        // then abandoned.
        #expect(started.urlTask.cancelByProducingResumeDataCount == 0)
        #expect(started.urlTask.cancelCount == 0)
        try fixture.restoreCompletionStaging()
        try await fixture.expectCompletionAdmitted(for: started)
        await fixture.harness.manager.shutdown()
    }

    @Test("A watchdog cancel refused because the journal cannot be inspected leaves the attempt able to complete")
    func refusedWatchdogCancelKeepsCompletionAdmission() async throws {
        let fixture = try WatchdogCommitFixture(label: "inspection-failure-watchdog")
        defer { fixture.cleanup() }
        let started = try await fixture.startDownload(name: "watchdog-refused")
        await fixture.harness.manager.cancelInactiveDownloads(timeout: fixture.sweepTimeout)
        try await Task.sleep(for: fixture.sweepTimeout * 3)

        try fixture.makeCompletionStagingUnreadable()
        await fixture.harness.manager.cancelInactiveDownloads(timeout: fixture.sweepTimeout)

        #expect(await started.task.state == .downloading)
        #expect(started.urlTask.cancelCount == 0)
        try fixture.restoreCompletionStaging()
        try await fixture.expectCompletionAdmitted(for: started)
        await fixture.harness.manager.shutdown()
    }
}
