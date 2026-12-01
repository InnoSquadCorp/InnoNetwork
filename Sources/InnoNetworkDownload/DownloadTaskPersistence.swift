import Foundation
import InnoNetwork

package actor DownloadTaskPersistence {
    package enum CommitOutcome: String, Codable, Sendable, Equatable {
        case finished
        case abandoned
    }

    package struct CommitMetadata: Codable, Sendable, Equatable {
        package let stagingKey: String
        package let originalRequestURL: URL
        package let currentRequestURL: URL
        package let destinationURL: URL
        package let expectedByteCount: Int64
        package let payloadSHA256: String

        package init(
            stagingKey: String,
            originalRequestURL: URL,
            currentRequestURL: URL,
            destinationURL: URL,
            expectedByteCount: Int64,
            payloadSHA256: String
        ) {
            self.stagingKey = stagingKey
            self.originalRequestURL = originalRequestURL
            self.currentRequestURL = currentRequestURL
            self.destinationURL = destinationURL
            self.expectedByteCount = expectedByteCount
            self.payloadSHA256 = payloadSHA256
        }
    }

    package struct RetryNetworkSnapshot: Codable, Sendable, Equatable {
        package enum Status: String, Codable, Sendable, Equatable {
            case satisfied
            case unsatisfied
            case requiresConnection
        }

        package enum Interface: String, Codable, Sendable, Equatable, Hashable {
            case wifi
            case cellular
            case wiredEthernet
            case loopback
            case other
        }

        package let status: Status
        package let interfaceTypes: Set<Interface>

        package init(_ snapshot: NetworkSnapshot) {
            switch snapshot.status {
            case .satisfied:
                status = .satisfied
            case .unsatisfied:
                status = .unsatisfied
            case .requiresConnection:
                status = .requiresConnection
            }
            interfaceTypes = Set(
                snapshot.interfaceTypes.map { interface in
                    switch interface {
                    case .wifi: .wifi
                    case .cellular: .cellular
                    case .wiredEthernet: .wiredEthernet
                    case .loopback: .loopback
                    case .other: .other
                    }
                })
        }

        package var value: NetworkSnapshot {
            let reachability: NetworkReachabilityStatus =
                switch status {
                case .satisfied: .satisfied
                case .unsatisfied: .unsatisfied
                case .requiresConnection: .requiresConnection
                }
            let interfaces = Set(
                interfaceTypes.map { interface in
                    switch interface {
                    case .wifi: NetworkInterfaceType.wifi
                    case .cellular: NetworkInterfaceType.cellular
                    case .wiredEthernet: NetworkInterfaceType.wiredEthernet
                    case .loopback: NetworkInterfaceType.loopback
                    case .other: NetworkInterfaceType.other
                    }
                })
            return NetworkSnapshot(status: reachability, interfaceTypes: interfaces)
        }
    }

    package struct RetryPlan: Codable, Sendable, Equatable {
        package enum Phase: String, Codable, Sendable, Equatable {
            case waitingForNetwork
            case backoff
        }

        package let phase: Phase
        package let retryNotBefore: Date?
        package let networkBaseline: RetryNetworkSnapshot?
        package let networkWaitDeadline: Date?
        /// Distinguishes this plan from every other one. Two retries that
        /// wait for the same network state with no deadline make plans that
        /// are otherwise equal, so a waiting retry compares the whole plan,
        /// identity included, to tell its own marker from a newer retry's.
        /// `nil` in a plan persisted before plans carried one.
        package let id: UUID?

        package init(
            phase: Phase,
            retryNotBefore: Date? = nil,
            networkBaseline: RetryNetworkSnapshot? = nil,
            networkWaitDeadline: Date? = nil
        ) {
            self.phase = phase
            self.retryNotBefore = retryNotBefore
            self.networkBaseline = networkBaseline
            self.networkWaitDeadline = networkWaitDeadline
            self.id = UUID()
        }

        package static func waitingForNetwork(
            baseline: NetworkSnapshot?,
            deadline: Date?
        ) -> Self {
            Self(
                phase: .waitingForNetwork,
                networkBaseline: baseline.map(RetryNetworkSnapshot.init),
                networkWaitDeadline: deadline
            )
        }

        package static func backoff(retryNotBefore: Date) -> Self {
            Self(phase: .backoff, retryNotBefore: retryNotBefore)
        }
    }

    package enum StartMode: Sendable {
        /// A newly-created logical download. Existing terminal intent is
        /// never reopened by this mode.
        case initial
        /// A retry admitted by the failure coordinator. This is a strict
        /// `retryPending -> active` compare-and-set.
        case automaticRetry
        /// An explicit public retry of a finalized failed task. This is the
        /// only mode allowed to deliberately reopen a terminal checkpoint.
        case manualRetry
    }

    package struct Record: Codable, Sendable {
        package enum Lifecycle: String, Codable, Sendable, Equatable {
            case active
            case pausing
            case paused
            case resuming
            case retryPending
            case committing
            case terminal

            var restoresAsPausedWithoutSystemTask: Bool {
                switch self {
                case .pausing, .paused, .resuming:
                    return true
                case .active, .retryPending, .committing, .terminal:
                    return false
                }
            }
        }

        let id: String
        let url: URL
        let destinationURL: URL
        let resumeData: Data?
        /// Optional for backward decoding of pre-5.0 checkpoints and log
        /// events. A legacy record with resume data is still treated paused.
        let lifecycle: Lifecycle?
        /// Optional for backward decoding. Present only while a retry plan is
        /// durable across suspension/termination.
        let retryCount: Int?
        let totalRetryCount: Int?
        /// Optional for backward decoding. Legacy retryPending records without
        /// a plan retain their historical immediate-retry behavior.
        let retryPlan: RetryPlan?
        /// Optional for backward decoding. Present while a staged completion
        /// is being committed and retained on its terminal checkpoint as
        /// bounded cleanup evidence.
        let commitMetadata: CommitMetadata?
        /// Optional for backward decoding. Terminal commit checkpoints retain
        /// whether the durable journal was installed or explicitly abandoned.
        let commitOutcome: CommitOutcome?

        package init(
            id: String,
            url: URL,
            destinationURL: URL,
            resumeData: Data? = nil,
            lifecycle: Lifecycle? = nil,
            retryCount: Int? = nil,
            totalRetryCount: Int? = nil,
            retryPlan: RetryPlan? = nil,
            commitMetadata: CommitMetadata? = nil,
            commitOutcome: CommitOutcome? = nil
        ) {
            self.id = id
            self.url = url
            self.destinationURL = destinationURL
            self.resumeData = resumeData
            self.lifecycle = lifecycle
            self.retryCount = retryCount
            self.totalRetryCount = totalRetryCount
            self.retryPlan = retryPlan
            self.commitMetadata = commitMetadata
            self.commitOutcome = commitOutcome
        }
    }

    private let store: any DownloadTaskStore

    package init(
        sessionIdentifier: String,
        fileManager: sending FileManager = .default,
        baseDirectoryURL: URL? = nil,
        fsyncPolicy: DownloadConfiguration.PersistenceFsyncPolicy = .onCheckpoint,
        compactionPolicy: DownloadConfiguration.PersistenceCompactionPolicy = .default,
        checkpointDataReader: @escaping @Sendable (Int32) throws -> Data = {
            try AppendLogDownloadTaskStore.readAll(from: $0)
        },
        logFileHandleFactory: @escaping @Sendable (Int32) throws -> FileHandle = {
            FileHandle(fileDescriptor: $0, closeOnDealloc: true)
        },
        fileOperations: AppendLogDownloadTaskStore.FileOperations = .live,
        fsync: @escaping @Sendable (Int32) -> Int32 = Darwin.fsync
    ) throws {
        self.store = try AppendLogDownloadTaskStore(
            sessionIdentifier: sessionIdentifier,
            fileManager: fileManager,
            baseDirectoryURL: baseDirectoryURL,
            fsyncPolicy: fsyncPolicy,
            compactionPolicy: compactionPolicy,
            checkpointDataReader: checkpointDataReader,
            logFileHandleFactory: logFileHandleFactory,
            fileOperations: fileOperations,
            fsync: fsync
        )
    }

    package init(store: any DownloadTaskStore) {
        self.store = store
    }

    package func upsert(id: String, url: URL, destinationURL: URL, resumeData: Data? = nil) async throws {
        try await store.upsert(id: id, url: url, destinationURL: destinationURL, resumeData: resumeData)
    }

    package func beginStart(
        id: String,
        url: URL,
        destinationURL: URL,
        mode: StartMode,
        retryCount: Int,
        totalRetryCount: Int
    ) async throws -> Bool {
        try await store.beginStart(
            id: id,
            url: url,
            destinationURL: destinationURL,
            mode: mode,
            retryCount: retryCount,
            totalRetryCount: totalRetryCount
        )
    }

    package func updateResumeData(
        id: String,
        resumeData: Data?,
        lifecycle: Record.Lifecycle
    ) async throws {
        try await store.updateResumeData(id: id, resumeData: resumeData, lifecycle: lifecycle)
    }

    package func transitionResumeState(
        id: String,
        from expectedLifecycle: Record.Lifecycle?,
        to lifecycle: Record.Lifecycle,
        resumeData: Data?
    ) async throws -> Bool {
        try await transitionResumeState(
            id: id,
            fromAny: [expectedLifecycle],
            to: lifecycle,
            resumeData: resumeData
        )
    }

    /// Moves the record to `lifecycle` when its current phase is any of
    /// `expectedLifecycles`.
    ///
    /// The store checks every candidate in one compare-and-set. Trying them
    /// one write at a time would let another writer move the record between
    /// two writes — a resumed attempt recorded as active while a pause was
    /// looking for it, for example — and refuse every candidate even though
    /// the record was always in one of them.
    package func transitionResumeState(
        id: String,
        fromAny expectedLifecycles: [Record.Lifecycle?],
        to lifecycle: Record.Lifecycle,
        resumeData: Data?
    ) async throws -> Bool {
        try await store.transitionResumeState(
            id: id,
            fromAny: expectedLifecycles,
            to: lifecycle,
            resumeData: resumeData
        )
    }

    /// Makes a retry plan durable in place of an `.active` record or an
    /// earlier `.retryPending` one.
    ///
    /// - Parameter admitsResumingRecord: Whether a `.resuming` record may be
    ///   replaced too. `resume(_:)` starts its attempt before it records the
    ///   attempt as active, so the admission of that attempt's failure can
    ///   still find `.resuming`. A later rewrite of the waiting retry's plan
    ///   uses ``rewriteRetryPlan(id:replacing:with:retryCount:totalRetryCount:resumeData:)``
    ///   instead, because by then any other phase belongs to a newer path.
    package func updateRetryState(
        id: String,
        retryCount: Int,
        totalRetryCount: Int,
        retryPlan: RetryPlan? = nil,
        admitsResumingRecord: Bool = false
    ) async throws -> Bool {
        try await store.updateRetryState(
            id: id,
            retryCount: retryCount,
            totalRetryCount: totalRetryCount,
            retryPlan: retryPlan,
            admitsResumingRecord: admitsResumingRecord
        )
    }

    /// Replaces the plan of a waiting retry's own `.retryPending` marker,
    /// together with its retry counts and resume data.
    ///
    /// - Parameter expectedPlan: The plan the waiting retry is carrying out.
    ///   The write applies only while the record is still `.retryPending`
    ///   with this plan. Any other phase belongs to a pause, a resume, or a
    ///   newer attempt, and a marker with another plan belongs to a newer
    ///   retry; the task id alone cannot tell them apart. Every plan carries
    ///   its own ``RetryPlan/id``, so this holds even when both retries wait
    ///   for the same network state with no deadline.
    /// - Returns: Whether the marker was still this retry's and was rewritten.
    package func rewriteRetryPlan(
        id: String,
        replacing expectedPlan: RetryPlan,
        with retryPlan: RetryPlan,
        retryCount: Int,
        totalRetryCount: Int,
        resumeData: Data?
    ) async throws -> Bool {
        try await store.rewriteRetryPlan(
            id: id,
            replacing: expectedPlan,
            with: retryPlan,
            retryCount: retryCount,
            totalRetryCount: totalRetryCount,
            resumeData: resumeData
        )
    }

    package func beginCommit(
        id: String,
        metadata: CommitMetadata
    ) async throws -> Bool {
        try await store.beginCommit(id: id, metadata: metadata)
    }

    /// Records the finished receipt of the commit whose `.committing` record
    /// carries exactly `metadata`.
    ///
    /// A receipt that is already recorded is written again, so a retry of
    /// the commit establishes its durability when the write that first
    /// recorded it reported a failure.
    ///
    /// - Returns: Whether the record now holds that commit's finished receipt.
    package func finishCommit(
        id: String,
        metadata: CommitMetadata
    ) async throws -> Bool {
        try await store.finishCommit(id: id, metadata: metadata)
    }

    package func abandonCommit(
        id: String,
        metadata: CommitMetadata?
    ) async throws -> Bool {
        try await store.abandonCommit(id: id, metadata: metadata)
    }

    /// Ends the commit whose `.committing` record carries exactly `metadata`
    /// because its journal is being discarded, as a cancellation does.
    ///
    /// The terminal record keeps the metadata and records no outcome. It is
    /// the tombstone a cancellation leaves: restoration removes it together
    /// with the residue under the metadata's staging key and reports
    /// nothing, where an abandoned commit would be reported as failed. A
    /// finished receipt of the same commit, whose write reported a failure,
    /// becomes the same tombstone, so restoration no longer reports the
    /// cancelled task completed, and a tombstone already recorded is written
    /// again, since its first write may have reported a failure.
    ///
    /// - Returns: Whether the record was still that commit's and was ended.
    package func discardCommit(
        id: String,
        metadata: CommitMetadata?
    ) async throws -> Bool {
        try await store.discardCommit(id: id, metadata: metadata)
    }

    package func acknowledgeCommitOutcome(
        id: String,
        metadata: CommitMetadata,
        outcome: CommitOutcome
    ) async throws -> Bool {
        try await store.acknowledgeCommitOutcome(
            id: id,
            metadata: metadata,
            outcome: outcome
        )
    }

    package func markTerminal(id: String) async throws {
        try await store.markTerminal(ids: [id], inserting: [])
    }

    package func markTerminal(task: DownloadTask) async throws {
        try await markTerminal(tasks: [task], ids: [task.id])
    }

    package func markTerminal(ids: Set<String>) async throws {
        try await store.markTerminal(ids: ids, inserting: [])
    }

    package func markTerminal(
        tasks: [DownloadTask],
        ids: Set<String>
    ) async throws {
        var records: [Record] = []
        records.reserveCapacity(tasks.count)
        for task in tasks where ids.contains(task.id) {
            records.append(
                Record(
                    id: task.id,
                    url: task.url,
                    destinationURL: task.destinationURL,
                    lifecycle: .terminal,
                    retryCount: await task.retryCount,
                    totalRetryCount: await task.totalRetryCount
                )
            )
        }
        try await store.markTerminal(ids: ids, inserting: records)
    }

    package func remove(id: String) async throws {
        try await store.remove(id: id)
    }

    /// Bulk remove a set of IDs in a single mutate, taking the directory
    /// lock once and emitting one fsync regardless of `ids.count`. Used by
    /// `DownloadManager.cancelAll()` to avoid the N×lock + N×fsync cost of
    /// looping `remove(id:)` under cancel storms.
    package func remove(ids: Set<String>) async throws {
        guard !ids.isEmpty else { return }
        try await store.remove(ids: ids)
    }

    package func record(forID id: String) async -> Record? {
        await store.record(forID: id)
    }

    package func allRecords() async -> [Record] {
        await store.allRecords()
    }

    package func id(forURL url: URL?) async -> String? {
        await store.id(forURL: url)
    }

    package func prune(keeping ids: Set<String>) async throws {
        try await store.prune(keeping: ids)
    }
}
