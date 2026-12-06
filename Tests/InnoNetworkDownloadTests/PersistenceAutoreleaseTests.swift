import Darwin
import Foundation
import Testing
import os

@testable import InnoNetworkDownload

/// Autoreleases an object each time the store calls one of its I/O seams and
/// counts how many are still waiting for an autorelease pool to drain.
///
/// Swift concurrency drains a thread's autorelease pool only when a job ends.
/// A task that awaits an uncontended actor keeps running in the same job, so
/// the objects Foundation autoreleases during store I/O (log reads, URL
/// resolution, checkpoint encoding) would pile up across a loop of store calls
/// unless the store drains them itself.
private final class AutoreleaseTracker: Sendable {
    private struct Counts {
        var autoreleased = 0
        var released = 0
    }

    private let counts = OSAllocatedUnfairLock(initialState: Counts())

    func autoreleaseObject() {
        let object = TrackedObject { [counts] in
            counts.withLock { $0.released += 1 }
        }
        counts.withLock { $0.autoreleased += 1 }
        _ = Unmanaged.passRetained(object).autorelease()
    }

    /// Objects autoreleased so far.
    var autoreleased: Int {
        counts.withLock { $0.autoreleased }
    }

    /// Autoreleased objects that no pool has released yet.
    var pending: Int {
        counts.withLock { $0.autoreleased - $0.released }
    }
}


private final class TrackedObject: NSObject {
    private let onDeinit: @Sendable () -> Void

    init(onDeinit: @escaping @Sendable () -> Void) {
        self.onDeinit = onDeinit
    }

    deinit {
        onDeinit()
    }
}


@Suite("Persistence Autorelease Tests")
struct PersistenceAutoreleaseTests {

    @Test("Opening the store releases what its directory setup and file reads autorelease")
    func openingReleasesAutoreleasedObjects() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("inno-autorelease-open-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let sessionIdentifier = "test.autorelease.open.\(UUID().uuidString)"

        // Two events compact into a checkpoint and the third stays in the
        // log, so the reopen below reads both files.
        let seed = try AppendLogDownloadTaskStore(
            sessionIdentifier: sessionIdentifier,
            baseDirectoryURL: base,
            compactionPolicy: .init(maxEvents: 2)
        )
        for index in 0..<3 {
            try await seed.upsert(
                id: "task-\(index)",
                url: URL(string: "https://example.invalid/\(index)")!,
                destinationURL: base.appendingPathComponent("file-\(index)"),
                resumeData: nil
            )
        }

        let tracker = AutoreleaseTracker()
        let store = try AppendLogDownloadTaskStore(
            sessionIdentifier: sessionIdentifier,
            baseDirectoryURL: base,
            checkpointDataReader: { descriptor in
                tracker.autoreleaseObject()
                return try AppendLogDownloadTaskStore.readAll(from: descriptor)
            },
            logFileHandleFactory: { descriptor in
                tracker.autoreleaseObject()
                return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            },
            fileOperations: .init(didOpenSessionDirectory: { _ in
                tracker.autoreleaseObject()
            })
        )

        // The initializer is synchronous: no pool can have drained between
        // the reads and this check.
        #expect(tracker.autoreleased == 3)
        #expect(tracker.pending == 0)
        #expect(await store.allRecords().count == 3)
    }

    @Test("Mutations release what their appends and compactions autorelease")
    func mutationsReleaseAutoreleasedObjects() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("inno-autorelease-mutate-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let tracker = AutoreleaseTracker()
        let store = try AppendLogDownloadTaskStore(
            sessionIdentifier: "test.autorelease.mutate.\(UUID().uuidString)",
            baseDirectoryURL: base,
            fsyncPolicy: .always,
            compactionPolicy: .init(maxEvents: 2),
            fileOperations: .init(temporaryName: { name in
                tracker.autoreleaseObject()
                return "\(name).tmp-\(UUID().uuidString)"
            }),
            fsync: { descriptor in
                tracker.autoreleaseObject()
                return Darwin.fsync(descriptor)
            }
        )

        for index in 0..<4 {
            try await store.upsert(
                id: "task-\(index)",
                url: URL(string: "https://example.invalid/\(index)")!,
                destinationURL: base.appendingPathComponent("file-\(index)"),
                resumeData: nil
            )
            // Awaiting the uncontended store actor continues in this task's
            // current job, so no job boundary drained the pool before here.
            #expect(tracker.pending == 0)
        }
        // Every append fsynced, and two compactions wrote atomically.
        #expect(tracker.autoreleased >= 8)
        #expect(await store.allRecords().count == 4)
    }

    @Test("A mutation that replays another writer's files releases what the replay autoreleases")
    func replayingMutationReleasesAutoreleasedObjects() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("inno-autorelease-replay-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let sessionIdentifier = "test.autorelease.replay.\(UUID().uuidString)"

        let tracker = AutoreleaseTracker()
        let makeStore = {
            try AppendLogDownloadTaskStore(
                sessionIdentifier: sessionIdentifier,
                baseDirectoryURL: base,
                logFileHandleFactory: { descriptor in
                    tracker.autoreleaseObject()
                    return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
                }
            )
        }
        let first = try makeStore()
        let second = try makeStore()
        let autoreleasedByOpening = tracker.autoreleased

        for index in 0..<4 {
            // Each store finds the other one's write on disk, so from the
            // second write on it replays the log before appending.
            let store = index.isMultiple(of: 2) ? first : second
            try await store.upsert(
                id: "task-\(index)",
                url: URL(string: "https://example.invalid/\(index)")!,
                destinationURL: base.appendingPathComponent("file-\(index)"),
                resumeData: nil
            )
            #expect(tracker.pending == 0)
        }
        #expect(tracker.autoreleased == autoreleasedByOpening + 3)
        #expect(await second.allRecords().count == 4)
    }
}
