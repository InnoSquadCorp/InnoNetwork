import Foundation
import InnoNetworkTestSupport
import Testing

@testable import InnoNetwork

/// The metrics proxy hands each metric to its aggregator on a queue, so a
/// metric is aggregated later than its hub reported it. The one-per-second
/// emission throttle has to run on the time of the report: on the time of the
/// aggregation, a state that waited in the queue while the clock moved takes
/// the slot of the state reported after the move.
@Suite("Event pipeline metric timestamps")
struct EventPipelineMetricTimestampTests {

    @Test("A state reported before the clock moves does not take the emission slot of one reported after")
    func queuedStateKeepsItsReportTime() async {
        let clock = TestClock()
        let recorder = EventHubMetricRecorder()
        let proxy = EventPipelineMetricsReporterProxy(
            hubKind: .genericTask,
            reporter: recorder,
            snapshotInterval: .seconds(30),
            clock: clock
        )

        // No suspension point separates these calls, so the ingest task has
        // usually aggregated none of the reports when the clock moves. That
        // is the order a hub's reconciliation loop meets when the queue lags
        // behind it.
        proxy.report(consumerState(queueDepth: 1))
        proxy.report(consumerState(queueDepth: 2))
        clock.advance(by: .milliseconds(1_100))
        proxy.report(consumerState(queueDepth: 3))
        await proxy.shutdown()

        // One state per second and consumer: the first one, and the one
        // reported 1.1 seconds after it. The second shares the first one's
        // second however late it is aggregated.
        let emittedDepths = recorder.snapshot().compactMap { metric -> Int? in
            guard case .consumerState(let state) = metric else { return nil }
            return state.queueDepth
        }
        #expect(emittedDepths == [1, 3])
    }
}

private func consumerState(queueDepth: Int) -> EventPipelineMetric {
    .consumerState(
        EventPipelineConsumerStateMetric(
            partitionID: "lagging-partition",
            consumerID: "stream-consumer",
            queueDepth: queueDepth,
            droppedEventCount: 0,
            oldestQueuedEventAge: nil
        )
    )
}
