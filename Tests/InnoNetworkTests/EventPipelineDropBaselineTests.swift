import Foundation
import InnoNetworkTestSupport
import Testing

@testable import InnoNetwork

/// Partitions report cumulative drop counts. The aggregate snapshot prunes
/// partitions that stayed quiet for its 60-second activity window, and that
/// pruning must not make a partition's earlier drops count again when it
/// reports next.
@Suite("Event pipeline drop counts across quiet periods")
struct EventPipelineDropBaselineTests {

    @Test("A partition quiet for longer than the activity window does not count its earlier drops again")
    func quietPartitionDropsAreNotCountedTwice() async throws {
        let clock = TestClock()
        let recorder = EventHubMetricRecorder()
        let proxy = EventPipelineMetricsReporterProxy(
            hubKind: .genericTask,
            reporter: recorder,
            snapshotInterval: .seconds(30),
            clock: clock
        )
        defer { proxy.cancelImmediately() }

        proxy.report(partitionState(droppedEventCount: 5, queueDepth: 0))
        #expect(await waitUntil { partitionStateCount(recorder) == 1 })

        // Snapshots at 30, 60 and 90 seconds; the third one prunes the
        // partition, last reported at 0 seconds.
        for snapshotCount in 1...3 {
            try await advanceToNextSnapshot(clock: clock, recorder: recorder, expectedCount: snapshotCount)
        }
        let beforeReport = try #require(aggregateSnapshots(recorder).last)
        #expect(beforeReport.totalDroppedEventCount == 5)
        #expect(beforeReport.activePartitionCount == 0)

        // The same partition reports again without new drops.
        proxy.report(partitionState(droppedEventCount: 5, queueDepth: 1))
        #expect(await waitUntil { partitionStateCount(recorder) == 2 })
        try await advanceToNextSnapshot(clock: clock, recorder: recorder, expectedCount: 4)

        let afterQuietReport = try #require(aggregateSnapshots(recorder).last)
        #expect(afterQuietReport.activePartitionCount == 1)
        #expect(afterQuietReport.totalDroppedEventCount == 5)
        #expect(afterQuietReport.overflowEventCount == 0)

        // Drops on top of the remembered count still register.
        proxy.report(partitionState(droppedEventCount: 7, queueDepth: 0))
        #expect(await waitUntil { partitionStateCount(recorder) == 3 })
        try await advanceToNextSnapshot(clock: clock, recorder: recorder, expectedCount: 5)

        let afterNewDrops = try #require(aggregateSnapshots(recorder).last)
        #expect(afterNewDrops.totalDroppedEventCount == 7)
        #expect(afterNewDrops.overflowEventCount == 2)
    }

    @Test("A count below the remembered one comes from a new partition and is counted in full")
    func resetPartitionCountIsCountedInFull() async throws {
        let clock = TestClock()
        let recorder = EventHubMetricRecorder()
        let proxy = EventPipelineMetricsReporterProxy(
            hubKind: .genericTask,
            reporter: recorder,
            snapshotInterval: .seconds(30),
            clock: clock
        )
        defer { proxy.cancelImmediately() }

        proxy.report(partitionState(droppedEventCount: 5, queueDepth: 0))
        #expect(await waitUntil { partitionStateCount(recorder) == 1 })
        try await advanceToNextSnapshot(clock: clock, recorder: recorder, expectedCount: 1)

        // A partition that reuses the identifier starts counting from zero.
        proxy.report(partitionState(droppedEventCount: 2, queueDepth: 0))
        #expect(await waitUntil { partitionStateCount(recorder) == 2 })
        try await advanceToNextSnapshot(clock: clock, recorder: recorder, expectedCount: 2)

        let snapshot = try #require(aggregateSnapshots(recorder).last)
        #expect(snapshot.totalDroppedEventCount == 7)
        #expect(snapshot.overflowEventCount == 2)
    }
}

private func partitionState(droppedEventCount: Int, queueDepth: Int) -> EventPipelineMetric {
    .partitionState(
        EventPipelinePartitionStateMetric(
            partitionID: "quiet-partition",
            queueDepth: queueDepth,
            droppedEventCount: droppedEventCount,
            oldestQueuedEventAge: nil
        )
    )
}

private func aggregateSnapshots(_ recorder: EventHubMetricRecorder) -> [EventPipelineAggregateSnapshotMetric] {
    recorder.snapshot().compactMap { metric in
        guard case .aggregateSnapshot(let snapshot) = metric else { return nil }
        return snapshot
    }
}

private func partitionStateCount(_ recorder: EventHubMetricRecorder) -> Int {
    recorder.snapshot().filter {
        if case .partitionState = $0 { true } else { false }
    }.count
}

/// Waits until the snapshot loop sleeps, moves the clock one interval ahead
/// and waits for the resulting snapshot.
private func advanceToNextSnapshot(
    clock: TestClock,
    recorder: EventHubMetricRecorder,
    expectedCount: Int
) async throws {
    try #require(await clock.waitForWaiters(count: 1))
    clock.advance(by: .seconds(30))
    try #require(await waitUntil { aggregateSnapshots(recorder).count == expectedCount })
}

private func waitUntil(_ condition: @Sendable () -> Bool) async -> Bool {
    for _ in 0..<300 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}
