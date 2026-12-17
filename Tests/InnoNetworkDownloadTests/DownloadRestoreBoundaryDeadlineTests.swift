import Foundation
import InnoNetworkTestSupport
import Testing

@testable import InnoNetwork
@testable import InnoNetworkDownload

/// Background-mode restoration holds a missing-system failure provisionally
/// until `urlSessionDidFinishEvents`. Foundation sends that report only when
/// it relaunched the app for session events, so a deadline must publish the
/// failure when the report never comes.
@Suite("Background restore failures without urlSessionDidFinishEvents")
struct DownloadRestoreBoundaryDeadlineTests {

    @Test("A provisional failure is published when no finished-events report arrives in the grace period")
    func provisionalFailureIsPublishedAtDeadline() async throws {
        let clock = TestClock()
        let (harness, restored) = try await makeRestoredOrphan(clock: clock, label: "deadline-publishes")
        let events = DeadlineEventRecorder()
        await harness.manager.addEventListener(for: restored) { event in
            await events.record(event)
        }
        #expect(await events.failureCount == 0)

        try #require(await clock.waitForWaiters(count: 1))
        clock.advance(by: DownloadManager.backgroundRestoreBoundaryGracePeriod - .seconds(1))
        #expect(await events.failureCount == 0)

        clock.advance(by: .seconds(1))
        #expect(await waitUntil { await events.failureCount == 1 })
        #expect(await waitUntil { await harness.persistence.record(forID: restored.id) == nil })
        #expect(await events.failureCount == 1)

        await harness.manager.shutdown()
    }

    @Test("A finished-events report before the deadline publishes the failure once")
    func officialBoundaryCancelsDeadline() async throws {
        let clock = TestClock()
        let (harness, restored) = try await makeRestoredOrphan(clock: clock, label: "deadline-cancelled")
        let events = DeadlineEventRecorder()
        await harness.manager.addEventListener(for: restored) { event in
            await events.record(event)
        }
        try #require(await clock.waitForWaiters(count: 1))

        harness.injectBackgroundEventsFinished()
        #expect(await waitUntil { await events.failureCount == 1 })
        #expect(await waitUntil { clock.waiterCount == 0 })

        clock.advance(by: DownloadManager.backgroundRestoreBoundaryGracePeriod)
        await harness.manager.shutdown()
        #expect(await events.failureCount == 1)
    }

    @Test("Shutdown before the deadline cancels it")
    func shutdownCancelsDeadline() async throws {
        let clock = TestClock()
        let (harness, _) = try await makeRestoredOrphan(clock: clock, label: "deadline-shutdown")
        try #require(await clock.waitForWaiters(count: 1))

        await harness.manager.shutdown()

        #expect(clock.waiterCount == 0)
    }
}

private func makeRestoredOrphan(
    clock: TestClock,
    label: String
) async throws -> (StubDownloadHarness, DownloadTask) {
    let id = "\(label)-\(UUID().uuidString)"
    let record = DownloadTaskPersistence.Record(
        id: id,
        url: URL(string: "https://example.invalid/\(label).zip")!,
        destinationURL: FileManager.default.temporaryDirectory.appendingPathComponent("\(id).zip"),
        lifecycle: .active
    )
    let harness = try StubDownloadHarness(
        maxRetryCount: 0,
        clock: clock,
        backgroundTransfers: true,
        label: label,
        prepopulatedRecords: [record]
    )
    #expect(await harness.manager.waitForRestoration())
    let restored = try #require(await harness.manager.task(withId: id))
    #expect(await restored.state == .failed)
    return (harness, restored)
}

private actor DeadlineEventRecorder {
    private var failures = 0

    func record(_ event: DownloadEvent) {
        if case .failed(.restorationMissingSystemTask) = event {
            failures += 1
        }
    }

    var failureCount: Int { failures }
}

private func waitUntil(_ condition: @Sendable () async -> Bool) async -> Bool {
    let deadline = ContinuousClock().now.advanced(by: TestWaitBudget.upperBound(.seconds(2)))
    while ContinuousClock().now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}
