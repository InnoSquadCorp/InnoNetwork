import Foundation
import InnoNetwork
import OSLog

/// Persistent on-disk implementation of `ResponseCache` from `InnoNetwork`.
///
/// Stores response bodies in a flat directory keyed by SHA-256 hashes of the
/// canonical `(method, url, vary)` tuple. Survives process restarts and app
/// upgrades; corrupt or unknown-version indexes are recovered by deleting the
/// cache's own subtree (never the user-supplied directory root).
///
/// The cache enforces a synchronous LRU bound on every write so the disk
/// footprint stays within the configured byte and entry budgets.
///
/// ## Directory ownership
///
/// Use one active owner per directory. Share this actor among clients in a
/// process; use distinct subdirectories for independent processes/extensions.
/// There is no interprocess lock or index coordination. Before reopening a
/// directory, finish all operations and stop using the old owner. Concurrent
/// owners can overwrite indexes or scrub each other's staged bodies and are
/// unsupported, including when using an App Group container.
///
/// ## Reentrancy invariant
///
/// The actor intentionally performs body-file I/O outside actor isolation.
/// After each suspension point it re-checks that the index entry still points
/// at the same body file before returning or committing metadata. This keeps
/// concurrent `get`, `set`, `remove`, and trim operations from returning a
/// stale body after another task replaced or evicted the entry while disk I/O
/// was in flight.
///
/// ## Body integrity
///
/// Every index entry records the exact byte count and SHA-256 digest of its
/// body. ``get(_:)`` verifies the bytes it read against both, outside actor
/// isolation, and treats a mismatch as a miss that scrubs the entry with
/// ``PersistentResponseCacheEvictionReason/bodyIntegrityMismatch``. The check
/// detects corruption such as bit rot, a torn write, or a replaced body file.
/// The digest is unkeyed, so it is not tamper protection against a writer
/// that can also replace `index.json`.
///
/// ## RFC 9111 scope
///
/// This cache is a storage layer, not a complete RFC 9111 implementation by
/// itself. `RequestExecutor` applies the default write-side guardrails
/// (`no-store`, `private`, `Vary: *`, and unsafe-method target URI
/// invalidation) before it calls into `ResponseCache`. Direct calls to
/// ``set(_:_:)`` still use only this actor's conservative persistence policy.
///
/// Callers that need RFC 9111 directive semantics should wrap their
/// policy with `ResponseCachePolicy.rfc9111Compliant(wrapping:)`. The
/// adapter implements the directive subset documented in
/// `docs/rfcs/RFC9111-Compliance.md` (`no-store`, `must-revalidate`, and
/// `max-age` clamping) on top of the wrapped policy without changing this
/// storage layer.
public actor PersistentResponseCache: ResponseCache {
    /// Version 5 records the exact byte count and SHA-256 digest of every
    /// body so ``get(_:)`` can verify the bytes it read before serving them.
    /// Version-4 entries carry neither value and therefore cannot be
    /// verified, so the open pipeline cold-resets them instead of trusting
    /// or re-hashing bodies whose original bytes are unknown.
    ///
    /// Version 4 replaced the raw query component stored by version 3 with a
    /// per-cache HMAC. Older indexes cannot be migrated without retaining the
    /// query material that this format is designed to remove, so the open
    /// pipeline cold-resets them. Query order remains part of the HMAC input.
    static let formatVersion = 5
    /// Bounds untrusted `index.json` reads before JSON decoding. The default
    /// 1,000-entry cache remains comfortably below this ceiling, while a
    /// replaced or corrupt index cannot grow initialization memory without
    /// limit on constrained Apple platforms.
    static let maximumIndexByteCount = 16 * 1024 * 1024
    static let logger = Logger(subsystem: "innosquad.network", category: "PersistentResponseCache")

    // Visibility note: nested types and static helpers are intentionally
    // module-internal (no `private`/`fileprivate`) so the extension files
    // (`PersistentResponseCache+OpenPipeline.swift`, `+IO.swift`,
    // `+Policy.swift`) can reference them. The actor itself stays `public`,
    // but these helpers remain module-private.
    struct DiskKey: Codable, Hashable, Sendable {
        let method: String
        let url: String
        let headers: [String]

        init(_ key: ResponseCacheKey, normalizer: PersistentCacheDiskKeyNormalizer) {
            self.method = key.method
            self.url = normalizer.normalizeURL(key.url)
            self.headers = normalizer.normalizeHeaders(key.headers)
        }

        init(method: String, url: String, headers: [String]) {
            self.method = method
            self.url = url
            self.headers = headers
        }
    }

    struct VariantDiskKey: Codable, Hashable, Sendable {
        let key: DiskKey
        let varyHeaders: [String: String?]
    }

    struct Index: Codable, Sendable {
        var version: Int
        var entries: [String: Entry]
    }

    struct Entry: Codable, Sendable {
        var key: DiskKey
        let statusCode: Int
        let headers: [String: String]
        let storedAt: Date
        let rfc9111InitialAge: TimeInterval?
        let requiresRevalidation: Bool
        let varyHeaders: [String: String?]?
        let bodyFileName: String
        /// Exact length of the body bytes staged by `set`. `byteCost` also
        /// charges header bytes to the budget, so it cannot stand in for it.
        let bodyByteCount: Int
        /// SHA-256 digest of the body bytes staged by `set`.
        let bodySHA256: Data
        var byteCost: Int
        var lastAccessedAt: Date
    }

    struct OpenResult: Sendable {
        var index: Index
        var telemetryEvents: [PersistentResponseCacheTelemetryEvent]
    }

    enum MaintenanceOperation: String, Sendable {
        case scrubPolicyRejected = "scrub_policy_rejected"
        case scrubMissingBody = "scrub_missing_body"
        case scrubOversizedBody = "scrub_oversized_body"
        case scrubBodyIntegrityMismatch = "scrub_body_integrity_mismatch"
        case flushReadMetadata = "flush_read_metadata"
        case invalidateKey = "invalidate_key"
        case invalidateTargetURI = "invalidate_target_uri"
        case removeAllBodies = "remove_all_bodies"
        case removeAllIndex = "remove_all_index"
    }

    private let configuration: PersistentResponseCacheConfiguration
    private let fileManager: FileManager
    private let storageIO: StorageIO
    private let storage: AnchoredStorage
    private let bodiesDirectoryURL: URL
    private let indexURL: URL
    private let keyNormalizer: PersistentCacheDiskKeyNormalizer
    private let maintenanceFailureObserver: @Sendable (MaintenanceOperation) -> Void
    private let identifierEncoder = JSONEncoder.persistentCache
    private var index: Index
    private var entryIDsByDiskKey: [DiskKey: Set<String>] = [:]
    private var runningTotalBytes: Int
    /// Keys of the `set` calls whose body write has not returned yet, by
    /// store number.
    ///
    /// The actor is reentrant while a body is being written. A removal that
    /// runs in that window revokes the stores it covers, so a store cannot
    /// put back an entry that the caller removed after the store began, as
    /// when an app clears the cache at sign-out while a response of the
    /// previous session is still being written.
    private var pendingStores: [UInt64: DiskKey] = [:]
    private var revokedPendingStores = Set<UInt64>()
    private var nextPendingStore: UInt64 = 0
    private var telemetryEvents: PersistentCacheTelemetryBuffer
    /// Cumulative cache hits since this actor was constructed.
    /// Saturates at `Int.max` rather than overflowing.
    private var hitCount: Int = 0
    /// Cumulative cache misses since this actor was constructed.
    /// Saturates at `Int.max` rather than overflowing.
    private var missCount: Int = 0
    /// Cumulative evicted/scrubbed entries since this actor was
    /// constructed, summed across every reason in
    /// ``PersistentResponseCacheEvictionReason``. Saturates at
    /// `Int.max` rather than overflowing.
    private var evictionCount: Int = 0
    /// Number of read-path `lastAccessedAt` updates that have not yet been
    /// flushed to disk. Reads are buffered to amortize the JSON-encode +
    /// atomic-write cost across many hits; insertions/deletions still flush
    /// immediately so durability of the working set is unaffected.
    private var pendingReadFlushes: Int = 0
    /// Flush threshold: every `readFlushBatchSize` cache hits triggers one
    /// best-effort `persistIndex(durable: false)`. Tuned conservatively so a
    /// process crash loses at most this many access-time updates — LRU
    /// ordering is recoverable from `storedAt` if the cache restarts cold.
    private let readFlushBatchSize: Int = 32

    /// Open or create a persistent response cache at `configuration.directoryURL`.
    ///
    /// Throws if the directory cannot be created or existing key/index data
    /// cannot currently be read. Read failures are surfaced without deleting
    /// cache state because protected data or file access can be temporarily
    /// unavailable. Unknown index versions and decode failures after a
    /// successful read are not surfaced as errors — the cache resets its own
    /// state and continues, so a corrupt cache from a prior version is safe to
    /// inherit.
    public init(
        configuration: PersistentResponseCacheConfiguration,
        fileManager: FileManager = .default
    ) throws {
        try self.init(
            configuration: configuration,
            fileManager: fileManager,
            storageIO: StorageIO()
        )
    }

    /// Internal initializer that keeps filesystem failure injection out of the
    /// public API while allowing deterministic protected-data recovery tests.
    init(
        configuration: PersistentResponseCacheConfiguration,
        fileManager: FileManager,
        storageIO: StorageIO,
        maintenanceFailureObserver: @escaping @Sendable (MaintenanceOperation) -> Void = { _ in }
    ) throws {
        self.configuration = configuration
        self.fileManager = fileManager
        self.storageIO = storageIO
        self.maintenanceFailureObserver = maintenanceFailureObserver
        let storage = try AnchoredStorage.open(
            directoryURL: configuration.directoryURL,
            dataProtectionClass: configuration.dataProtectionClass,
            fileManager: fileManager
        )
        self.storage = storage
        self.bodiesDirectoryURL = storage.bodiesURL
        self.indexURL = storage.rootURL.appendingPathComponent("index.json", isDirectory: false)
        let keyResult = try PersistentCacheDiskKeyNormalizer.loadOrCreate(
            directoryURL: configuration.directoryURL,
            dataProtectionClass: configuration.dataProtectionClass,
            keyStorage: configuration.keyStorage,
            fileManager: fileManager,
            storage: storage
        )
        // If the existing HMAC key had the wrong length, or was missing while
        // cache state remained, we had to regenerate it. Any prior on-disk
        // entries are now keyed under a different HMAC and would never
        // lookup-match again, so we reset the index and bodies together to
        // keep the cache self-consistent. Read failures throw before this point
        // and leave all existing files untouched.
        if keyResult.regenerated {
            try Self.resetCacheStorage(
                indexURL: indexURL,
                bodiesDirectoryURL: bodiesDirectoryURL,
                dataProtectionClass: configuration.dataProtectionClass,
                fileManager: fileManager,
                storage: storage
            )
        }
        self.keyNormalizer = keyResult.normalizer
        let loadResult = try Self.loadIndex(
            from: indexURL,
            directoryURL: configuration.directoryURL,
            dataProtectionClass: configuration.dataProtectionClass,
            fileManager: fileManager,
            storageIO: storageIO,
            storage: storage
        )
        storage.applyProtectionToExistingFiles(
            keyFileName: configuration.keyStorage == .file
                ? PersistentCacheDiskKeyNormalizer.keyFileName
                : nil
        )
        let reindexed = try Self.reindexVaryVariantsOnOpen(
            loadResult.index,
            encoder: identifierEncoder
        )
        if Set(reindexed.entries.keys) != Set(loadResult.index.entries.keys) {
            try Self.persistIndex(
                reindexed,
                to: indexURL,
                directoryURL: configuration.directoryURL,
                configuration: configuration,
                fileManager: fileManager,
                storage: storage
            )
        }
        let policyScrubResult = try Self.scrubPolicyRejectedEntriesOnOpen(
            reindexed,
            configuration: configuration,
            indexURL: indexURL,
            fileManager: fileManager,
            storage: storage
        )
        let budgetResult = try Self.enforceBudgetsOnOpen(
            policyScrubResult.index,
            configuration: configuration,
            indexURL: indexURL,
            bodiesDirectoryURL: bodiesDirectoryURL,
            fileManager: fileManager,
            storageIO: storageIO,
            storage: storage
        )
        let scrubbedBodies = Self.scrubUnreferencedBodiesOnOpen(
            budgetResult.index,
            bodiesDirectoryURL: bodiesDirectoryURL,
            fileManager: fileManager,
            storage: storage
        )
        self.index = budgetResult.index
        self.entryIDsByDiskKey = Self.makeEntryIDsByDiskKey(from: budgetResult.index)
        self.runningTotalBytes = try Self.totalBytes(in: budgetResult.index)
        var telemetry = loadResult.telemetryEvents
        telemetry.append(contentsOf: policyScrubResult.telemetryEvents)
        telemetry.append(contentsOf: budgetResult.telemetryEvents)
        if scrubbedBodies > 0 {
            telemetry.append(.scrubbedEntries(reason: .unreferencedBody, count: scrubbedBodies, byteCount: 0))
        }
        self.telemetryEvents = PersistentCacheTelemetryBuffer(telemetry)
        // Seed the eviction counter from any scrubs the open-time pipeline
        // already performed so `statistics().evictionCount` reflects the
        // entire actor lifetime rather than only post-init activity.
        self.evictionCount = telemetry.reduce(into: 0) { partial, event in
            switch event {
            case .scrubbedEntries(_, let count, _):
                if partial > Int.max - count {
                    partial = .max
                } else {
                    partial += count
                }
            }
        }
    }

    /// Look up a cached response for `key`. Returns `nil` on miss, deterministic
    /// body corruption, or a transient read failure. Missing, invalid,
    /// non-regular, and oversized bodies are scrubbed, as are bodies whose
    /// bytes no longer match the exact length and SHA-256 digest recorded
    /// when the entry was stored
    /// (``PersistentResponseCacheEvictionReason/bodyIntegrityMismatch``);
    /// transient protected-data or storage failures preserve the entry for a
    /// later retry. The recorded `lastAccessedAt` is best-effort persisted; a
    /// failure to write the index never demotes a successful read to a miss.
    public func get(_ key: ResponseCacheKey) async -> CachedResponse? {
        let diskKey = DiskKey(key, normalizer: keyNormalizer)
        // Selection-only headers are never persisted in DiskKey. Compare
        // their normalized (and, when sensitive, fingerprinted) values in
        // memory; HMACing them here would lose comparability with Vary.
        let selectionHeaders = key.selectionHeaders
        guard let selection = matchingEntry(for: diskKey, selectionHeaders: selectionHeaders) else {
            recordMiss()
            return nil
        }
        let id = selection.0
        var entry = selection.1
        guard shouldStore(key: entry.key, responseHeaders: entry.headers) else {
            scrubEntry(id: id, entry: entry, reason: .policyRejected)
            persistIndexBestEffort(operation: .scrubPolicyRejected)
            recordMiss()
            return nil
        }
        // Body reads (potentially up to `maxEntryBytes`, default 5 MB) run on
        // a detached task so the actor can process unrelated requests while
        // slow flash blocks the read. The SHA-256 verification of those
        // bytes runs in the same off-actor step for the same reason. The
        // actor remains the single writer of `index`. Because actors are
        // reentrant across the await, the read result — a verified body, an
        // oversized body, or an integrity mismatch — is applied only if the
        // same body file is still the current entry when the actor resumes.
        let outcome: BodyReadOutcome
        do {
            outcome = try await Self.readVerifiedBody(
                using: storageIO,
                storage: storage,
                fileName: entry.bodyFileName,
                bodiesDirectoryURL: bodiesDirectoryURL,
                maximumByteCount: configuration.maxEntryBytes,
                expectedByteCount: entry.bodyByteCount,
                expectedSHA256: entry.bodySHA256
            )
        } catch {
            if Self.shouldScrubBody(after: error), isCurrentEntry(id: id, entry: entry) {
                scrubEntry(id: id, entry: entry, reason: .missingBody)
                persistIndexBestEffort(operation: .scrubMissingBody)
            }
            recordMiss()
            return nil
        }
        let data: Data
        switch outcome {
        case .verified(let verifiedData):
            data = verifiedData
        case .oversized:
            if isCurrentEntry(id: id, entry: entry) {
                scrubEntry(id: id, entry: entry, reason: .entryTooLarge)
                persistIndexBestEffort(operation: .scrubOversizedBody)
            }
            recordMiss()
            return nil
        case .integrityMismatch:
            // Body file names are unique per `set`, so a matching name means
            // these are the bytes the recorded digest describes. A stale
            // mismatch for a replaced or evicted entry is only a miss.
            if isCurrentEntry(id: id, entry: entry) {
                scrubEntry(id: id, entry: entry, reason: .bodyIntegrityMismatch)
                persistIndexBestEffort(operation: .scrubBodyIntegrityMismatch)
            }
            recordMiss()
            return nil
        }
        guard isCurrentEntry(id: id, entry: entry) else {
            recordMiss()
            return nil
        }

        entry.lastAccessedAt = Date()
        index.entries[id] = entry
        // Read-path metadata updates skip the durability fsync AND are
        // batched: only every `readFlushBatchSize`-th hit triggers an
        // atomic-write. Reasons:
        //   * `.always` fsync exists to make insertions durable. LRU
        //     bookkeeping is recoverable best-effort.
        //   * JSON-encoding the full index + atomic rename on every cache
        //     hit dominates the hot read path on devices with slow flash.
        //   * A process crash loses at most `readFlushBatchSize` access-time
        //     updates; ordering can be reconstructed from `storedAt` and
        //     subsequent reads quickly re-establish the LRU tail.
        // Insertions/deletions/evictions still call `persistIndex` directly
        // and are unaffected by this counter.
        pendingReadFlushes += 1
        if pendingReadFlushes >= readFlushBatchSize {
            persistIndexBestEffort(
                operation: .flushReadMetadata,
                durable: false
            )
        }

        recordHit()
        return CachedResponse(
            data: data,
            statusCode: entry.statusCode,
            headers: entry.headers,
            storedAt: entry.storedAt,
            rfc9111InitialAge: entry.rfc9111InitialAge
                ?? RFC9111ResponseAge.initialAge(
                    headers: entry.headers,
                    requestTime: entry.storedAt,
                    responseTime: entry.storedAt
                ),
            requiresRevalidation: entry.requiresRevalidation,
            varyHeaders: entry.varyHeaders
        )
    }

    /// Saturating-add a cache hit to the metric counter. Wrapping at
    /// ``Int/max`` keeps the counter monotonic even for long-lived cache
    /// actors.
    private func recordHit() {
        if hitCount < .max {
            hitCount += 1
        }
    }

    /// Saturating-add a cache miss to the metric counter.
    private func recordMiss() {
        if missCount < .max {
            missCount += 1
        }
    }

    /// Saturating-add `count` evictions to the metric counter. Used by
    /// every code path that emits a
    /// ``PersistentResponseCacheTelemetryEvent/scrubbedEntries(reason:count:byteCount:)`` event, so
    /// the eviction count stays in sync with the per-reason telemetry log.
    private func recordEviction(count: Int) {
        guard count > 0 else { return }
        if evictionCount > Int.max - count {
            evictionCount = .max
        } else {
            evictionCount += count
        }
    }

    private func recordScrub(
        reason: PersistentResponseCacheEvictionReason,
        count: Int = 1,
        byteCount: Int
    ) {
        guard count > 0 else { return }
        telemetryEvents.append(
            .scrubbedEntries(
                reason: reason,
                count: count,
                byteCount: byteCount
            )
        )
        recordEviction(count: count)
    }

    /// Store `value` under `key`. Drops the entry instead of storing it when
    /// the privacy policy rejects it (authenticated request, `Cache-Control:
    /// private`, or `Set-Cookie` response with the corresponding flags off) or
    /// when the body exceeds ``PersistentResponseCacheConfiguration/maxEntryBytes``. Eviction runs
    /// synchronously to keep the on-disk footprint within budget.
    public func set(_ key: ResponseCacheKey, _ value: CachedResponse) async {
        guard evaluateStorePolicy(key: key, response: value), value.data.count <= configuration.maxEntryBytes else {
            await invalidate(key)
            return
        }

        let diskKey = DiskKey(key, normalizer: keyNormalizer)
        let id: String
        do {
            id = try identifier(for: diskKey, varyHeaders: value.varyHeaders)
        } catch {
            Self.logger.error(
                "persistent_cache_identifier_failed operation=set url=\(key.url, privacy: .private) error=\(String(describing: error), privacy: .private)"
            )
            return
        }
        let bodyFileName = "\(id)-\(UUID().uuidString).body"
        let headerByteCost: Int = value.headers.reduce(0) { partialResult, header in
            partialResult + header.key.utf8.count + header.value.utf8.count
        }
        let varyHeaderByteCost: Int =
            value.varyHeaders?.reduce(0) { partialResult, header in
                partialResult + header.key.utf8.count + (header.value?.utf8.count ?? 0)
            } ?? 0
        let byteCost = value.data.count + headerByteCost + varyHeaderByteCost
        let lastAccessedAt = Date()

        // Body writes are detached so the actor doesn't block on flash I/O
        // for an entry that can be up to `maxEntryBytes`; the same detached
        // step hashes the bytes it staged, so the entry (and its recorded
        // digest) is built only after the await resumes. `.atomic` rename
        // semantics plus a unique body filename let us stage the new bytes
        // without overwriting the previous body. The index is updated only
        // after the staged body exists. The actor is reentrant while the
        // detached write is suspended, so the rollback snapshot is captured
        // only after the await resumes and includes any intervening mutations.
        let pendingStore = beginPendingStore(diskKey)
        var rollbackIndex: Index?
        var rollbackRunningTotalBytes: Int?
        do {
            let bodySHA256 = try await storageIO.bodyWriter(storage, value.data, bodyFileName)
            guard endPendingStore(pendingStore) else {
                // `removeAll()` or an invalidation that covers this key ran
                // while the body was being written. The caller removed what
                // this store was about to add, so the staged body goes too.
                removeBody(fileName: bodyFileName)
                return
            }
            let entry = Entry(
                key: diskKey,
                statusCode: value.statusCode,
                headers: value.headers,
                storedAt: value.storedAt,
                rfc9111InitialAge: value.rfc9111InitialAge,
                requiresRevalidation: value.requiresRevalidation,
                varyHeaders: value.varyHeaders,
                bodyFileName: bodyFileName,
                bodyByteCount: value.data.count,
                bodySHA256: bodySHA256,
                byteCost: byteCost,
                lastAccessedAt: lastAccessedAt
            )
            rollbackIndex = index
            rollbackRunningTotalBytes = runningTotalBytes
            let replacedEntry = index.entries[id]
            let replacedBodyFileName = replacedEntry?.bodyFileName
            if let old = replacedEntry {
                runningTotalBytes -= old.byteCost
            }
            index.entries[id] = entry
            replaceEntryReference(id: id, old: replacedEntry, new: entry)
            runningTotalBytes += entry.byteCost
            var removableBodies = evictIfNeeded()
            let evictedBytes = removableBodies.reduce(0) { $0 + $1.byteCost }
            if !removableBodies.isEmpty {
                telemetryEvents.append(
                    .scrubbedEntries(
                        reason: .storageBudget,
                        count: removableBodies.count,
                        byteCount: evictedBytes
                    )
                )
                recordEviction(count: removableBodies.count)
            }
            if let replacedBodyFileName, replacedBodyFileName != bodyFileName {
                removableBodies.append((fileName: replacedBodyFileName, byteCost: 0))
            }
            try persistIndex()
            for fileName in removableBodies.map(\.fileName) {
                removeBody(fileName: fileName)
            }
        } catch {
            // A failed body write ends its pending store here; one that
            // failed later already ended it.
            _ = endPendingStore(pendingStore)
            if let rollbackIndex, let rollbackRunningTotalBytes {
                index = rollbackIndex
                entryIDsByDiskKey = Self.makeEntryIDsByDiskKey(from: rollbackIndex)
                runningTotalBytes = rollbackRunningTotalBytes
            }
            removeBody(fileName: bodyFileName)
            Self.logger.error(
                "persistent_cache_set_failed url=\(key.url, privacy: .private) error=\(String(describing: error), privacy: .private)"
            )
        }
    }

    /// Remove the entry for `key` from the index and delete its body file.
    ///
    /// A ``set(_:_:)`` for the same key that is still writing its body when
    /// this runs stores nothing.
    public func invalidate(_ key: ResponseCacheKey) async {
        let diskKey = DiskKey(key, normalizer: keyNormalizer)
        revokePendingStores { $0 == diskKey }
        let matches = entryIDs(matching: diskKey)
        guard !matches.isEmpty else { return }
        for (id, entry) in matches {
            removeEntry(id: id, entry: entry)
        }
        persistIndexBestEffort(operation: .invalidateKey)
    }

    /// Remove every persisted entry whose normalized target URI matches
    /// `targetURI`, regardless of request method or Vary/header dimensions.
    ///
    /// A ``set(_:_:)`` for that target URI that is still writing its body
    /// when this runs stores nothing.
    public func invalidateTargetURI(_ targetURI: String) async {
        let normalizedTargetURI = keyNormalizer.normalizeURL(
            ResponseCacheKey.normalizedTargetURI(targetURI)
        )
        revokePendingStores { $0.url == normalizedTargetURI }
        let matches = index.entries.filter { _, entry in
            entry.key.url == normalizedTargetURI
        }
        guard !matches.isEmpty else { return }

        for (id, entry) in matches {
            removeEntry(id: id, entry: entry)
        }
        persistIndexBestEffort(operation: .invalidateTargetURI)
    }

    /// Clear all entries through the descriptors retained when the cache was
    /// opened. The user-supplied root and cache-owned bodies directory stay in
    /// place, even if either visible path has since been replaced.
    ///
    /// A ``set(_:_:)`` that is still writing its body when this runs stores
    /// nothing, so a response of the previous session that is being stored
    /// during sign-out does not come back after this returns. Nor does a
    /// response to a request that a client configured with this cache
    /// itself was running when this was called: the client does not store
    /// that response, whether the request was still in its interceptors,
    /// waiting for its session token or a refresh, being replayed after a
    /// refresh or retried, or already sent. A store that such a client
    /// already began finishes before the entries are removed, so this can
    /// wait for it. An operation handle from `start(_:replaySafety:deadline:)`
    /// counts once its request starts executing, not when the handle is
    /// returned or records `.started`: if this finishes before then, the
    /// client can store that response. A client whose cache wraps this one
    /// can still store a response after this returns.
    public func removeAll() async {
        // Clients store a response only while the write token they took
        // before sending the request is current. Holding every target of
        // their fence retires those tokens, and the tokens that requests
        // which started before take later, and keeps their stores out until
        // the entries are gone.
        let fence = ResponseCacheMutationRegistry.shared.registeredCoordinator(for: self)
        await fence?.acquireAllTargets()
        revokePendingStores { _ in true }
        index.entries.removeAll()
        entryIDsByDiskKey.removeAll(keepingCapacity: true)
        runningTotalBytes = 0
        do {
            try storage.resetBodies()
        } catch {
            reportMaintenanceFailure(.removeAllBodies, error: error)
        }
        persistIndexBestEffort(operation: .removeAllIndex)
        await fence?.releaseAllTargets()
    }

    private func evaluateStorePolicy(key: ResponseCacheKey, response: CachedResponse) -> Bool {
        Self.shouldStore(
            key: DiskKey(key, normalizer: keyNormalizer),
            responseHeaders: response.headers,
            configuration: configuration
        )
    }

    /// Current storage pressure snapshot, including in-process hit, miss,
    /// and eviction counts.
    public func statistics() -> PersistentResponseCacheStatistics {
        PersistentResponseCacheStatistics(
            entryCount: index.entries.count,
            byteCount: runningTotalBytes,
            maxEntries: configuration.maxEntries,
            maxBytes: configuration.maxBytes,
            hitCount: hitCount,
            missCount: missCount,
            evictionCount: evictionCount
        )
    }

    /// Returns totals since the last drain (or initialization), aggregated by
    /// reason in first-observed reason order. At most one event per reason is
    /// retained (currently six), even if callers never drain. Counts and bytes
    /// saturate at `Int.max`; this is not a chronological event log.
    public func telemetrySnapshot() -> [PersistentResponseCacheTelemetryEvent] {
        telemetryEvents.events
    }

    /// Returns the same aggregated totals as ``telemetrySnapshot()`` and starts
    /// a new aggregation epoch. Lifetime statistics are not reset.
    public func drainTelemetryEvents() -> [PersistentResponseCacheTelemetryEvent] {
        telemetryEvents.drain()
    }

    private func shouldStore(key: DiskKey, responseHeaders: [String: String]) -> Bool {
        Self.shouldStore(key: key, responseHeaders: responseHeaders, configuration: configuration)
    }

    private func evictIfNeeded() -> [(fileName: String, byteCost: Int)] {
        guard index.entries.count > configuration.maxEntries || runningTotalBytes > configuration.maxBytes else {
            return []
        }
        var removedBodies: [(fileName: String, byteCost: Int)] = []
        // Single sort then drain in LRU order via index advance. The previous
        // implementation re-scanned `entries` for `min(by:)` on every step
        // (O(N²)); using `removeFirst` would still pay an O(N) shift per
        // step. An incrementing cursor keeps the inner loop O(1) per victim,
        // so total work is O(N log N) for the sort + O(K) for K evictions.
        let sortedIDs = index.entries.keys.sorted { lhs, rhs in
            let lhsDate = index.entries[lhs]?.lastAccessedAt ?? .distantPast
            let rhsDate = index.entries[rhs]?.lastAccessedAt ?? .distantPast
            return lhsDate < rhsDate
        }
        var cursor = sortedIDs.startIndex
        while cursor < sortedIDs.endIndex,
            index.entries.count > configuration.maxEntries || runningTotalBytes > configuration.maxBytes
        {
            let victimID = sortedIDs[cursor]
            cursor = sortedIDs.index(after: cursor)
            guard let victim = index.entries[victimID] else { continue }
            if let removed = index.entries.removeValue(forKey: victimID) {
                runningTotalBytes -= removed.byteCost
                removeEntryReference(id: victimID, entry: removed)
                removedBodies.append((fileName: victim.bodyFileName, byteCost: victim.byteCost))
            }
        }
        return removedBodies
    }

    private func removeEntry(id: String, entry: Entry) {
        var bodyFileName = entry.bodyFileName
        if let removed = index.entries.removeValue(forKey: id) {
            runningTotalBytes -= removed.byteCost
            removeEntryReference(id: id, entry: removed)
            bodyFileName = removed.bodyFileName
        }
        removeBody(fileName: bodyFileName)
    }

    private func scrubEntry(
        id: String,
        entry: Entry,
        reason: PersistentResponseCacheEvictionReason
    ) {
        removeEntry(id: id, entry: entry)
        recordScrub(reason: reason, byteCount: entry.byteCost)
    }

    private func isCurrentEntry(id: String, entry: Entry) -> Bool {
        index.entries[id]?.bodyFileName == entry.bodyFileName
    }

    private func matchingEntry(
        for diskKey: DiskKey,
        selectionHeaders: [String]
    ) -> (String, Entry)? {
        let candidates =
            entryIDs(matching: diskKey)
            .sorted { lhs, rhs in
                if lhs.value.lastAccessedAt != rhs.value.lastAccessedAt {
                    return lhs.value.lastAccessedAt > rhs.value.lastAccessedAt
                }
                if lhs.value.storedAt != rhs.value.storedAt {
                    return lhs.value.storedAt > rhs.value.storedAt
                }
                return lhs.key > rhs.key
            }
        return candidates.first { _, entry in
            Self.varySnapshot(
                entry.varyHeaders,
                matches: diskKey,
                selectionHeaders: selectionHeaders
            )
        }
    }

    private static func makeEntryIDsByDiskKey(from index: Index) -> [DiskKey: Set<String>] {
        index.entries.reduce(into: [:]) { partial, item in
            let (id, entry) = item
            partial[entry.key, default: []].insert(id)
        }
    }

    private func entryIDs(matching diskKey: DiskKey) -> [(key: String, value: Entry)] {
        guard let ids = entryIDsByDiskKey[diskKey] else { return [] }
        return ids.compactMap { id in
            index.entries[id].map { (key: id, value: $0) }
        }
    }

    private func replaceEntryReference(id: String, old: Entry?, new: Entry) {
        if let old {
            removeEntryReference(id: id, entry: old)
        }
        entryIDsByDiskKey[new.key, default: []].insert(id)
    }

    private func removeEntryReference(id: String, entry: Entry) {
        guard var ids = entryIDsByDiskKey[entry.key] else { return }
        ids.remove(id)
        if ids.isEmpty {
            entryIDsByDiskKey[entry.key] = nil
        } else {
            entryIDsByDiskKey[entry.key] = ids
        }
    }

    private func removeBody(fileName: String) {
        Self.removeBody(fileName: fileName, storage: storage)
    }

    /// Records a store whose body is about to be written and returns its
    /// number.
    private func beginPendingStore(_ key: DiskKey) -> UInt64 {
        let pendingStore = nextPendingStore
        nextPendingStore &+= 1
        pendingStores[pendingStore] = key
        return pendingStore
    }

    /// Ends a pending store and returns whether it may still be added,
    /// that is, whether no removal covered its key while its body was being
    /// written.
    private func endPendingStore(_ pendingStore: UInt64) -> Bool {
        pendingStores.removeValue(forKey: pendingStore)
        return revokedPendingStores.remove(pendingStore) == nil
    }

    /// Revokes the pending stores whose key matches, so that none of them
    /// adds its entry when its body write returns.
    private func revokePendingStores(where matches: (DiskKey) -> Bool) {
        for (pendingStore, key) in pendingStores where matches(key) {
            revokedPendingStores.insert(pendingStore)
        }
    }

    private func persistIndex(durable: Bool = true) throws {
        try Self.persistIndex(
            index,
            to: indexURL,
            directoryURL: configuration.directoryURL,
            configuration: configuration,
            fileManager: fileManager,
            storage: storage,
            durable: durable
        )
        // Any successful flush — durable or not — clears the read-path
        // backlog because the encoded snapshot already includes the
        // accumulated `lastAccessedAt` updates.
        pendingReadFlushes = 0
    }

    /// Persists best-effort maintenance without changing cache availability.
    /// Failures retain their existing retry semantics and emit only an
    /// operation label publicly; filesystem details stay private in OSLog.
    private func persistIndexBestEffort(
        operation: MaintenanceOperation,
        durable: Bool = true
    ) {
        do {
            try persistIndex(durable: durable)
        } catch {
            reportMaintenanceFailure(operation, error: error)
        }
    }

    private func reportMaintenanceFailure(
        _ operation: MaintenanceOperation,
        error: any Error
    ) {
        maintenanceFailureObserver(operation)
        Self.logger.error(
            "persistent_cache_maintenance_failed operation=\(operation.rawValue, privacy: .public) error=\(String(describing: error), privacy: .private)"
        )
    }

    private func identifier(for key: DiskKey) throws -> String {
        try Self.identifier(for: key, encoder: identifierEncoder)
    }

    private func identifier(for key: DiskKey, varyHeaders: [String: String?]?) throws -> String {
        try Self.identifier(for: key, varyHeaders: varyHeaders, encoder: identifierEncoder)
    }
}
