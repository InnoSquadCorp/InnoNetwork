import Foundation
import os

package final class EventPipelineMetricsReporterProxy: Sendable, EventPipelineMetricsReporting {
    package static let queueCapacity = 1_024

    /// A metric with the time its hub reported it.
    ///
    /// The ingest task reads the queue later, and the clock may have moved by
    /// then. Stamped at that point, a state reported in one emission window
    /// would be aggregated in the next and take the one-per-second slot of
    /// the state reported there, and the activity window would count from
    /// the queue's delay instead of from the report.
    private struct ReportedMetric: Sendable {
        let metric: EventPipelineMetric
        let reportedAt: Date
    }

    private let inputContinuation: AsyncStream<ReportedMetric>.Continuation
    private let outputContinuation: AsyncStream<EventPipelineMetric>.Continuation
    private let emitToOutput:
        @Sendable (EventPipelineMetric) -> AsyncStream<EventPipelineMetric>.Continuation.YieldResult
    private let aggregator: EventPipelineMetricsAggregator
    private let dropTracker: EventPipelineMetricsDropTracker
    private let ingestTask: Task<Void, Never>
    private let snapshotTask: Task<Void, Never>
    private let reporterTask: Task<Void, Never>
    private let clock: any InnoNetworkClock

    /// - Parameter ingestStartHook: Awaited by the ingest task before it
    ///   aggregates its first metric. Tests use it to queue metrics reported
    ///   at different clock readings before any of them is aggregated.
    package init(
        hubKind: EventPipelineHubKind,
        reporter: any EventPipelineMetricsReporting,
        snapshotInterval: Duration = .seconds(30),
        queueCapacity: Int = EventPipelineMetricsReporterProxy.queueCapacity,
        clock: any InnoNetworkClock = SystemClock(),
        ingestStartHook: (@Sendable () async -> Void)? = nil
    ) {
        let queueCapacity = max(1, queueCapacity)
        let input = AsyncStream<ReportedMetric>.makeStream(
            bufferingPolicy: .bufferingNewest(queueCapacity)
        )
        let output = AsyncStream<EventPipelineMetric>.makeStream(
            bufferingPolicy: .bufferingNewest(queueCapacity)
        )
        let aggregator = EventPipelineMetricsAggregator(hubKind: hubKind)
        let dropTracker = EventPipelineMetricsDropTracker()
        let emitToOutput: @Sendable (EventPipelineMetric) -> AsyncStream<EventPipelineMetric>.Continuation.YieldResult =
            { metric in
                let result = output.continuation.yield(metric)
                if case .dropped = result {
                    dropTracker.recordOutputOverflow()
                }
                return result
            }
        let ingestTask = Task {
            await ingestStartHook?()
            for await reported in input.stream {
                let emittedMetrics = await aggregator.ingest(reported.metric, now: reported.reportedAt)
                for emittedMetric in emittedMetrics {
                    _ = emitToOutput(emittedMetric)
                }
            }
        }
        let snapshotTask = Task {
            while !Task.isCancelled {
                do {
                    try await clock.sleep(for: snapshotInterval)
                } catch {
                    return
                }
                let reporterHealth = dropTracker.consumeSnapshot()
                let snapshot = await aggregator.makeSnapshot(
                    now: clock.now(),
                    totalDroppedMetricCount: reporterHealth.totalDroppedMetricCount,
                    metricsOverflowCount: reporterHealth.metricsOverflowCount
                )
                let result = emitToOutput(.aggregateSnapshot(snapshot))
                switch result {
                case .enqueued:
                    continue
                case .dropped:
                    // The reporter queue was already overflowing while publishing
                    // this snapshot. Carry the windowed overflow forward so that
                    // lossy reporter backpressure cannot erase the only snapshot
                    // that made the window non-zero.
                    dropTracker.carryForwardWindowOverflow(snapshot.metricsOverflowCount)
                    continue
                case .terminated:
                    return
                @unknown default:
                    return
                }
            }
        }
        let reporterTask = Task {
            for await metric in output.stream {
                reporter.report(metric)
            }
        }

        self.inputContinuation = input.continuation
        self.outputContinuation = output.continuation
        self.emitToOutput = emitToOutput
        self.aggregator = aggregator
        self.dropTracker = dropTracker
        self.ingestTask = ingestTask
        self.snapshotTask = snapshotTask
        self.reporterTask = reporterTask
        self.clock = clock
    }

    deinit {
        cancelImmediately()
    }

    package func report(_ metric: EventPipelineMetric) {
        let result = inputContinuation.yield(ReportedMetric(metric: metric, reportedAt: clock.now()))
        if case .dropped = result {
            dropTracker.recordInputOverflow()
        }
    }

    package func reportTerminalConsumerState(_ state: EventPipelineConsumerStateMetric) async {
        let emittedMetrics = await aggregator.recordAndEvictTerminalConsumerState(state, now: clock.now())
        for emittedMetric in emittedMetrics {
            _ = emitToOutput(emittedMetric)
        }
    }

    /// Stops metric admission and drains every metric accepted before this
    /// boundary through the reporter.
    ///
    /// Lifecycle owners call this from their explicit async shutdown path so
    /// no periodic snapshot or reporter callback outlives that boundary.
    /// `deinit` uses ``cancelImmediately()`` instead because it cannot await.
    package func shutdown() async {
        inputContinuation.finish()
        snapshotTask.cancel()
        await snapshotTask.value
        await ingestTask.value
        outputContinuation.finish()
        await reporterTask.value
    }

    /// Best-effort synchronous fallback for owners that are deallocated without
    /// first crossing their explicit async shutdown boundary.
    package func cancelImmediately() {
        inputContinuation.finish()
        snapshotTask.cancel()
        ingestTask.cancel()
        outputContinuation.finish()
        reporterTask.cancel()
    }
}

private struct EventPipelineMetricsDropSnapshot: Sendable {
    let totalDroppedMetricCount: Int
    let metricsOverflowCount: Int
}

private final class EventPipelineMetricsDropTracker: Sendable {
    private struct State: Sendable {
        var totalDroppedInputMetricCount = 0
        var totalDroppedOutputMetricCount = 0
        var windowDroppedInputMetricCount = 0
        var windowDroppedOutputMetricCount = 0
        var carriedWindowDroppedMetricCount = 0
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: .init())

    func recordInputOverflow() {
        state.withLock {
            $0.totalDroppedInputMetricCount += 1
            $0.windowDroppedInputMetricCount += 1
        }
    }

    func recordOutputOverflow() {
        state.withLock {
            $0.totalDroppedOutputMetricCount += 1
            $0.windowDroppedOutputMetricCount += 1
        }
    }

    func carryForwardWindowOverflow(_ count: Int) {
        guard count > 0 else { return }
        state.withLock {
            $0.carriedWindowDroppedMetricCount += count
        }
    }

    func consumeSnapshot() -> EventPipelineMetricsDropSnapshot {
        state.withLock {
            let snapshot = EventPipelineMetricsDropSnapshot(
                totalDroppedMetricCount: $0.totalDroppedInputMetricCount + $0.totalDroppedOutputMetricCount,
                metricsOverflowCount: $0.windowDroppedInputMetricCount
                    + $0.windowDroppedOutputMetricCount
                    + $0.carriedWindowDroppedMetricCount
            )
            $0.windowDroppedInputMetricCount = 0
            $0.windowDroppedOutputMetricCount = 0
            $0.carriedWindowDroppedMetricCount = 0
            return snapshot
        }
    }
}

private actor EventPipelineMetricsAggregator {
    private struct TimedValue<Value: Sendable>: Sendable {
        let value: Value
        let recordedAt: Date
    }

    private let hubKind: EventPipelineHubKind
    private var partitionStates: [String: TimedValue<EventPipelinePartitionStateMetric>] = [:]
    private var consumerStates: [String: TimedValue<EventPipelineConsumerStateMetric>] = [:]
    private var lastPartitionStateEmissionAt: [String: Date] = [:]
    private var lastConsumerStateEmissionAt: [String: Date] = [:]
    private var evictedConsumerKeys: [String: Date] = [:]
    /// Cumulative drop counts last reported per partition and per consumer.
    /// Reports carry cumulative counts, so these baselines outlive the
    /// 60-second activity window: forgetting the baseline of a partition that
    /// was quiet for a minute would count its earlier drops again on its next
    /// report. Only nonzero counts are kept, and beyond `maxDropBaselines` the
    /// least recently reported baseline is evicted.
    private var partitionDropBaselines: [String: TimedValue<Int>] = [:]
    private var consumerDropBaselines: [String: TimedValue<Int>] = [:]
    private static let maxDropBaselines = 4_096
    private var latencyValues: [TimeInterval] = []
    private var lowLatencyEmissionCounter: UInt64 = 0
    private var totalDroppedEventCount = 0
    private var overflowEventCount = 0

    init(hubKind: EventPipelineHubKind) {
        self.hubKind = hubKind
    }

    func ingest(_ metric: EventPipelineMetric, now: Date = .now) -> [EventPipelineMetric] {
        switch metric {
        case .partitionState(let state):
            return ingestPartitionState(state, now: now)
        case .consumerState(let state):
            return ingestConsumerState(state, now: now)
        case .consumerDeliveryLatency(let latency):
            return ingestLatency(latency)
        case .aggregateSnapshot:
            return [metric]
        }
    }

    func makeSnapshot(
        now: Date = .now,
        totalDroppedMetricCount: Int = 0,
        metricsOverflowCount: Int = 0
    ) -> EventPipelineAggregateSnapshotMetric {
        let activeWindow: TimeInterval = 60

        pruneEvictedConsumerKeys(now: now, activeWindow: activeWindow)
        partitionStates = partitionStates.filter {
            now.timeIntervalSince($0.value.recordedAt) <= activeWindow
        }
        consumerStates = consumerStates.filter {
            now.timeIntervalSince($0.value.recordedAt) <= activeWindow
        }
        // Emission throttling only looks one second back, so older timestamps
        // carry no information; dropping them keeps one-off partitions from
        // accumulating here for the life of the hub.
        lastPartitionStateEmissionAt = lastPartitionStateEmissionAt.filter {
            now.timeIntervalSince($0.value) <= activeWindow
        }
        lastConsumerStateEmissionAt = lastConsumerStateEmissionAt.filter {
            now.timeIntervalSince($0.value) <= activeWindow
        }

        let maxPartitionDepth = partitionStates.values.map(\.value.queueDepth).max() ?? 0
        let maxConsumerDepth = consumerStates.values.map(\.value.queueDepth).max() ?? 0
        let sortedLatencies = latencyValues.sorted()
        let snapshot = EventPipelineAggregateSnapshotMetric(
            hubKind: hubKind,
            activePartitionCount: partitionStates.count,
            activeConsumerCount: consumerStates.count,
            totalDroppedEventCount: totalDroppedEventCount,
            totalDroppedMetricCount: totalDroppedMetricCount,
            maxQueueDepth: max(maxPartitionDepth, maxConsumerDepth),
            p50DeliveryLatency: percentile(0.5, values: sortedLatencies),
            p95DeliveryLatency: percentile(0.95, values: sortedLatencies),
            overflowEventCount: overflowEventCount,
            metricsOverflowCount: metricsOverflowCount
        )
        overflowEventCount = 0
        latencyValues.removeAll(keepingCapacity: true)
        return snapshot
    }

    func recordAndEvictTerminalConsumerState(
        _ state: EventPipelineConsumerStateMetric,
        now: Date = .now
    ) -> [EventPipelineMetric] {
        let key = consumerStateKey(partitionID: state.partitionID, consumerID: state.consumerID)
        evictedConsumerKeys.removeValue(forKey: key)
        let emittedMetrics = ingestConsumerState(state, now: now, forceEmit: true)
        consumerStates.removeValue(forKey: key)
        consumerDropBaselines.removeValue(forKey: key)
        lastConsumerStateEmissionAt.removeValue(forKey: key)
        evictedConsumerKeys[key] = now
        return emittedMetrics
    }

    private func ingestPartitionState(
        _ state: EventPipelinePartitionStateMetric,
        now: Date
    ) -> [EventPipelineMetric] {
        partitionStates[state.partitionID] = TimedValue(value: state, recordedAt: now)

        let droppedDelta = Self.takeDroppedDelta(
            reported: state.droppedEventCount,
            key: state.partitionID,
            baselines: &partitionDropBaselines,
            now: now
        )
        if droppedDelta > 0 {
            totalDroppedEventCount += droppedDelta
            overflowEventCount += droppedDelta
            lastPartitionStateEmissionAt[state.partitionID] = now
            return [.partitionState(state)]
        }

        let lastEmission = lastPartitionStateEmissionAt[state.partitionID]
        guard shouldEmitStateMetric(lastEmissionAt: lastEmission, now: now) else {
            return []
        }
        lastPartitionStateEmissionAt[state.partitionID] = now
        return [.partitionState(state)]
    }

    private func ingestConsumerState(
        _ state: EventPipelineConsumerStateMetric,
        now: Date,
        forceEmit: Bool = false
    ) -> [EventPipelineMetric] {
        let key = consumerStateKey(partitionID: state.partitionID, consumerID: state.consumerID)
        guard forceEmit || evictedConsumerKeys[key] == nil else {
            return []
        }
        consumerStates[key] = TimedValue(value: state, recordedAt: now)

        let droppedDelta = Self.takeDroppedDelta(
            reported: state.droppedEventCount,
            key: key,
            baselines: &consumerDropBaselines,
            now: now
        )
        if droppedDelta > 0 {
            totalDroppedEventCount += droppedDelta
            overflowEventCount += droppedDelta
            lastConsumerStateEmissionAt[key] = now
            return [.consumerState(state)]
        }

        let lastEmission = lastConsumerStateEmissionAt[key]
        guard forceEmit || shouldEmitStateMetric(lastEmissionAt: lastEmission, now: now) else {
            return []
        }
        lastConsumerStateEmissionAt[key] = now
        return [.consumerState(state)]
    }

    private func ingestLatency(
        _ latency: EventPipelineConsumerDeliveryLatencyMetric
    ) -> [EventPipelineMetric] {
        latencyValues.append(latency.latency)
        if latency.latency >= 0.25 {
            return [.consumerDeliveryLatency(latency)]
        }

        lowLatencyEmissionCounter &+= 1
        if lowLatencyEmissionCounter.isMultiple(of: 64) {
            return [.consumerDeliveryLatency(latency)]
        }
        return []
    }

    private func shouldEmitStateMetric(lastEmissionAt: Date?, now: Date) -> Bool {
        guard let lastEmissionAt else { return true }
        return now.timeIntervalSince(lastEmissionAt) >= 1.0
    }

    private func consumerStateKey(partitionID: String, consumerID: String) -> String {
        "\(partitionID)::\(consumerID)"
    }

    private func pruneEvictedConsumerKeys(now: Date, activeWindow: TimeInterval) {
        evictedConsumerKeys = evictedConsumerKeys.filter {
            now.timeIntervalSince($0.value) <= activeWindow
        }
    }

    /// Returns how many drops `reported` adds to the cumulative count last
    /// recorded for `key`, and records `reported` as the new baseline.
    private static func takeDroppedDelta(
        reported: Int,
        key: String,
        baselines: inout [String: TimedValue<Int>],
        now: Date
    ) -> Int {
        let baseline = baselines[key]?.value ?? 0
        // Counts only grow while a partition or consumer lives. A count below
        // the baseline comes from a new one that reuses the identifier, so all
        // of it is new.
        let delta = reported >= baseline ? reported - baseline : max(0, reported)
        guard reported > 0 else {
            baselines.removeValue(forKey: key)
            return delta
        }
        baselines[key] = TimedValue(value: reported, recordedAt: now)
        if baselines.count > maxDropBaselines,
            let oldest = baselines.min(by: { $0.value.recordedAt < $1.value.recordedAt })?.key
        {
            baselines.removeValue(forKey: oldest)
        }
        return delta
    }

    private func percentile(_ percentile: Double, values: [TimeInterval]) -> TimeInterval? {
        guard !values.isEmpty else { return nil }
        let clampedPercentile = min(1.0, max(0.0, percentile))
        let index = Int((Double(values.count - 1) * clampedPercentile).rounded(.toNearestOrAwayFromZero))
        return values[index]
    }
}
