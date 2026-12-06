import Darwin
import Foundation
import InnoNetwork
import InnoNetworkDownload
import InnoNetworkWebSocket

private struct BenchmarkResult: Codable, Sendable {
    let name: String
    let group: String
    let iterations: Int
    let elapsedSeconds: Double
    let operationsPerSecond: Double
    /// Process high-water resident memory in bytes, sampled immediately
    /// after the benchmark closure returned via
    /// `mach_task_basic_info.resident_size_max`. `nil` when the kernel call
    /// failed and on baseline reports captured before memory metrics were
    /// added (Codable decodes the missing key as `nil`, keeping the
    /// baseline contract backwards compatible).
    let peakResidentBytes: UInt64?
    /// Current resident-memory delta (`postResidentBytes -
    /// preResidentBytes`) in bytes. Positive values surface process resident
    /// growth that throughput-only metrics miss; negative values mean the
    /// process returned resident pages before the closure completed. This is
    /// not an allocation counter. `nil` for the same reasons as
    /// ``peakResidentBytes``.
    let residentDeltaBytes: Int64?
}

private struct BenchmarkReport: Codable, Sendable {
    let version: Int
    let generatedAt: String
    let results: [BenchmarkResult]
    let baseline: BenchmarkBaselineSummary?
}

private struct BenchmarkBaselineSummary: Codable, Sendable {
    let baselinePath: String
    let enforceBaseline: Bool
    let maxRegressionPercent: Double
    let guardThresholds: [BenchmarkGuardThreshold]
    let regressionReason: String?
    let deltas: [BenchmarkBaselineDelta]
    let guardFailures: [BenchmarkGuardFailure]

    private enum CodingKeys: String, CodingKey {
        case baselinePath, enforceBaseline, maxRegressionPercent, guardThresholds,
            regressionReason, deltas, guardFailures
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        baselinePath = try container.decode(String.self, forKey: .baselinePath)
        enforceBaseline = try container.decode(Bool.self, forKey: .enforceBaseline)
        maxRegressionPercent = try container.decode(Double.self, forKey: .maxRegressionPercent)
        // `guardThresholds` was introduced after the original baseline format.
        // Older baseline JSONs that lack the key still decode cleanly with an
        // empty default so `--enforce-baseline` continues to work against
        // captured-before-the-field reports.
        guardThresholds =
            try container.decodeIfPresent([BenchmarkGuardThreshold].self, forKey: .guardThresholds)
            ?? []
        regressionReason = try container.decodeIfPresent(String.self, forKey: .regressionReason)
        deltas = try container.decode([BenchmarkBaselineDelta].self, forKey: .deltas)
        guardFailures = try container.decode([BenchmarkGuardFailure].self, forKey: .guardFailures)
    }

    init(
        baselinePath: String,
        enforceBaseline: Bool,
        maxRegressionPercent: Double,
        guardThresholds: [BenchmarkGuardThreshold],
        regressionReason: String?,
        deltas: [BenchmarkBaselineDelta],
        guardFailures: [BenchmarkGuardFailure]
    ) {
        self.baselinePath = baselinePath
        self.enforceBaseline = enforceBaseline
        self.maxRegressionPercent = maxRegressionPercent
        self.guardThresholds = guardThresholds
        self.regressionReason = regressionReason
        self.deltas = deltas
        self.guardFailures = guardFailures
    }
}

private struct BenchmarkGuardThreshold: Codable, Sendable {
    let identifier: BenchmarkIdentifier
    let maxRegressionPercent: Double
}

private struct BenchmarkBaselineDelta: Codable, Sendable {
    let group: String
    let name: String
    let baselineOperationsPerSecond: Double
    let currentOperationsPerSecond: Double
    let deltaPercent: Double
    let isGuarded: Bool
    let maxRegressionPercent: Double?
}

private struct BenchmarkIdentifier: Codable, Hashable, Sendable {
    let group: String
    let name: String

    var displayName: String { "\(group)/\(name)" }

    static func parse(_ rawValue: String) throws -> BenchmarkIdentifier {
        let components = rawValue.split(separator: "/", maxSplits: 1).map(String.init)
        guard components.count == 2, !components[0].isEmpty, !components[1].isEmpty else {
            throw NSError(
                domain: "InnoNetworkBenchmarks",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Invalid benchmark identifier '\(rawValue)'. Use the format group/name."
                ]
            )
        }
        return BenchmarkIdentifier(group: components[0], name: components[1])
    }
}

private struct BaselineComparison: Sendable {
    let identifier: BenchmarkIdentifier
    let deltaPercent: Double
    let isGuarded: Bool
    let maxRegressionPercent: Double?
}

private struct BenchmarkGuardFailure: Codable, Sendable {
    let identifier: BenchmarkIdentifier
    let deltaPercent: Double
    let maxRegressionPercent: Double
    let regressionReason: String?
}

private struct ResidentMemorySnapshot: Sendable {
    let residentBytes: UInt64
    let peakResidentBytes: UInt64
}

private struct BenchmarkOptions: Sendable {
    let quick: Bool
    let only: String?
    let jsonOutputPath: String?
    let baselinePath: String
    let enforceBaseline: Bool
    let guardBenchmarks: Set<BenchmarkIdentifier>
    let maxRegressionPercent: Double
    let guardThresholds: [BenchmarkIdentifier: Double]
    let regressionReason: String?

    static func parse(arguments: [String]) throws -> BenchmarkOptions {
        let defaultBaseline = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Baselines/default.json")
            .path

        var quick = false
        var only: String?
        var jsonOutputPath: String?
        var baselinePath = defaultBaseline
        var enforceBaseline = false
        var guardBenchmarks: Set<BenchmarkIdentifier> = []
        var maxRegressionPercent = 0.0
        var guardThresholds: [BenchmarkIdentifier: Double] = [:]
        var regressionReason = ProcessInfo.processInfo.environment["INNO_BENCHMARK_REGRESSION_REASON"]

        var iterator = arguments.makeIterator()
        func requiredValue(
            code: Int,
            description: String
        ) throws -> String {
            guard let value = iterator.next(), !value.hasPrefix("-") else {
                throw NSError(
                    domain: "InnoNetworkBenchmarks",
                    code: code,
                    userInfo: [
                        NSLocalizedDescriptionKey: description
                    ]
                )
            }
            return value
        }

        while let argument = iterator.next() {
            switch argument {
            case "--quick":
                quick = true
            case "--only":
                let scope = try requiredValue(code: 16, description: "Missing scope after --only.")
                guard ["cache", "coalescing", "events", "json", "websocket-lifecycle"].contains(scope) else {
                    throw NSError(
                        domain: "InnoNetworkBenchmarks", code: 16,
                        userInfo: [NSLocalizedDescriptionKey: "Unknown benchmark scope: \(scope)"])
                }
                only = scope
            case "--json-path":
                let path = try requiredValue(
                    code: 3,
                    description: "Missing path after --json-path."
                )
                jsonOutputPath = path
            case "--baseline":
                let override = try requiredValue(
                    code: 4,
                    description: "Missing path after --baseline."
                )
                baselinePath = override
            case "--enforce-baseline":
                enforceBaseline = true
            case "--guard-benchmark":
                let rawIdentifier = try requiredValue(
                    code: 5,
                    description: "Missing benchmark identifier after --guard-benchmark."
                )
                guardBenchmarks.insert(try BenchmarkIdentifier.parse(rawIdentifier))
            case "--max-regression-percent":
                let rawPercent = try requiredValue(
                    code: 6,
                    description: "Missing or invalid numeric value after --max-regression-percent."
                )
                guard let percent = Double(rawPercent), percent >= 0 else {
                    throw NSError(
                        domain: "InnoNetworkBenchmarks",
                        code: 6,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Missing or invalid numeric value after --max-regression-percent."
                        ]
                    )
                }
                maxRegressionPercent = percent
            case "--guard-threshold":
                let rawThreshold = try requiredValue(
                    code: 14,
                    description: "Missing benchmark threshold after --guard-threshold."
                )
                let parts = rawThreshold.split(separator: "=", maxSplits: 1).map(String.init)
                guard parts.count == 2,
                    let percent = Double(parts[1]),
                    percent >= 0
                else {
                    throw NSError(
                        domain: "InnoNetworkBenchmarks",
                        code: 14,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Invalid --guard-threshold '\(rawThreshold)'. Use group/name=percent."
                        ]
                    )
                }
                guardThresholds[try BenchmarkIdentifier.parse(parts[0])] = percent
            case "--regression-reason":
                let reason = try requiredValue(
                    code: 15,
                    description: "Missing text after --regression-reason."
                )
                regressionReason = reason
            default:
                throw NSError(
                    domain: "InnoNetworkBenchmarks",
                    code: 13,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Unknown benchmark option '\(argument)'."
                    ]
                )
            }
        }

        return BenchmarkOptions(
            quick: quick,
            only: only,
            jsonOutputPath: jsonOutputPath,
            baselinePath: baselinePath,
            enforceBaseline: enforceBaseline,
            guardBenchmarks: guardBenchmarks,
            maxRegressionPercent: maxRegressionPercent,
            guardThresholds: guardThresholds,
            regressionReason: regressionReason
        )
    }

    func guardThreshold(for identifier: BenchmarkIdentifier) -> Double {
        guardThresholds[identifier] ?? maxRegressionPercent
    }
}

private actor BenchmarkCounter {
    private var value = 0
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var target = 0

    func reset(target: Int) {
        value = 0
        self.target = target
        continuations.removeAll(keepingCapacity: true)
    }

    func increment() {
        value += 1
        if value >= target {
            let pendingContinuations = continuations
            continuations.removeAll(keepingCapacity: true)
            for continuation in pendingContinuations {
                continuation.resume()
            }
        }
    }

    func wait() async {
        if value >= target { return }
        await withCheckedContinuation { continuation in
            self.continuations.append(continuation)
            if self.value >= self.target {
                let pendingContinuations = self.continuations
                self.continuations.removeAll(keepingCapacity: true)
                for pendingContinuation in pendingContinuations {
                    pendingContinuation.resume()
                }
            }
        }
    }
}

private enum InnoNetworkBenchmarks {
    /// The in-memory benchmark sessions implement only `data(for:)`.
    /// Preserve the production presets' 5 MiB ceiling while selecting their
    /// supported buffered transport explicitly; bounded streaming must not
    /// fall back after `bytes(for:context:)` reports that it is unsupported.
    private static let inMemorySessionBufferingPolicy: ResponseBodyBufferingPolicy =
        .buffered(maxBytes: NetworkConfiguration.defaultResponseBodyByteLimit)

    static func runMain() async throws {
        let options = try BenchmarkOptions.parse(arguments: Array(CommandLine.arguments.dropFirst()))
        let results = try await runBenchmarks(options: options)
        let baselineSummary = try printBaselineDiff(results: results, options: options)
        let report = BenchmarkReport(
            version: 2,
            generatedAt: ISO8601DateFormatter().string(from: .now),
            results: results,
            baseline: baselineSummary
        )

        print("InnoNetwork Benchmarks")
        for result in results {
            var line =
                "- \(result.group)/\(result.name): "
                + "\(String(format: "%.2f", result.operationsPerSecond)) ops/s "
                + "(\(String(format: "%.4f", result.elapsedSeconds))s, n=\(result.iterations))"
            if let resident = result.peakResidentBytes {
                let mib = Double(resident) / (1024.0 * 1024.0)
                line += " · resident \(String(format: "%.1f", mib)) MiB"
            }
            if let delta = result.residentDeltaBytes {
                let kib = Double(delta) / 1024.0
                line += " (Δ \(String(format: "%+.1f", kib)) KiB)"
            }
            print(line)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let jsonData = try encoder.encode(report)
        if let jsonOutputPath = options.jsonOutputPath {
            try jsonData.write(to: URL(fileURLWithPath: jsonOutputPath), options: .atomic)
            print("JSON summary written to \(jsonOutputPath)")
        }
        if let jsonString = String(data: jsonData, encoding: .utf8) {
            print(jsonString)
        }

        let guardFailures = baselineSummary?.guardFailures ?? []
        if !guardFailures.isEmpty {
            let failureSummary =
                guardFailures
                .map { failure in
                    "\(failure.identifier.displayName) regressed by "
                        + "\(String(format: "%.2f", abs(failure.deltaPercent)))% "
                        + "(limit \(String(format: "%.2f", failure.maxRegressionPercent))%)"
                }
                .joined(separator: "; ")
            throw NSError(
                domain: "InnoNetworkBenchmarks",
                code: 7,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Baseline regression guard failed: \(failureSummary)"
                ]
            )
        }
    }

    private static func runBenchmarks(options: BenchmarkOptions) async throws -> [BenchmarkResult] {
        if let only = options.only {
            switch only {
            case "events":
                return [
                    try await benchmarkTaskEventHubDelivery(
                        iterations: options.quick ? 300_000 : 1_000_000,
                        name: "task-event-fanout-single")
                ]
            case "cache": return [try await benchmarkResponseCacheRevalidation(iterations: 50_000_000)]
            case "coalescing": return [try await benchmarkRequestCoalescing(iterations: 100_000)]
            case "websocket-lifecycle":
                // Diagnostic subset only; the full guard and iteration count are unchanged.
                return [
                    try await benchmarkWebSocketLifecycleTransitionTable(
                        iterations: options.quick ? 20_000_000 : 40_000_000)
                ]
            #if INNO_BENCHMARK_PRESERVED_JSON
            case "json": return try await benchmarkPreservedJSON(iterations: options.quick ? 20_000 : 100_000)
            #endif
            default:
                throw NSError(
                    domain: "InnoNetworkBenchmarks", code: 17,
                    userInfo: [NSLocalizedDescriptionKey: "JSON benchmark support is not enabled in this build."])
            }
        }
        var results: [BenchmarkResult] = []
        let encoderIterations = options.quick ? 2_000 : 20_000
        let eventIterations = options.quick ? 10_000 : 20_000
        // The guarded single-listener path waits for each delivery, so it
        // measures the complete hub-to-handler hop without building a large
        // scheduler-sensitive backlog on hosted runners.
        // Keep the guarded sample multi-second even on faster local hosts.
        // The same-runner script copies this harness to both implementations;
        // this increases observation time without changing the 20% guard.
        let guardedEventIterations = options.quick ? 300_000 : 1_000_000
        let persistenceIterations = options.quick ? 300 : 3_000
        // Each restore yields the CPU several times (actor hop, flock, file
        // syscalls), so a short sample is sensitive to runner contention:
        // 1,000 restores lasted about 2 seconds on hosted runners and varied
        // about 18% between back-to-back samples of one binary. A longer
        // sample averages more contention bursts. The same-runner script
        // copies this harness to both revisions; the 20% guard is unchanged.
        let restoreIterations = options.quick ? 4_000 : 8_000
        let cacheIterations = options.quick ? 10_000_000 : 20_000_000
        let reconnectIterations = 20_000
        let sendQueueIterations = options.quick ? 10_000_000 : 20_000_000
        let lifecycleIterations = options.quick ? 20_000_000 : 40_000_000
        // The guarded websocket microbenchmarks were finishing in just a few
        // milliseconds in `--quick` mode, which made CI regressions overly
        // sensitive to runner scheduling noise. Keep the coarse smoke gate fast,
        // but run these two long enough that a brief preemption does not look
        // like a >20% regression.
        let closeDispositionIterations = options.quick ? 300_000_000 : 600_000_000
        let pingContextIterations = options.quick ? 50_000_000 : 100_000_000

        results.append(
            try await measure(name: "query-encoder-small", group: "encoding", iterations: encoderIterations) { count in
                let encoder = URLQueryEncoder(keyEncodingStrategy: URLQueryKeyEncodingStrategy.convertToSnakeCase)
                let payload = SmallPayload.sample
                for _ in 0..<count {
                    _ = try encoder.encode(payload)
                }
            })

        results.append(
            try await measure(name: "query-encoder-large", group: "encoding", iterations: encoderIterations) { count in
                let encoder = URLQueryEncoder(keyEncodingStrategy: URLQueryKeyEncodingStrategy.convertToSnakeCase)
                let payload = LargePayload.sample
                for _ in 0..<count {
                    _ = try encoder.encode(payload)
                }
            })

        results.append(
            try await benchmarkTaskEventHubDelivery(
                iterations: guardedEventIterations,
                name: "task-event-fanout-single"))
        results.append(
            try await benchmarkTaskEventHubFanOut(
                iterations: eventIterations, listeners: 8, name: "task-event-fanout-many"))
        results.append(try await benchmarkTaskEventHubSlowIsolation(iterations: eventIterations))
        results.append(try await benchmarkPersistenceAppend(iterations: persistenceIterations))
        results.append(try await benchmarkPersistenceReplay(iterations: persistenceIterations))
        results.append(try await benchmarkPersistenceCompaction(iterations: max(1_050, persistenceIterations)))
        results.append(try await benchmarkPersistenceRestore(iterations: restoreIterations))
        results.append(try await benchmarkReconnectDecision(iterations: reconnectIterations))
        results.append(try await benchmarkCloseDispositionClassify(iterations: closeDispositionIterations))
        results.append(try await benchmarkPingContextCreation(iterations: pingContextIterations))
        results.append(try await benchmarkWebSocketSendQueue(iterations: sendQueueIterations))
        results.append(try await benchmarkWebSocketLifecycleTransitionTable(iterations: lifecycleIterations))
        // These guarded async paths were previously measured for only
        // 0.1-0.2 seconds in quick mode. A brief scheduler preemption could
        // therefore move a three-sample median past the 20% gate. Keep quick
        // runs bounded while giving each path a multi-second observation.
        let clientIterations = 20_000
        results.append(try await benchmarkRequestPipeline(iterations: clientIterations))
        results.append(try await benchmarkRequestCoalescing(iterations: clientIterations))
        results.append(try await benchmarkConcurrentClientThroughput(iterations: clientIterations))
        results.append(try await benchmarkResponseCacheLookup(iterations: cacheIterations))
        results.append(try await benchmarkResponseCacheRevalidation(iterations: cacheIterations))
        // The decoding-interceptor guards exercise the async request pipeline
        // and were too short at 2k iterations on hosted runners. Keep them in
        // the quick smoke set, but measure a multi-second sample so transient
        // scheduling noise does not look like a real interceptor regression.
        let interceptorIterations = options.quick ? 50_000 : 100_000
        results.append(
            try await benchmarkDecodingInterceptorChain(
                depth: 1,
                iterations: interceptorIterations,
                name: "decoding-interceptor-chain-1"))
        results.append(
            try await benchmarkDecodingInterceptorChain(
                depth: 3,
                iterations: interceptorIterations,
                name: "decoding-interceptor-chain-3"))
        results.append(
            try await benchmarkDecodingInterceptorChain(
                depth: 8,
                iterations: interceptorIterations,
                name: "decoding-interceptor-chain-8"))

        // Streaming-collect measures the default `.streaming` buffering
        // policy end to end through a URLProtocol-backed real URLSession —
        // the production transport shape that byte-wise AsyncBytes
        // collection previously left unmeasured.
        let streamingCollectIterations = options.quick ? 30 : 120
        results.append(
            try await benchmarkStreamingCollect(iterations: streamingCollectIterations))

        return results
    }

    // Opt-in at build time so the identical harness still builds against the
    // historical runtime baseline, which predates preserved JSON entirely.
    #if INNO_BENCHMARK_PRESERVED_JSON
    private struct JSONEnvelope: Codable {
        let id: Int
        let label: String
        let document: PreservedJSON
    }

    private static func benchmarkPreservedJSON(iterations: Int) async throws -> [BenchmarkResult] {
        let row = #"{"integer":9007199254740993123456789,"exponent":1.2300e+99,"text":"한글\\value","unknown":true}"#
        let bytes = Data(("[" + Array(repeating: row, count: 32).joined(separator: ",") + "]").utf8)
        let document = try PreservedJSON(data: bytes)
        let envelope = JSONEnvelope(id: 42, label: "mixed", document: document)
        let encoded = try PreservedJSONCoding.encode(envelope)
        let schema = JSONSchema.array(
            items: .object(
                properties: ["integer": .integer, "exponent": .number, "text": .string],
                required: ["integer", "text"], allowsAdditionalProperties: true))
        let alternatives = Array(repeating: schema, count: 8)
        var results: [BenchmarkResult] = []
        results.append(
            try await measure(name: "parse-preserved", group: "json", iterations: iterations) { count in
                for _ in 0..<count {
                    let result = try PreservedJSON(data: bytes)
                    precondition(result.data == bytes)
                }
            })
        results.append(
            try await measure(name: "decode-mixed", group: "json", iterations: iterations) { count in
                for _ in 0..<count {
                    let result = try PreservedJSONCoding.decode(JSONEnvelope.self, from: encoded)
                    precondition(result.id == 42 && result.document.data == bytes)
                }
            })
        results.append(
            try await measure(name: "encode-mixed", group: "json", iterations: iterations) { count in
                for _ in 0..<count {
                    let result = try PreservedJSONCoding.encode(envelope)
                    precondition(result == encoded)
                }
            })
        results.append(
            try await measure(name: "anyof-all-matches", group: "json", iterations: iterations) { count in
                for _ in 0..<count {
                    let matches = try JSONSchema.matchingAlternatives(alternatives, document: document)
                    precondition(matches == Array(0..<8))
                }
            })
        results.append(
            try await measure(name: "reject-work-limit", group: "json", iterations: iterations) { count in
                let limits = JSONProcessingLimits(maximumValidationWork: 16)
                for _ in 0..<count {
                    do {
                        _ = try JSONSchema.matchingAlternatives(alternatives, document: document, limits: limits)
                        preconditionFailure("Validation must not accept exhausted work budgets")
                    } catch JSONProcessingError.resourceLimit {}
                }
            })
        return results
    }
    #endif

    /// Runs `work` once with a small untimed warmup count before the timed
    /// full-count pass, so allocator, actor, and cache cold-start costs are
    /// not folded into every sample. Benchmarks whose closure mutates state
    /// shared with the timed pass (append-log seeding and the like) opt out
    /// with `warmupIterations: 0`.
    private static func measure(
        name: String,
        group: String,
        iterations: Int,
        warmupIterations: Int? = nil,
        work: (Int) async throws -> Void
    ) async throws -> BenchmarkResult {
        let resolvedWarmup = warmupIterations ?? max(1, iterations / 20)
        if resolvedWarmup > 0 {
            try await work(resolvedWarmup)
        }
        let clock = ContinuousClock()
        let preMemory = currentResidentMemorySnapshot()
        let start = clock.now
        try await work(iterations)
        let elapsed = start.duration(to: clock.now)
        let postMemory = currentResidentMemorySnapshot()
        let elapsedSeconds = max(
            Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000_000.0,
            0.000_001
        )

        let residentDeltaBytes: Int64?
        if let post = postMemory?.residentBytes,
            let pre = preMemory?.residentBytes,
            let postSigned = Int64(exactly: post),
            let preSigned = Int64(exactly: pre)
        {
            residentDeltaBytes = postSigned - preSigned
        } else {
            residentDeltaBytes = nil
        }

        return BenchmarkResult(
            name: name,
            group: group,
            iterations: iterations,
            elapsedSeconds: elapsedSeconds,
            operationsPerSecond: Double(iterations) / elapsedSeconds,
            peakResidentBytes: postMemory?.peakResidentBytes,
            residentDeltaBytes: residentDeltaBytes
        )
    }

    /// Current process resident-memory snapshot via `mach_task_basic_info`.
    /// Returns `nil` if the Mach call fails for any reason. Used for memory
    /// metrics in ``measure(name:group:iterations:work:)``.
    private static func currentResidentMemorySnapshot() -> ResidentMemorySnapshot? {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { infoPtr -> kern_return_t in
            infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { reboundPtr in
                task_info(
                    mach_task_self_,
                    task_flavor_t(MACH_TASK_BASIC_INFO),
                    reboundPtr,
                    &count
                )
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return ResidentMemorySnapshot(
            residentBytes: info.resident_size,
            peakResidentBytes: info.resident_size_max
        )
    }

    private static func benchmarkTaskEventHubFanOut(
        iterations: Int,
        listeners: Int,
        name: String
    ) async throws -> BenchmarkResult {
        try await measure(name: name, group: "events", iterations: iterations) { count in
            let hub = TaskEventHub<String>(
                policy: EventDeliveryPolicy(
                    maxBufferedEventsPerPartition: max(1_024, count),
                    maxBufferedEventsPerConsumer: max(1_024, count),
                    overflowPolicy: .dropOldest
                )
            )
            let counter = BenchmarkCounter()
            await counter.reset(target: count * listeners)
            for _ in 0..<listeners {
                _ = await hub.addListener(taskID: "fanout") { _ in
                    await counter.increment()
                }
            }
            for index in 0..<count {
                await hub.publish("event-\(index)", for: "fanout")
            }
            await counter.wait()
            await hub.finish(taskID: "fanout")
        }
    }

    /// Measures a complete admission-to-handler delivery for every event.
    ///
    /// The burst fan-out benchmark above intentionally exercises buffered
    /// throughput. Keeping this guarded single-listener benchmark synchronous
    /// prevents executor backlog and runner scheduling from dominating the
    /// regression signal.
    private static func benchmarkTaskEventHubDelivery(
        iterations: Int,
        name: String
    ) async throws -> BenchmarkResult {
        try await measure(name: name, group: "events", iterations: iterations) { count in
            let hub = TaskEventHub<String>()
            _ = await hub.addListener(taskID: "delivery") { _ in }
            for index in 0..<count {
                await hub.publishAndWaitForDelivery("event-\(index)", for: "delivery")
            }
            await hub.finish(taskID: "delivery")
        }
    }

    private static func benchmarkTaskEventHubSlowIsolation(iterations: Int) async throws -> BenchmarkResult {
        try await measure(name: "task-event-slow-isolation", group: "events", iterations: iterations) { count in
            let hub = TaskEventHub<String>(
                policy: EventDeliveryPolicy(
                    maxBufferedEventsPerPartition: max(1_024, count),
                    maxBufferedEventsPerConsumer: max(1_024, count),
                    overflowPolicy: .dropOldest
                )
            )
            let fastCounter = BenchmarkCounter()
            await fastCounter.reset(target: count)
            _ = await hub.addListener(taskID: "fast") { _ in
                await fastCounter.increment()
            }
            _ = await hub.addListener(taskID: "slow") { _ in
                try? await Task.sleep(for: .milliseconds(1))
            }
            for index in 0..<count {
                await hub.publish("fast-\(index)", for: "fast")
                await hub.publish("slow-\(index)", for: "slow")
            }
            await fastCounter.wait()
            await hub.finish(taskID: "fast")
            await hub.finish(taskID: "slow")
        }
    }

    private static func benchmarkPersistenceAppend(iterations: Int) async throws -> BenchmarkResult {
        let directory = try makeTemporaryDirectory(prefix: "append")
        defer { try? FileManager.default.removeItem(at: directory) }

        return try await measure(
            name: "append-log-write", group: "persistence", iterations: iterations, warmupIterations: 0
        ) { count in
            let persistence = try DownloadTaskPersistence(
                sessionIdentifier: "bench.append",
                baseDirectoryURL: directory
            )
            for index in 0..<count {
                try await persistence.upsert(
                    id: "task-\(index)",
                    url: URL(string: "https://example.com/\(index)")!,
                    destinationURL: directory.appendingPathComponent("file-\(index)")
                )
            }
        }
    }

    private static func benchmarkPersistenceReplay(iterations: Int) async throws -> BenchmarkResult {
        let directory = try makeTemporaryDirectory(prefix: "replay")
        defer { try? FileManager.default.removeItem(at: directory) }

        let seed = try DownloadTaskPersistence(sessionIdentifier: "bench.replay", baseDirectoryURL: directory)
        for index in 0..<iterations {
            try await seed.upsert(
                id: "task-\(index)",
                url: URL(string: "https://example.com/\(index)")!,
                destinationURL: directory.appendingPathComponent("file-\(index)")
            )
        }

        return try await measure(name: "append-log-replay", group: "persistence", iterations: iterations) { count in
            let replayed = try DownloadTaskPersistence(
                sessionIdentifier: "bench.replay",
                baseDirectoryURL: directory
            )
            for _ in 0..<count {
                _ = await replayed.allRecords()
            }
        }
    }

    private static func benchmarkPersistenceCompaction(iterations: Int) async throws -> BenchmarkResult {
        let directory = try makeTemporaryDirectory(prefix: "compact")
        defer { try? FileManager.default.removeItem(at: directory) }

        return try await measure(
            name: "append-log-compaction", group: "persistence", iterations: iterations, warmupIterations: 0
        ) { count in
            let persistence = try DownloadTaskPersistence(
                sessionIdentifier: "bench.compact",
                baseDirectoryURL: directory
            )
            for index in 0..<count {
                try await persistence.upsert(
                    id: "task-\(index)",
                    url: URL(string: "https://example.com/\(index)")!,
                    destinationURL: directory.appendingPathComponent("file-\(index)")
                )
            }
        }
    }

    private static func benchmarkPersistenceRestore(iterations: Int) async throws -> BenchmarkResult {
        let directory = try makeTemporaryDirectory(prefix: "restore")
        defer { try? FileManager.default.removeItem(at: directory) }

        let seed = try DownloadTaskPersistence(sessionIdentifier: "bench.restore", baseDirectoryURL: directory)
        for index in 0..<200 {
            try await seed.upsert(
                id: "task-\(index)",
                url: URL(string: "https://example.com/\(index)")!,
                destinationURL: directory.appendingPathComponent("file-\(index)")
            )
        }

        return try await measure(name: "download-persistence-restore", group: "persistence", iterations: iterations) {
            count in
            for _ in 0..<count {
                let restored = try DownloadTaskPersistence(
                    sessionIdentifier: "bench.restore",
                    baseDirectoryURL: directory
                )
                _ = await restored.allRecords()
            }
        }
    }

    private static func benchmarkReconnectDecision(iterations: Int) async throws -> BenchmarkResult {
        try await measure(name: "websocket-reconnect-decision", group: "websocket", iterations: iterations) { count in
            let runtimeRegistry = WebSocketRuntimeRegistry()
            let coordinator = WebSocketReconnectCoordinator(
                configuration: .advanced(
                    reconnect: WebSocketReconnectPack(
                        delay: 0,
                        maxAttempts: max(count, 8)
                    )
                ),
                runtimeRegistry: runtimeRegistry
            )

            for index in 0..<count {
                let task = WebSocketTask(url: URL(string: "wss://example.com/socket")!, id: "bench-\(index)")
                _ = await coordinator.reconnectAction(
                    task: task,
                    closeDisposition: .handshakeServerUnavailable(503),
                    previousState: .connecting
                )
            }
        }
    }

    /// Measures the cost of the package-internal close-code classifier,
    /// which runs on every disconnect. Exercises the three branches
    /// (normal / retryable / terminal) so any one of them regressing shows
    /// up here.
    private static func benchmarkCloseDispositionClassify(iterations: Int) async throws -> BenchmarkResult {
        try await measure(name: "websocket-close-disposition-classify", group: "websocket", iterations: iterations) {
            count in
            let codes: [WebSocketCloseCode] = [
                .normalClosure,
                .serviceRestart,
                .tryAgainLater,
                .policyViolation,
                .custom(4001),
            ]
            for index in 0..<count {
                let code = codes[index % codes.count]
                _ = WebSocketCloseDisposition.classifyPeerClose(code, reason: nil)
            }
        }
    }

    /// Measures `WebSocketPingContext` construction throughput, including the
    /// `ContinuousClock.now` read. It does not count heap allocations.
    /// Heartbeat loops emit this on every cycle, so it is a natural
    /// regression-guard target.
    private static func benchmarkPingContextCreation(iterations: Int) async throws -> BenchmarkResult {
        try await measure(name: "websocket-ping-context-create", group: "websocket", iterations: iterations) { count in
            var attempt = 0
            for _ in 0..<count {
                attempt &+= 1
                let context = WebSocketPingContext(
                    attemptNumber: attempt,
                    dispatchedAt: .now
                )
                _ = context.attemptNumber
            }
        }
    }

    private static func benchmarkWebSocketSendQueue(iterations: Int) async throws -> BenchmarkResult {
        try await measure(name: "websocket-send-queue-reserve", group: "websocket", iterations: iterations) { count in
            let task = WebSocketTask(url: URL(string: "wss://example.com/socket")!, id: "bench-send-queue")
            for _ in 0..<count {
                if await task.tryReserveSendSlot(limit: 1) {
                    await task.releaseSendSlot()
                }
            }
        }
    }

    private static func benchmarkWebSocketLifecycleTransitionTable(iterations: Int) async throws -> BenchmarkResult {
        try await measure(name: "websocket-lifecycle-transition-table", group: "websocket", iterations: iterations) {
            count in
            let states: [WebSocketState] = [
                .idle,
                .connecting,
                .connected,
                .disconnecting,
                .disconnected,
                .reconnecting,
                .failed,
            ]
            for index in 0..<count {
                let current = states[index % states.count]
                let next = states[(index + 1) % states.count]
                _ = current.canTransition(to: next)
                _ = current.isTerminal
            }
        }
    }

    /// Measures end-to-end throughput of `DefaultNetworkClient.request(_:)`
    /// using an in-memory URL session that returns a fixed JSON payload.
    /// Captures the dispatch + retry-coordinator + event-hub + decode path
    /// without any network or kernel I/O, so regressions in the actor /
    /// class isolation model surface here before they show up in production.
    private static func benchmarkRequestPipeline(iterations: Int) async throws -> BenchmarkResult {
        try await measure(name: "request-pipeline", group: "client", iterations: iterations) { count in
            let client = DefaultNetworkClient(
                configuration: NetworkConfiguration(
                    baseURL: URL(string: "https://benchmark.invalid")!,
                    responseBodyBufferingPolicy: inMemorySessionBufferingPolicy
                ),
                session: InstantMockSession.shared
            )
            for _ in 0..<count {
                _ = try await client.request(BenchmarkUserRequest())
            }
        }
    }

    /// End-to-end streaming collection: one 1 MiB response per operation
    /// through the default `.streaming` buffering policy and the
    /// chunk-granular transport bridge.
    private static func benchmarkStreamingCollect(iterations: Int) async throws -> BenchmarkResult {
        let payloadBytes = 1 * 1024 * 1024
        StreamingCollectURLProtocol.payload = Data(repeating: 0xAB, count: payloadBytes)
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [StreamingCollectURLProtocol.self]
        let session = URLSession(configuration: sessionConfiguration)
        let client = DefaultNetworkClient(
            configuration: NetworkConfiguration(
                baseURL: URL(string: "https://benchmark.invalid")!,
                responseBodyBufferingPolicy: .streaming(maxBytes: Int64(payloadBytes) * 2)
            ),
            session: session
        )
        return try await measure(name: "streaming-collect-1mib", group: "client", iterations: iterations) { count in
            for _ in 0..<count {
                let blob = try await client.request(BenchmarkStreamingBlobRequest())
                precondition(blob.count == payloadBytes)
            }
        }
    }

    private static func benchmarkRequestCoalescing(iterations: Int) async throws -> BenchmarkResult {
        try await measure(name: "request-coalescing-shared-get", group: "client", iterations: iterations) { count in
            let client = DefaultNetworkClient(
                configuration: NetworkConfiguration.advanced(
                    baseURL: URL(string: "https://benchmark.invalid")!,
                    resilience: ResiliencePack(
                        coalescing: .getOnly,
                        bodyBuffering: inMemorySessionBufferingPolicy
                    )
                ),
                session: DelayedMockSession(delayNanoseconds: 100_000)
            )
            let parallelism = 20
            let batches = max(1, count / parallelism)
            for _ in 0..<batches {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for _ in 0..<parallelism {
                        group.addTask {
                            _ = try await client.request(BenchmarkUserRequest())
                        }
                    }
                    try await group.waitForAll()
                }
            }
        }
    }

    private static func benchmarkConcurrentClientThroughput(iterations: Int) async throws -> BenchmarkResult {
        try await measure(name: "concurrent-50-requests", group: "client", iterations: iterations) { count in
            let session = InstantMockSession.shared
            let client = DefaultNetworkClient(
                configuration: NetworkConfiguration(
                    baseURL: URL(string: "https://benchmark.invalid")!,
                    responseBodyBufferingPolicy: inMemorySessionBufferingPolicy
                ),
                session: session
            )
            let parallelism = 50
            let batches = max(1, count / parallelism)
            for _ in 0..<batches {
                await withTaskGroup(of: Void.self) { group in
                    for _ in 0..<parallelism {
                        group.addTask {
                            _ = try? await client.request(BenchmarkUserRequest())
                        }
                    }
                }
            }
        }
    }

    private static func benchmarkResponseCacheLookup(iterations: Int) async throws -> BenchmarkResult {
        try await measure(name: "response-cache-lookup", group: "cache", iterations: iterations) { count in
            let cache = InMemoryResponseCache(maxBytes: 1_024 * 1_024)
            let key = ResponseCacheKey(method: "GET", url: "https://benchmark.invalid/users/1")
            let cached = CachedResponse(
                data: Data(#"{"id":1,"name":"benchmark"}"#.utf8),
                headers: ["Content-Type": "application/json"]
            )
            await cache.set(key, cached)
            for _ in 0..<count {
                _ = await cache.get(key)
            }
        }
    }

    /// Measures the per-link cost of the `DecodingInterceptor` chain.
    ///
    /// The benchmark runs the full request pipeline against an in-memory URL
    /// session that returns a fixed JSON payload, with `depth` passive
    /// interceptors installed (identity `willDecode` / `didDecode`). The
    /// per-iteration delta between depths captures the combined construction,
    /// iteration, and async-dispatch cost of adding a chain link. It does not
    /// isolate or count allocations. Used as a baseline so future regressions
    /// in the dispatch/iteration shape surface here before they reach
    /// production.
    private static func benchmarkDecodingInterceptorChain(
        depth: Int,
        iterations: Int,
        name: String
    ) async throws -> BenchmarkResult {
        try await measure(name: name, group: "client", iterations: iterations) { count in
            let interceptors: [any DecodingInterceptor] =
                Array(repeating: PassiveDecodingInterceptor(), count: depth)
            let client = DefaultNetworkClient(
                configuration: NetworkConfiguration.advanced(
                    baseURL: URL(string: "https://benchmark.invalid")!,
                    resilience: ResiliencePack(
                        bodyBuffering: inMemorySessionBufferingPolicy
                    ),
                    auth: AuthPack(additionalDecodingInterceptors: interceptors)
                ),
                session: InstantMockSession.shared
            )
            for _ in 0..<count {
                _ = try await client.request(BenchmarkUserRequest())
            }
        }
    }

    private static func benchmarkResponseCacheRevalidation(iterations: Int) async throws -> BenchmarkResult {
        try await measure(name: "response-cache-revalidation", group: "cache", iterations: iterations) { count in
            let request = URLRequest(url: URL(string: "https://benchmark.invalid/users/1")!)
            let policy = ResponseCachePolicy.cacheFirst(maxAge: .seconds(60))
            let cached = CachedResponse(
                data: Data(#"{"id":1,"name":"benchmark"}"#.utf8),
                headers: ["ETag": #""bench-etag""#, "Content-Type": "application/json"],
                storedAt: Date(timeIntervalSince1970: 0)
            )
            for _ in 0..<count {
                _ = policy.prepare(cached: cached)
                _ = cachedResponseMatchesVary(cached, request: request)
            }
        }
    }

    private static func printBaselineDiff(
        results: [BenchmarkResult],
        options: BenchmarkOptions
    ) throws -> BenchmarkBaselineSummary? {
        // Validate the current run's identifiers regardless of whether a
        // baseline is present so duplicate `group/name` pairs are caught even
        // when `--enforce-baseline` is off and the baseline cannot be loaded.
        let currentMap = try makeBenchmarkMap(from: results)
        let baselineURL = URL(fileURLWithPath: options.baselinePath)

        guard FileManager.default.fileExists(atPath: baselineURL.path) else {
            if options.enforceBaseline {
                throw NSError(
                    domain: "InnoNetworkBenchmarks",
                    code: 8,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "No baseline loaded from \(options.baselinePath) (file not found)"
                    ]
                )
            }
            print("No baseline loaded from \(options.baselinePath) (file not found)")
            return nil
        }

        let data: Data
        do {
            data = try Data(contentsOf: baselineURL)
        } catch {
            if options.enforceBaseline {
                throw NSError(
                    domain: "InnoNetworkBenchmarks",
                    code: 9,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "No baseline loaded from \(options.baselinePath) "
                            + "(read failed: \(error.localizedDescription))"
                    ]
                )
            }
            print("No baseline loaded from \(options.baselinePath) (read failed: \(error.localizedDescription))")
            return nil
        }

        let baseline: BenchmarkReport
        do {
            baseline = try JSONDecoder().decode(BenchmarkReport.self, from: data)
        } catch {
            if options.enforceBaseline {
                throw NSError(
                    domain: "InnoNetworkBenchmarks",
                    code: 10,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "No baseline loaded from \(options.baselinePath) "
                            + "(schema mismatch: \(error.localizedDescription))"
                    ]
                )
            }
            print("No baseline loaded from \(options.baselinePath) (schema mismatch: \(error.localizedDescription))")
            return nil
        }

        let baselineMap: [BenchmarkIdentifier: BenchmarkResult]
        do {
            baselineMap = try makeBenchmarkMap(from: baseline.results)
        } catch {
            if options.enforceBaseline {
                throw error
            }
            print("No baseline loaded from \(options.baselinePath) (\(error.localizedDescription))")
            return nil
        }

        print("Baseline diff:")
        let guardedIdentifiers: Set<BenchmarkIdentifier>
        if options.enforceBaseline {
            guardedIdentifiers =
                options.guardBenchmarks.isEmpty
                ? Set(currentMap.keys)
                : options.guardBenchmarks
        } else {
            guardedIdentifiers = options.guardBenchmarks
        }
        var comparisons: [BaselineComparison] = []
        var deltas: [BenchmarkBaselineDelta] = []
        for result in results {
            let identifier = BenchmarkIdentifier(group: result.group, name: result.name)
            guard let baseline = baselineMap[identifier] else {
                if options.enforceBaseline, guardedIdentifiers.contains(identifier) {
                    throw NSError(
                        domain: "InnoNetworkBenchmarks",
                        code: 11,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Missing baseline entry for guarded benchmark \(identifier.displayName)."
                        ]
                    )
                }
                print("- \(result.group)/\(result.name): no baseline entry")
                continue
            }
            let delta =
                ((result.operationsPerSecond - baseline.operationsPerSecond)
                    / max(baseline.operationsPerSecond, 0.000_001)) * 100.0
            let isGuarded = guardedIdentifiers.contains(identifier)
            let threshold = isGuarded ? options.guardThreshold(for: identifier) : nil
            let guardLabel: String
            if let threshold {
                guardLabel = " [guard <= \(String(format: "%.2f", threshold))%]"
            } else {
                guardLabel = isGuarded ? " [guard]" : ""
            }
            print("- \(identifier.displayName): \(String(format: "%+.2f", delta))% vs baseline\(guardLabel)")
            comparisons.append(
                BaselineComparison(
                    identifier: identifier,
                    deltaPercent: delta,
                    isGuarded: isGuarded,
                    maxRegressionPercent: threshold
                )
            )
            deltas.append(
                BenchmarkBaselineDelta(
                    group: identifier.group,
                    name: identifier.name,
                    baselineOperationsPerSecond: baseline.operationsPerSecond,
                    currentOperationsPerSecond: result.operationsPerSecond,
                    deltaPercent: delta,
                    isGuarded: isGuarded,
                    maxRegressionPercent: threshold
                )
            )
        }

        let missingGuardedBenchmarks = guardedIdentifiers.subtracting(Set(comparisons.map(\.identifier))).filter {
            currentMap[$0] == nil || baselineMap[$0] == nil
        }
        if options.enforceBaseline, !missingGuardedBenchmarks.isEmpty {
            let missingNames =
                missingGuardedBenchmarks
                .map(\.displayName)
                .sorted()
                .joined(separator: ", ")
            throw NSError(
                domain: "InnoNetworkBenchmarks",
                code: 12,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Guarded benchmark missing from current run or baseline: \(missingNames)"
                ]
            )
        }

        let failures: [BenchmarkGuardFailure]
        if options.enforceBaseline {
            failures = comparisons.compactMap { comparison -> BenchmarkGuardFailure? in
                guard comparison.isGuarded else { return nil }
                guard comparison.deltaPercent < 0 else { return nil }
                let regression = abs(comparison.deltaPercent)
                let threshold = comparison.maxRegressionPercent ?? options.maxRegressionPercent
                guard regression > threshold else { return nil }
                return BenchmarkGuardFailure(
                    identifier: comparison.identifier,
                    deltaPercent: comparison.deltaPercent,
                    maxRegressionPercent: threshold,
                    regressionReason: options.regressionReason
                )
            }
        } else {
            failures = []
        }

        if !failures.isEmpty {
            print("Baseline guard failures:")
            for failure in failures {
                print(
                    "- \(failure.identifier.displayName): "
                        + "\(String(format: "%+.2f", failure.deltaPercent))% vs baseline "
                        + "(limit \(String(format: "%.2f", failure.maxRegressionPercent))%)"
                )
            }
        }

        return BenchmarkBaselineSummary(
            baselinePath: options.baselinePath,
            enforceBaseline: options.enforceBaseline,
            maxRegressionPercent: options.maxRegressionPercent,
            guardThresholds: options.guardThresholds
                .map {
                    BenchmarkGuardThreshold(
                        identifier: $0.key,
                        maxRegressionPercent: $0.value
                    )
                }
                .sorted { lhs, rhs in
                    lhs.identifier.displayName < rhs.identifier.displayName
                },
            regressionReason: options.regressionReason,
            deltas: deltas,
            guardFailures: failures
        )
    }

    private static func makeBenchmarkMap(
        from results: [BenchmarkResult]
    ) throws -> [BenchmarkIdentifier: BenchmarkResult] {
        var map: [BenchmarkIdentifier: BenchmarkResult] = [:]
        for result in results {
            let identifier = BenchmarkIdentifier(group: result.group, name: result.name)
            guard map.updateValue(result, forKey: identifier) == nil else {
                throw NSError(
                    domain: "InnoNetworkBenchmarks",
                    code: 1,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Duplicate benchmark identifier found for \(result.group)/\(result.name). "
                            + "Benchmark names must be unique within a group."
                    ]
                )
            }
        }
        return map
    }

    private static func makeTemporaryDirectory(prefix: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("InnoNetworkBenchmarks-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

do {
    try await InnoNetworkBenchmarks.runMain()
} catch {
    fputs("InnoNetworkBenchmarks failed: \(error.localizedDescription)\n", stderr)
    exit(EXIT_FAILURE)
}

private struct SmallPayload: Encodable, Sendable {
    let userID: Int
    let includeDrafts: Bool
    let tags: [String]

    static let sample = SmallPayload(
        userID: 42,
        includeDrafts: true,
        tags: ["swift", "network", "benchmark"]
    )
}

private struct BenchmarkUser: Codable, Sendable {
    let id: Int
    let name: String
}

/// Identity decoding interceptor used to populate the chain-depth benchmark.
/// Both hooks return their input unchanged; the cost surfaced by repeated
/// depths is the per-link dispatch and iteration overhead.
private struct PassiveDecodingInterceptor: DecodingInterceptor {
    func willDecode(data: Data, response: Response) async throws -> Data { data }
    func didDecode<APIResponse>(
        _ value: APIResponse,
        response: Response
    ) async throws -> APIResponse where APIResponse: Sendable {
        value
    }
}

private struct BenchmarkStreamingBlobRequest: APIDefinition {
    typealias Parameter = EmptyParameter
    typealias APIResponse = Data

    var method: HTTPMethod { .get }
    var path: String { "/blob" }
    var sessionAuthentication: SessionAuthentication { .anonymous }
    var transport: TransportPolicy<Data> {
        .custom(encoding: .none) { data, _ in data }
    }
}

/// Serves a fixed payload in 64 KiB chunks so the streaming-collect
/// benchmark exercises the same wire-delivery shape as a real transport.
private final class StreamingCollectURLProtocol: URLProtocol {
    nonisolated(unsafe) static var payload = Data()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "\(Self.payload.count)"]
            )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        var offset = 0
        let stride = 64 * 1024
        while offset < Self.payload.count {
            let end = Swift.min(offset + stride, Self.payload.count)
            client?.urlProtocol(self, didLoad: Self.payload.subdata(in: offset..<end))
            offset = end
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private struct BenchmarkUserRequest: APIDefinition {
    typealias Parameter = EmptyParameter
    typealias APIResponse = BenchmarkUser

    var method: HTTPMethod { .get }
    var path: String { "/users/1" }
    var sessionAuthentication: SessionAuthentication { .anonymous }
}

/// `URLSessionProtocol` stub that returns a fixed JSON payload immediately,
/// without any kernel I/O. Used by the throughput benchmark to isolate the
/// dispatch / retry / event-hub / decode path from actual networking.
private final class InstantMockSession: URLSessionProtocol, @unchecked Sendable {
    static let shared = InstantMockSession()

    private let payload: Data
    private let response: HTTPURLResponse

    init() {
        self.payload = Data(#"{"id":1,"name":"benchmark"}"#.utf8)
        self.response = HTTPURLResponse(
            url: URL(string: "https://benchmark.invalid/users/1")!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        (payload, response)
    }
}

private final class DelayedMockSession: URLSessionProtocol, @unchecked Sendable {
    private let delayNanoseconds: UInt64
    private let payload = Data(#"{"id":1,"name":"benchmark"}"#.utf8)
    private let response = HTTPURLResponse(
        url: URL(string: "https://benchmark.invalid/users/1")!,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
    )!

    init(delayNanoseconds: UInt64) {
        self.delayNanoseconds = delayNanoseconds
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        _ = request
        if delayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: delayNanoseconds)
        }
        return (payload, response)
    }
}

private struct LargePayload: Encodable, Sendable {
    struct Filter: Encodable, Sendable {
        let minAge: Int
        let maxAge: Int
        let regionCode: String
    }

    let userID: Int
    let includeDrafts: Bool
    let createdAt: Date
    let tags: [String]
    let filters: [Filter]

    static let sample = LargePayload(
        userID: 42,
        includeDrafts: true,
        createdAt: .now,
        tags: (0..<12).map { "tag-\($0)" },
        filters: (0..<12).map {
            Filter(minAge: $0, maxAge: $0 + 10, regionCode: "region-\($0)")
        }
    )
}
