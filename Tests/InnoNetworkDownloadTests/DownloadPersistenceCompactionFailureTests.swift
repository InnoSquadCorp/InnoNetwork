import Darwin
import Foundation
import Testing
import os

@testable import InnoNetwork
@testable import InnoNetworkDownload

/// A mutation is durable once its events are appended to the log. A
/// compaction that runs after the append and fails must leave the mutation
/// successful and be retried by a later write.
@Suite("Download persistence compaction failure")
struct DownloadPersistenceCompactionFailureTests {
    @Test("A finished commit stays successful when its compaction cannot write the checkpoint")
    func finishCommitSurvivesCheckpointFailure() async throws {
        let fixture = CompactionFailureFixture(label: "checkpoint")
        defer { fixture.cleanup() }
        let failure = CompactionRenameFailure(
            target: AppendLogDownloadTaskStore.checkpointName,
            replacesBeforeFailing: false,
            code: ENOSPC
        )
        let persistence = try fixture.makePersistence(operations: failure.operations)
        try await fixture.beginCommit(on: persistence)

        // The third event reaches `maxEvents`, so the commit's own write
        // starts a compaction whose checkpoint does not fit on the volume.
        failure.arm()
        #expect(try await persistence.finishCommit(id: fixture.id, metadata: fixture.metadata))

        #expect(failure.injectedCount == 1)
        try await fixture.expectFinished(in: persistence)
        try await fixture.expectFinished(in: fixture.makePersistence())
        #expect(fixture.checkpointExists() == false)
        #expect(try fixture.logByteCount() > 0)

        // The next write compacts.
        #expect(
            try await persistence.acknowledgeCommitOutcome(
                id: fixture.id,
                metadata: fixture.metadata,
                outcome: .finished
            )
        )
        #expect(fixture.checkpointExists())
        #expect(try fixture.logByteCount() == 0)
        #expect(try await fixture.makePersistence().record(forID: fixture.id) == nil)
    }

    @Test("A mutation stays successful when the log reset after a written checkpoint fails")
    func mutationSurvivesLogResetFailure() async throws {
        let fixture = CompactionFailureFixture(label: "log-reset")
        defer { fixture.cleanup() }
        let failure = CompactionRenameFailure(
            target: AppendLogDownloadTaskStore.logName,
            replacesBeforeFailing: false,
            code: ENOSPC
        )
        let persistence = try fixture.makePersistence(operations: failure.operations)
        try await fixture.beginCommit(on: persistence)

        failure.arm()
        #expect(try await persistence.finishCommit(id: fixture.id, metadata: fixture.metadata))

        #expect(failure.injectedCount == 1)
        // The new checkpoint and the untouched log replay to the same state.
        #expect(fixture.checkpointExists())
        #expect(try fixture.logByteCount() > 0)
        try await fixture.expectFinished(in: persistence)
        try await fixture.expectFinished(in: fixture.makePersistence())

        try await persistence.upsert(
            id: "follow-up",
            url: fixture.url,
            destinationURL: fixture.destinationURL
        )
        #expect(try fixture.logByteCount() == 0)
        let reader = try fixture.makePersistence()
        try await fixture.expectFinished(in: reader)
        #expect(await reader.record(forID: "follow-up")?.lifecycle == .active)
    }

    @Test("A mutation stays successful when the checkpoint is replaced and its write still reports a failure")
    func mutationSurvivesFailureAfterCheckpointReplacement() async throws {
        let fixture = CompactionFailureFixture(label: "checkpoint-after-rename")
        defer { fixture.cleanup() }
        let failure = CompactionRenameFailure(
            target: AppendLogDownloadTaskStore.checkpointName,
            replacesBeforeFailing: true,
            code: EIO
        )
        let persistence = try fixture.makePersistence(operations: failure.operations)
        try await fixture.beginCommit(on: persistence)

        failure.arm()
        #expect(try await persistence.finishCommit(id: fixture.id, metadata: fixture.metadata))

        #expect(failure.injectedCount == 1)
        #expect(fixture.checkpointExists())
        try await fixture.expectFinished(in: persistence)
        try await fixture.expectFinished(in: fixture.makePersistence())

        try await persistence.upsert(
            id: "follow-up",
            url: fixture.url,
            destinationURL: fixture.destinationURL
        )
        #expect(try fixture.logByteCount() == 0)
        let reader = try fixture.makePersistence()
        try await fixture.expectFinished(in: reader)
        #expect(await reader.record(forID: "follow-up")?.lifecycle == .active)
    }

    @Test("A download completes when the compaction started by its finishing write fails")
    func downloadCompletesWhenFinishingCompactionFails() async throws {
        let fixture = CompactionFailureFixture(label: "download")
        defer { fixture.cleanup() }
        let failure = CompactionRenameFailure(
            target: AppendLogDownloadTaskStore.checkpointName,
            replacesBeforeFailing: false,
            code: ENOSPC
        )
        // Every write compacts, so the start, the commit's begin, and its
        // finish each write a checkpoint.
        let persistence = try fixture.makePersistence(operations: failure.operations, maxEvents: 1)
        let wiring = try CompactionFailureManagerWiring(fixture: fixture, persistence: persistence)
        let task = await wiring.manager.download(url: fixture.url, to: fixture.destinationURL)
        let identifier = try #require(
            await waitForRuntimeTaskIdentifier(manager: wiring.manager, task: task, timeout: 5.0)
        )
        #expect(await waitForTaskState(task, timeout: 5.0) { $0 == .downloading })

        // The commit's begin compacts normally; the finishing write's
        // compaction fails.
        failure.arm(skipping: 1)
        try wiring.finishTransfer(of: task, identifier: identifier, payload: fixture.payload)

        #expect(await waitForTaskState(task, timeout: 5.0) { $0.isTerminal })
        #expect(await task.state == .completed)
        #expect(failure.injectedCount == 1)
        #expect(try Data(contentsOf: fixture.destinationURL) == fixture.payload)
        await wiring.manager.shutdown()
        #expect(try await fixture.makePersistence().record(forID: task.id) == nil)
    }
}


private struct CompactionFailureFixture {
    let baseDirectory: URL
    let sessionIdentifier: String
    let id: String
    let url: URL
    let destinationURL: URL
    let payload: Data
    let metadata: DownloadTaskPersistence.CommitMetadata

    init(label: String) {
        let token = UUID().uuidString
        let baseDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "inno-compaction-failure-\(label)-\(token)",
            isDirectory: true
        )
        let url = URL(string: "https://example.invalid/compaction-\(label).bin")!
        let destinationURL = baseDirectory.appendingPathComponent("\(label).bin", isDirectory: false)
        self.baseDirectory = baseDirectory
        self.sessionIdentifier = "test.download.compaction.\(label).\(token)"
        self.id = "compaction-\(label)-\(token)"
        self.url = url
        self.destinationURL = destinationURL
        self.payload = Data("payload-of-\(label)".utf8)
        self.metadata = DownloadTaskPersistence.CommitMetadata(
            stagingKey: try! DownloadCompletionStager.stagingKey(forTaskID: "stage-\(label)-\(token)"),
            originalRequestURL: url,
            currentRequestURL: url,
            destinationURL: destinationURL,
            expectedByteCount: 42,
            payloadSHA256: try! DownloadCompletionStager.stagingKey(forTaskID: "payload-\(label)-\(token)")
        )
    }

    /// `maxEvents: 3` makes the third logged event compact the log.
    func makePersistence(
        operations: AppendLogDownloadTaskStore.FileOperations = .live,
        maxEvents: Int = 3
    ) throws -> DownloadTaskPersistence {
        try DownloadTaskPersistence(
            sessionIdentifier: sessionIdentifier,
            baseDirectoryURL: baseDirectory,
            compactionPolicy: DownloadConfiguration.PersistenceCompactionPolicy(
                maxEvents: maxEvents,
                maxLogBytes: UInt64.max,
                tombstoneRatio: 1
            ),
            fileOperations: operations
        )
    }

    /// Logs two events: the active row and its commit's begin.
    func beginCommit(on persistence: DownloadTaskPersistence) async throws {
        try await persistence.upsert(id: id, url: url, destinationURL: destinationURL)
        #expect(try await persistence.beginCommit(id: id, metadata: metadata))
    }

    func expectFinished(in persistence: DownloadTaskPersistence) async throws {
        let record = try #require(await persistence.record(forID: id))
        #expect(record.lifecycle == .terminal)
        #expect(record.commitOutcome == .finished)
        #expect(record.commitMetadata == metadata)
    }

    var sessionDirectory: URL {
        baseDirectory
            .appendingPathComponent("InnoNetworkDownload", isDirectory: true)
            .appendingPathComponent(
                DownloadSessionStorageKey.component(for: sessionIdentifier),
                isDirectory: true
            )
    }

    func checkpointExists() -> Bool {
        FileManager.default.fileExists(
            atPath: sessionDirectory.appendingPathComponent(AppendLogDownloadTaskStore.checkpointName).path
        )
    }

    func logByteCount() throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(
            atPath: sessionDirectory.appendingPathComponent(AppendLogDownloadTaskStore.logName).path
        )
        return (attributes[.size] as? NSNumber)?.intValue ?? -1
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: baseDirectory)
    }
}


/// Fails the rename that installs one store file, once it is armed.
private final class CompactionRenameFailure: Sendable {
    private struct State {
        var pendingSkips: Int?
        var injectedCount = 0
    }

    private let target: String
    private let replacesBeforeFailing: Bool
    private let code: Int32
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// - Parameters:
    ///   - target: The store file name whose installing rename fails.
    ///   - replacesBeforeFailing: Whether the rename happens before the
    ///     failure is reported, as when a later step of the write fails.
    init(target: String, replacesBeforeFailing: Bool, code: Int32) {
        self.target = target
        self.replacesBeforeFailing = replacesBeforeFailing
        self.code = code
    }

    /// Fails the rename of `target` after `skipping` successful ones.
    func arm(skipping: Int = 0) {
        state.withLock { $0.pendingSkips = skipping }
    }

    var injectedCount: Int {
        state.withLock { $0.injectedCount }
    }

    var operations: AppendLogDownloadTaskStore.FileOperations {
        AppendLogDownloadTaskStore.FileOperations(
            renameEntry: { [self] descriptor, oldName, newName in
                guard newName == target, consumeArm() else {
                    return Self.rename(descriptor, oldName, newName)
                }
                if replacesBeforeFailing {
                    _ = Self.rename(descriptor, oldName, newName)
                }
                errno = code
                return -1
            }
        )
    }

    private func consumeArm() -> Bool {
        state.withLock { state in
            guard let skips = state.pendingSkips else { return false }
            guard skips == 0 else {
                state.pendingSkips = skips - 1
                return false
            }
            state.pendingSkips = nil
            state.injectedCount += 1
            return true
        }
    }

    private static func rename(_ descriptor: Int32, _ oldName: String, _ newName: String) -> Int32 {
        oldName.withCString { oldPointer in
            newName.withCString { newPointer in
                Darwin.renameat(descriptor, oldPointer, descriptor, newPointer)
            }
        }
    }
}


/// A manager on an append-log store, a stub session, and the production
/// delegate, so a finished attempt runs the real commit path.
private struct CompactionFailureManagerWiring {
    let manager: DownloadManager
    let delegate: DownloadSessionDelegate
    let rootURL: URL

    init(fixture: CompactionFailureFixture, persistence: DownloadTaskPersistence) throws {
        let configuration = DownloadConfiguration(
            maxRetryCount: 0,
            maxTotalRetries: 0,
            sessionIdentifier: fixture.sessionIdentifier,
            networkMonitor: nil,
            persistenceBaseDirectoryURL: fixture.baseDirectory
        )
        let session = StubDownloadURLSession()
        session.enqueue(StubDownloadURLTask())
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
        self.delegate = delegate
        self.rootURL = fixture.baseDirectory
    }

    func finishTransfer(of task: DownloadTask, identifier: Int, payload: Data) throws {
        let bodyURL = rootURL.appendingPathComponent(
            "CFNetworkDownload-\(UUID().uuidString).tmp",
            isDirectory: false
        )
        try payload.write(to: bodyURL)
        let attempt = StubDownloadURLTask(
            taskIdentifier: identifier,
            request: URLRequest(url: task.url)
        )
        attempt.taskDescription = task.id
        delegate.handleFinishedDownload(attempt, location: bodyURL)
    }
}
