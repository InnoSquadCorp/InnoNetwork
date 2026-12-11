import Darwin
import Foundation
import Testing
import os

@testable import InnoNetwork
@testable import InnoNetworkDownload

/// A compaction rewrites the checkpoint, which holds every live record and its
/// resume data. Right after a checkpoint the log is short, so one removal
/// makes up half of it; a tombstone ratio applied there rewrote the whole
/// checkpoint once per removal.
@Suite("Download persistence compaction triggers")
struct DownloadPersistenceCompactionTriggerTests {

    @Test("The tombstone ratio forces no checkpoint until the log holds a quarter of maxEvents")
    func tombstoneRatioWaitsForMinimumLogLength() {
        let policy = DownloadConfiguration.PersistenceCompactionPolicy.default
        #expect(AppendLogDownloadTaskStore.minimumEventsForTombstoneRatio(policy) == 250)

        // One removal right after a checkpoint, and a short log of nothing
        // but removals.
        #expect(Self.shouldCompact(events: 2, tombstones: 1, policy: policy) == false)
        #expect(Self.shouldCompact(events: 249, tombstones: 249, policy: policy) == false)
        // From the minimum length on, the ratio decides.
        #expect(Self.shouldCompact(events: 250, tombstones: 63, policy: policy))
        #expect(Self.shouldCompact(events: 250, tombstones: 62, policy: policy) == false)
        #expect(Self.shouldCompact(events: 999, tombstones: 250, policy: policy))
        // The event and size limits still apply whatever the log holds.
        #expect(Self.shouldCompact(events: 1_000, tombstones: 0, policy: policy))
        #expect(Self.shouldCompact(events: 1, tombstones: 0, logSize: 1_048_576, policy: policy))
        #expect(Self.shouldCompact(events: 0, tombstones: 0, policy: policy) == false)
    }

    @Test("A small event budget applies the tombstone ratio from the first event")
    func smallEventBudgetKeepsRatioFromFirstEvent() {
        let policy = DownloadConfiguration.PersistenceCompactionPolicy(
            maxEvents: 7,
            maxLogBytes: .max,
            tombstoneRatio: 0.5
        )
        #expect(AppendLogDownloadTaskStore.minimumEventsForTombstoneRatio(policy) == 1)
        #expect(Self.shouldCompact(events: 1, tombstones: 1, policy: policy))
        #expect(Self.shouldCompact(events: 2, tombstones: 1, policy: policy))
        #expect(Self.shouldCompact(events: 3, tombstones: 1, policy: policy) == false)
    }

    @Test("Sealing and pruning rows one at a time does not rewrite the checkpoint for each row")
    func sealAndPruneRunKeepsCheckpoint() async throws {
        let fixture = CompactionTriggerFixture(label: "seal-prune")
        defer { fixture.cleanup() }
        try await fixture.seedCompacted(pausedCount: 10, activeCount: 50)

        let counter = CheckpointWriteCounter()
        let persistence = try fixture.makePersistence(operations: counter.operations)
        // What launch restoration does for each download whose system task
        // is gone. Each pair logs an upsert and a removal; the 100 events
        // stay below the 250 the default policy needs for its ratio.
        for index in 0..<50 {
            try await persistence.markTerminal(id: fixture.activeID(index))
            try await persistence.remove(id: fixture.activeID(index))
        }

        #expect(counter.checkpointWrites == 0)
        try await fixture.expectOnlyPausedRows(in: persistence, pausedCount: 10)
        try await fixture.expectOnlyPausedRows(in: fixture.makePersistence(), pausedCount: 10)
    }

    @Test("A log that is mostly removals still compacts once it reaches the minimum length")
    func removalHeavyLogCompactsAtMinimumLength() async throws {
        let fixture = CompactionTriggerFixture(label: "removal-heavy")
        defer { fixture.cleanup() }
        try await fixture.seedCompacted(pausedCount: 2, activeCount: 0)

        let counter = CheckpointWriteCounter()
        let persistence = try fixture.makePersistence(operations: counter.operations)
        // 125 upsert and removal pairs: the 250th event is a removal, and
        // half of the log is removals.
        for index in 0..<125 {
            try await persistence.upsert(
                id: fixture.activeID(index),
                url: fixture.activeURL(index),
                destinationURL: fixture.destination(fixture.activeID(index))
            )
            #expect(counter.checkpointWrites == 0)
            try await persistence.remove(id: fixture.activeID(index))
        }

        #expect(counter.checkpointWrites == 1)
        #expect(try fixture.logByteCount() == 0)
        try await fixture.expectOnlyPausedRows(in: fixture.makePersistence(), pausedCount: 2)
    }

    @Test("Launch restoration does not rewrite the checkpoint for each download whose system task is gone")
    func restorationKeepsCheckpointWhilePruningMissingTasks() async throws {
        let fixture = CompactionTriggerFixture(label: "restore")
        defer { fixture.cleanup() }
        let missingCount = 30
        let pausedCount = 10
        try await fixture.seedCompacted(pausedCount: pausedCount, activeCount: missingCount)

        let counter = CheckpointWriteCounter()
        let persistence = try fixture.makePersistence(operations: counter.operations)
        let wiring = try RestoringManagerWiring(fixture: fixture, persistence: persistence)
        #expect(await wiring.manager.waitForRestoration())

        // Restoration seals and prunes each missing task with its own pair of
        // writes. Before the minimum log length, every pair after the first
        // compaction rewrote the checkpoint.
        #expect(counter.checkpointWrites <= 1)
        for index in 0..<missingCount {
            let id = fixture.activeID(index)
            let task = try #require(await wiring.manager.task(withId: id))
            #expect(await task.state == .failed)
            guard case .restorationMissingSystemTask? = await task.error else {
                Issue.record("Expected a missing-system-task failure for \(id)")
                continue
            }
        }
        for index in 0..<pausedCount {
            let task = try #require(await wiring.manager.task(withId: fixture.pausedID(index)))
            #expect(await task.state == .paused)
        }
        try await fixture.expectOnlyPausedRows(in: persistence, pausedCount: pausedCount)
        try await fixture.expectOnlyPausedRows(in: fixture.makePersistence(), pausedCount: pausedCount)

        await wiring.manager.shutdown()
    }

    private static func shouldCompact(
        events: Int,
        tombstones: Int,
        logSize: UInt64 = 0,
        policy: DownloadConfiguration.PersistenceCompactionPolicy
    ) -> Bool {
        AppendLogDownloadTaskStore.shouldCompact(
            state: AppendLogDownloadTaskStore.StoreState(
                records: [:],
                urlToID: [:],
                nextSequence: Int64(events),
                logEventCount: events,
                tombstoneCount: tombstones,
                logSize: logSize
            ),
            policy: policy
        )
    }
}


/// A session directory whose rows sit in the checkpoint with an empty log,
/// as a compaction leaves them.
private struct CompactionTriggerFixture {
    let baseDirectory: URL
    let sessionIdentifier: String

    init(label: String) {
        let token = UUID().uuidString
        self.baseDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "inno-compaction-trigger-\(label)-\(token)",
            isDirectory: true
        )
        self.sessionIdentifier = "test.download.compaction-trigger.\(label).\(token)"
    }

    func pausedID(_ index: Int) -> String { "paused-\(index)" }
    func activeID(_ index: Int) -> String { "active-\(index)" }

    func pausedURL(_ index: Int) -> URL {
        URL(string: "https://example.invalid/paused/\(index).bin")!
    }

    func activeURL(_ index: Int) -> URL {
        URL(string: "https://example.invalid/active/\(index).bin")!
    }

    func destination(_ id: String) -> URL {
        baseDirectory.appendingPathComponent("\(id).bin", isDirectory: false)
    }

    func resumeData(_ index: Int) -> Data {
        Data((0..<1_024).map { UInt8(truncatingIfNeeded: $0 &+ index) })
    }

    /// Persists paused rows with resume data and active rows under a policy
    /// that compacts every write, so the log is empty afterwards.
    func seedCompacted(pausedCount: Int, activeCount: Int) async throws {
        let seed = try makePersistence(
            policy: .init(maxEvents: 1, maxLogBytes: .max, tombstoneRatio: 1)
        )
        for index in 0..<pausedCount {
            try await seed.upsert(
                id: pausedID(index),
                url: pausedURL(index),
                destinationURL: destination(pausedID(index))
            )
            try await seed.updateResumeData(
                id: pausedID(index),
                resumeData: resumeData(index),
                lifecycle: .paused
            )
        }
        for index in 0..<activeCount {
            try await seed.upsert(
                id: activeID(index),
                url: activeURL(index),
                destinationURL: destination(activeID(index))
            )
        }
        #expect(try logByteCount() == 0)
    }

    func makePersistence(
        operations: AppendLogDownloadTaskStore.FileOperations = .live,
        policy: DownloadConfiguration.PersistenceCompactionPolicy = .default
    ) throws -> DownloadTaskPersistence {
        try DownloadTaskPersistence(
            sessionIdentifier: sessionIdentifier,
            baseDirectoryURL: baseDirectory,
            compactionPolicy: policy,
            fileOperations: operations
        )
    }

    func expectOnlyPausedRows(in persistence: DownloadTaskPersistence, pausedCount: Int) async throws {
        let records = await persistence.allRecords()
        #expect(records.count == pausedCount)
        for index in 0..<pausedCount {
            let record = try #require(await persistence.record(forID: pausedID(index)))
            #expect(record.lifecycle == .paused)
            #expect(record.resumeData == resumeData(index))
        }
    }

    func logByteCount() throws -> Int {
        let logURL =
            baseDirectory
            .appendingPathComponent("InnoNetworkDownload", isDirectory: true)
            .appendingPathComponent(
                DownloadSessionStorageKey.component(for: sessionIdentifier),
                isDirectory: true
            )
            .appendingPathComponent(AppendLogDownloadTaskStore.logName, isDirectory: false)
        let attributes = try FileManager.default.attributesOfItem(atPath: logURL.path)
        return (attributes[.size] as? NSNumber)?.intValue ?? -1
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: baseDirectory)
    }
}


/// Counts the renames that install a new checkpoint.
private final class CheckpointWriteCounter: Sendable {
    private let count = OSAllocatedUnfairLock(initialState: 0)

    var checkpointWrites: Int {
        count.withLock { $0 }
    }

    var operations: AppendLogDownloadTaskStore.FileOperations {
        AppendLogDownloadTaskStore.FileOperations(
            renameEntry: { [count] descriptor, oldName, newName in
                if newName == AppendLogDownloadTaskStore.checkpointName {
                    count.withLock { $0 += 1 }
                }
                return oldName.withCString { oldPointer in
                    newName.withCString { newPointer in
                        Darwin.renameat(descriptor, oldPointer, descriptor, newPointer)
                    }
                }
            }
        )
    }
}


/// A relaunched manager on the fixture's append-log store whose session has
/// no download tasks left, so every active row is missing its system task.
private struct RestoringManagerWiring {
    let manager: DownloadManager

    init(fixture: CompactionTriggerFixture, persistence: DownloadTaskPersistence) throws {
        let configuration = DownloadConfiguration(
            maxRetryCount: 0,
            maxTotalRetries: 0,
            sessionIdentifier: fixture.sessionIdentifier,
            networkMonitor: nil,
            persistenceBaseDirectoryURL: fixture.baseDirectory
        )
        let session = StubDownloadURLSession()
        let stager = DownloadCompletionStager(
            directoryURL: DownloadCompletionStager.directoryURL(for: configuration)
        )
        let callbacks = DownloadSessionDelegateCallbacks()
        let backgroundCompletionStore = BackgroundCompletionStore()
        let delegate = DownloadSessionDelegate(
            callbacks: callbacks,
            backgroundCompletionStore: backgroundCompletionStore,
            completionStager: stager,
            completionAdmissionGate: DownloadCompletionAdmissionGate(),
            allowsInsecureHTTP: false,
            acceptableStatusCodes: configuration.acceptableStatusCodes
        )
        session.setInvalidationHandler {
            callbacks.handleInvalidation(nil)
        }
        self.manager = try DownloadManager(
            configuration: configuration,
            persistence: persistence,
            urlSession: session,
            delegate: delegate,
            callbacks: callbacks,
            backgroundCompletionStore: backgroundCompletionStore,
            completionStager: stager
        )
    }
}
