import Foundation
import InnoNetwork
import Testing

@testable import InnoNetworkPersistentCache

/// A removal the caller issues while a `set` is still writing its body.
enum PersistentCacheRemovalDuringStore: String, Sendable, CaseIterable {
    case removeAll
    case invalidateKey
    case invalidateTargetURI
}

extension PersistentResponseCacheTests {
    @Test(
        "A removal during a store's body write keeps the stored entry out of the cache",
        arguments: PersistentCacheRemovalDuringStore.allCases,
        StalledPersistentCacheBodyWriter.ParkPoint.allCases
    )
    func removalDuringBodyWriteDiscardsStore(
        removal: PersistentCacheRemovalDuringStore,
        parkPoint: StalledPersistentCacheBodyWriter.ParkPoint
    ) async throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = StalledPersistentCacheBodyWriter(parkPoint: parkPoint)
        let cache = try PersistentResponseCache(
            configuration: PersistentResponseCacheConfiguration(directoryURL: directory),
            fileManager: .default,
            storageIO: PersistentResponseCache.StorageIO(
                bodyWriter: { _, write in
                    try await writer.write(write)
                }
            )
        )
        let url = "https://example.com/stored-during-logout"
        let key = ResponseCacheKey(method: "GET", url: url)

        // The response of the previous session is still being written when
        // the app clears the cache, for example on sign-out.
        async let store: Void = cache.set(key, CachedResponse(data: Data("previous-session".utf8)))
        await writer.waitUntilFirstWriteParked()
        switch removal {
        case .removeAll:
            await cache.removeAll()
        case .invalidateKey:
            await cache.invalidate(key)
        case .invalidateTargetURI:
            await cache.invalidateTargetURI(url)
        }
        await writer.release()
        await store

        // Checked before any read, which would scrub an entry whose body is
        // missing and hide that the index took it back. The cache writes its
        // index only once it changes it, so an invalidation that found
        // nothing to remove may leave no index file at all.
        #expect(await cache.statistics().entryCount == 0)
        let hasIndexFile = FileManager.default.fileExists(atPath: indexURL(in: directory).path)
        #expect(try (hasIndexFile ? indexEntryCount(in: directory) : 0) == 0)
        #expect(try existingBodyURLs(in: directory).isEmpty)
        #expect(await cache.get(key) == nil)
        #expect(await cache.telemetrySnapshot().isEmpty)
    }

    @Test("A removal for another target URI keeps a store that is writing its body")
    func unrelatedRemovalDuringBodyWriteKeepsStore() async throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = StalledPersistentCacheBodyWriter(parkPoint: .beforeWriting)
        let cache = try PersistentResponseCache(
            configuration: PersistentResponseCacheConfiguration(directoryURL: directory),
            fileManager: .default,
            storageIO: PersistentResponseCache.StorageIO(
                bodyWriter: { _, write in
                    try await writer.write(write)
                }
            )
        )
        let key = ResponseCacheKey(method: "GET", url: "https://example.com/kept")
        let otherURL = "https://example.com/other"
        let body = Data("kept-body".utf8)

        async let store: Void = cache.set(key, CachedResponse(data: body))
        await writer.waitUntilFirstWriteParked()
        await cache.invalidate(ResponseCacheKey(method: "GET", url: otherURL))
        await cache.invalidateTargetURI(otherURL)
        await writer.release()
        await store

        #expect(await cache.get(key)?.data == body)
        #expect(try existingBodyURLs(in: directory).count == 1)
    }

    @Test("A store that starts after removeAll is kept")
    func storeAfterRemoveAllIsKept() async throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = try PersistentResponseCache(
            configuration: PersistentResponseCacheConfiguration(directoryURL: directory)
        )
        let key = ResponseCacheKey(method: "GET", url: "https://example.com/after-remove-all")
        await cache.set(key, CachedResponse(data: Data("before".utf8)))
        await cache.removeAll()
        await cache.set(key, CachedResponse(data: Data("after".utf8)))

        #expect(await cache.get(key)?.data == Data("after".utf8))
        #expect(try existingBodyURLs(in: directory).count == 1)
    }
}

/// Parks the first body write off the cache actor until the test releases
/// it, either before the bytes reach the bodies directory or right after.
/// Later writes pass through untouched.
actor StalledPersistentCacheBodyWriter {
    enum ParkPoint: String, Sendable, CaseIterable {
        /// The file appears only after the test releases the write, so a
        /// removal that ran meanwhile could not delete it.
        case beforeWriting
        /// The file exists while the write is parked, so a removal that runs
        /// meanwhile deletes it before the store resumes.
        case afterWriting
    }

    private let parkPoint: ParkPoint
    private var writeCount = 0
    private var firstWriteParked = false
    private var parkWaiters: [CheckedContinuation<Void, Never>] = []
    private var isReleased = false
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    init(parkPoint: ParkPoint) {
        self.parkPoint = parkPoint
    }

    func write(_ perform: @escaping @Sendable () async throws -> Data) async throws -> Data {
        writeCount += 1
        guard writeCount == 1 else { return try await perform() }
        if parkPoint == .beforeWriting {
            await park()
        }
        let digest = try await perform()
        if parkPoint == .afterWriting {
            await park()
        }
        return digest
    }

    func waitUntilFirstWriteParked() async {
        if firstWriteParked { return }
        await withCheckedContinuation { continuation in
            parkWaiters.append(continuation)
        }
    }

    func release() {
        isReleased = true
        for waiter in releaseWaiters { waiter.resume() }
        releaseWaiters.removeAll()
    }

    private func park() async {
        firstWriteParked = true
        for waiter in parkWaiters { waiter.resume() }
        parkWaiters.removeAll()
        guard !isReleased else { return }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }
}
