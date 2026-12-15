import Crypto
import Foundation
import InnoNetwork

public enum ResumableUploadError: Error, Sendable, Equatable {
    case unreadableFile
    case invalidChunkSize
    case invalidServerOffset(Int64)
    case fileChanged
    /// Another invocation owns this upload ID. Retry only after it has finished.
    case uploadAlreadyInProgress
    /// The server no longer knows the upload session, for example because it
    /// expired or was purged. An adapter throws this from
    /// ``ResumableUploadAdapting/probe(sessionIdentifier:request:fileSize:)``;
    /// the engine then discards the checkpoint and uploads the file again in
    /// a new session within the same call. When a session the engine created
    /// in that call is reported expired as well, the engine discards it and
    /// throws this error instead of starting another.
    case sessionExpired
}

/// Durable, credential-free state for a server-negotiated resumable upload.
/// `sessionIdentifier` must be a non-secret lookup identifier, never a bearer URL or token.
public struct ResumableUploadCheckpoint: Codable, Sendable, Equatable {
    public let uploadID: String
    public let sessionIdentifier: String
    public let fileSize: Int64
    public let fileSHA256: String
    public var confirmedOffset: Int64

    public init(
        uploadID: String,
        sessionIdentifier: String,
        fileSize: Int64,
        fileSHA256: String,
        confirmedOffset: Int64
    ) {
        self.uploadID = uploadID
        self.sessionIdentifier = sessionIdentifier
        self.fileSize = fileSize
        self.fileSHA256 = fileSHA256
        self.confirmedOffset = confirmedOffset
    }
}

public protocol ResumableUploadCheckpointStoring: Sendable {
    func load(uploadID: String) async throws -> ResumableUploadCheckpoint?
    func save(_ checkpoint: ResumableUploadCheckpoint) async throws
    func remove(uploadID: String) async throws
}

/// JSON checkpoint store using hashed filenames and atomic replacement.
public actor FileResumableUploadCheckpointStore: ResumableUploadCheckpointStoring {
    private let directory: URL
    private let fileManager: FileManager

    public init(directory: URL, fileManager: FileManager = .default) throws {
        self.directory = directory
        self.fileManager = fileManager
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    public func load(uploadID: String) async throws -> ResumableUploadCheckpoint? {
        let url = fileURL(uploadID: uploadID)
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(ResumableUploadCheckpoint.self, from: Data(contentsOf: url))
    }

    public func save(_ checkpoint: ResumableUploadCheckpoint) async throws {
        let data = try JSONEncoder().encode(checkpoint)
        try data.write(to: fileURL(uploadID: checkpoint.uploadID), options: [.atomic])
    }

    public func remove(uploadID: String) async throws {
        let url = fileURL(uploadID: uploadID)
        if fileManager.fileExists(atPath: url.path) { try fileManager.removeItem(at: url) }
    }

    private func fileURL(uploadID: String) -> URL {
        let digest = SHA256.hash(data: Data(uploadID.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest).appendingPathExtension("json")
    }

    func acquireUploadLease(uploadID: String) throws -> ResumableUploadFileLease {
        try ResumableUploadFileLease(
            directory: directory,
            name: fileURL(uploadID: uploadID).deletingPathExtension().lastPathComponent + ".upload-lock")
    }
}

/// Server-specific protocol adapter. Each method must authenticate independently;
/// credentials are intentionally excluded from persisted checkpoints.
public protocol ResumableUploadAdapting: Sendable {
    func createSession(
        request: URLRequest,
        fileSize: Int64,
        fileSHA256: String
    ) async throws -> String

    /// Returns the next byte offset durably accepted by the server.
    ///
    /// Throw ``ResumableUploadError/sessionExpired`` when the server reports
    /// that the session no longer exists (for example `404` or `410`), so the
    /// engine starts the upload again in a new session instead of failing
    /// every later attempt on the dead one.
    func probe(sessionIdentifier: String, request: URLRequest, fileSize: Int64) async throws -> Int64

    /// Uploads `range` and returns the next byte offset durably accepted by the server.
    func uploadChunk(
        _ data: Data,
        range: Range<Int64>,
        fileSize: Int64,
        sessionIdentifier: String,
        request: URLRequest
    ) async throws -> Int64

    /// Finalizes a fully confirmed session. Implementations must make this
    /// idempotent for the same session and file identity because a completed
    /// remote operation can be retried when local checkpoint cleanup fails.
    func finalize(
        sessionIdentifier: String,
        request: URLRequest,
        fileSize: Int64,
        fileSHA256: String
    ) async throws
}

public struct ResumableUploadResult: Sendable, Equatable {
    public let uploadID: String
    public let sessionIdentifier: String
    public let bytesConfirmed: Int64
    public let fileSHA256: String
}

/// Chunk engine that advances only from offsets explicitly confirmed by the server.
/// Copies share upload-ID ownership and reject overlapping calls. The file store
/// also enforces ownership across engines/processes using the same directory.
/// For custom stores, share one engine (or its copies), or coordinate externally.
public struct ResumableUploadEngine: Sendable {
    public let chunkSize: Int
    private let adapter: any ResumableUploadAdapting
    private let checkpointStore: any ResumableUploadCheckpointStoring
    private let snapshotDirectory: URL
    private let ownership = ResumableUploadOwnership()

    public init(
        chunkSize: Int = 5 * 1024 * 1024,
        adapter: any ResumableUploadAdapting,
        checkpointStore: any ResumableUploadCheckpointStoring
    ) throws {
        guard chunkSize > 0 else { throw ResumableUploadError.invalidChunkSize }
        self.chunkSize = chunkSize
        self.adapter = adapter
        self.checkpointStore = checkpointStore
        self.snapshotDirectory = FileManager.default.temporaryDirectory
    }

    package init(
        chunkSize: Int = 5 * 1024 * 1024,
        adapter: any ResumableUploadAdapting,
        checkpointStore: any ResumableUploadCheckpointStoring,
        snapshotDirectory: URL
    ) throws {
        guard chunkSize > 0 else { throw ResumableUploadError.invalidChunkSize }
        self.chunkSize = chunkSize
        self.adapter = adapter
        self.checkpointStore = checkpointStore
        self.snapshotDirectory = snapshotDirectory
    }

    public func upload(
        id uploadID: String,
        fileURL: URL,
        request: URLRequest,
        progress: (@Sendable (_ confirmedBytes: Int64, _ totalBytes: Int64) async -> Void)? = nil
    ) async throws -> ResumableUploadResult {
        try Task.checkCancellation()
        try await ownership.acquire(uploadID)
        do {
            let result = try await uploadOwned(id: uploadID, fileURL: fileURL, request: request, progress: progress)
            await ownership.release(uploadID)
            return result
        } catch {
            await ownership.release(uploadID)
            throw error
        }
    }

    private func uploadOwned(
        id uploadID: String,
        fileURL: URL,
        request: URLRequest,
        progress: (@Sendable (_ confirmedBytes: Int64, _ totalBytes: Int64) async -> Void)?
    ) async throws -> ResumableUploadResult {
        let lease = try await (checkpointStore as? FileResumableUploadCheckpointStore)?.acquireUploadLease(
            uploadID: uploadID)
        defer { lease?.release() }
        try Task.checkCancellation()
        let snapshot = try await makeFileSnapshot(at: fileURL)
        defer { withExtendedLifetime(snapshot.lease) {} }
        let identity = (size: snapshot.size, sha256: snapshot.sha256)
        try Task.checkCancellation()
        var checkpoint: ResumableUploadCheckpoint
        let createdSession: Bool
        if let stored = try await checkpointStore.load(uploadID: uploadID) {
            guard stored.fileSize == identity.size, stored.fileSHA256 == identity.sha256 else {
                throw ResumableUploadError.fileChanged
            }
            checkpoint = stored
            createdSession = false
        } else {
            checkpoint = try await createCheckpoint(
                uploadID: uploadID,
                request: request,
                fileSize: identity.size,
                fileSHA256: identity.sha256
            )
            createdSession = true
        }

        let probed: Int64
        do {
            probed = try await probeSession(of: checkpoint, request: request)
        } catch ResumableUploadError.sessionExpired where !createdSession {
            // The stored session expired on the server and its checkpoint is
            // gone. Upload the file again in a new session, once per call.
            checkpoint = try await createCheckpoint(
                uploadID: uploadID,
                request: request,
                fileSize: identity.size,
                fileSHA256: identity.sha256
            )
            probed = try await probeSession(of: checkpoint, request: request)
        }
        try Self.validate(offset: probed, fileSize: identity.size)
        checkpoint.confirmedOffset = probed
        try await checkpointStore.save(checkpoint)
        await progress?(probed, identity.size)

        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: snapshot.url) } catch { throw ResumableUploadError.unreadableFile }
        defer { try? handle.close() }

        while checkpoint.confirmedOffset < identity.size {
            try Task.checkCancellation()
            try handle.seek(toOffset: UInt64(checkpoint.confirmedOffset))
            let remaining = identity.size - checkpoint.confirmedOffset
            let count = min(chunkSize, Int(remaining))
            guard let data = try handle.read(upToCount: count), !data.isEmpty else {
                throw ResumableUploadError.unreadableFile
            }
            let start = checkpoint.confirmedOffset
            let range = start..<(start + Int64(data.count))
            try Task.checkCancellation()
            let confirmed = try await adapter.uploadChunk(
                data,
                range: range,
                fileSize: identity.size,
                sessionIdentifier: checkpoint.sessionIdentifier,
                request: request
            )
            try Self.validate(offset: confirmed, fileSize: identity.size)
            guard confirmed > start else { throw ResumableUploadError.invalidServerOffset(confirmed) }
            checkpoint.confirmedOffset = confirmed
            try await checkpointStore.save(checkpoint)
            await progress?(confirmed, identity.size)
        }

        try Task.checkCancellation()
        try await adapter.finalize(
            sessionIdentifier: checkpoint.sessionIdentifier,
            request: request,
            fileSize: identity.size,
            fileSHA256: identity.sha256
        )
        // The server has durably finalized the upload. Local checkpoint
        // cleanup is best-effort so a storage failure cannot turn a completed
        // remote operation into a misleading upload failure.
        try? await checkpointStore.remove(uploadID: uploadID)
        return ResumableUploadResult(
            uploadID: uploadID,
            sessionIdentifier: checkpoint.sessionIdentifier,
            bytesConfirmed: identity.size,
            fileSHA256: identity.sha256
        )
    }

    /// Opens a new server session for the file and persists its checkpoint at
    /// offset zero.
    private func createCheckpoint(
        uploadID: String,
        request: URLRequest,
        fileSize: Int64,
        fileSHA256: String
    ) async throws -> ResumableUploadCheckpoint {
        try Task.checkCancellation()
        let session = try await adapter.createSession(
            request: request,
            fileSize: fileSize,
            fileSHA256: fileSHA256
        )
        let checkpoint = ResumableUploadCheckpoint(
            uploadID: uploadID,
            sessionIdentifier: session,
            fileSize: fileSize,
            fileSHA256: fileSHA256,
            confirmedOffset: 0
        )
        try await checkpointStore.save(checkpoint)
        return checkpoint
    }

    /// Asks the server where the checkpoint's session resumes. A session the
    /// server reports expired can never resume, so its checkpoint is removed
    /// before ``ResumableUploadError/sessionExpired`` propagates.
    private func probeSession(
        of checkpoint: ResumableUploadCheckpoint,
        request: URLRequest
    ) async throws -> Int64 {
        try Task.checkCancellation()
        do {
            return try await adapter.probe(
                sessionIdentifier: checkpoint.sessionIdentifier,
                request: request,
                fileSize: checkpoint.fileSize
            )
        } catch ResumableUploadError.sessionExpired {
            try await checkpointStore.remove(uploadID: checkpoint.uploadID)
            throw ResumableUploadError.sessionExpired
        }
    }

    private static func validate(offset: Int64, fileSize: Int64) throws {
        guard (0...fileSize).contains(offset) else {
            throw ResumableUploadError.invalidServerOffset(offset)
        }
    }

    private struct FileSnapshot {
        let lease: ResumableSnapshotLease
        var url: URL { lease.url }
        let size: Int64
        let sha256: String
    }

    private func makeFileSnapshot(at url: URL) async throws -> FileSnapshot {
        guard url.isFileURL else { throw ResumableUploadError.unreadableFile }
        try Task.checkCancellation()
        let lease = try ResumableSnapshotLease(parent: snapshotDirectory)
        do {
            let source = try FileHandle(forReadingFrom: url)
            let destination = lease.handle
            defer {
                try? source.close()
            }
            var hasher = SHA256()
            var size: Int64 = 0
            while let data = try source.read(upToCount: 1024 * 1024), !data.isEmpty {
                try Task.checkCancellation()
                try destination.write(contentsOf: data)
                hasher.update(data: data)
                size += Int64(data.count)
                await Task.yield()
            }
            try Task.checkCancellation()
            try destination.synchronize()
            let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            return FileSnapshot(lease: lease, size: size, sha256: digest)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ResumableUploadError.unreadableFile
        }
    }
}

/// One reference per engine family, so copying a Sendable engine does not copy
/// the in-flight set. No completed-ID tombstones or unbounded waiter queue.
private actor ResumableUploadOwnership {
    private var active: Set<String> = []

    func acquire(_ id: String) throws {
        try Task.checkCancellation()
        guard active.insert(id).inserted else { throw ResumableUploadError.uploadAlreadyInProgress }
    }

    func release(_ id: String) { active.remove(id) }
}
