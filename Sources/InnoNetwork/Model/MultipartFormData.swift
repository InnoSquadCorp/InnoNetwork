import Foundation
import OSLog
import UniformTypeIdentifiers

public struct MultipartFormData: Sendable {
    public let boundary: String
    /// When `true`, every part's preamble emits a `Content-Length: <bytes>`
    /// header alongside `Content-Disposition`. The default is `false`
    /// because most servers ignore per-part `Content-Length`, the value
    /// must be precomputed for streaming sources, and emitting it can
    /// surprise interceptors that re-encode the body.
    public var includesPartContentLength: Bool
    /// When `true`, ``writeEncodedData(to:)`` calls `synchronize()` on the
    /// destination file handle before closing so the bytes survive an
    /// abrupt power loss between the write and the actual upload. The
    /// default is `false` because the temp file is uploaded immediately
    /// in the same process and the extra fsync is wasteful for that flow.
    public var synchronizesEncodedFile: Bool
    private var parts: [Part]

    public init(
        boundary: String = "InnoNetwork.boundary.\(UUID().uuidString)",
        includesPartContentLength: Bool = false,
        synchronizesEncodedFile: Bool = false
    ) {
        self.boundary = Self.sanitizedBoundary(boundary) ?? "InnoNetwork.boundary.\(UUID().uuidString)"
        self.includesPartContentLength = includesPartContentLength
        self.synchronizesEncodedFile = synchronizesEncodedFile
        self.parts = []
    }

    /// Appends an in-memory part.
    ///
    /// `mimeType` is written verbatim into the `Content-Type` header
    /// after CR/LF/control characters are neutralised. Structural
    /// punctuation (`;`, `=`, `"`) is **not** escaped — passing
    /// `"application/json; charset=utf-8"` deliberately preserves the
    /// `charset` parameter on the wire. The contract is: the caller
    /// owns parameter syntax and quoting, and must not feed untrusted
    /// strings here. CR/LF stripping guards against header-smuggling
    /// regressions but is not a substitute for treating `mimeType` as
    /// trusted input.
    public mutating func append(_ data: Data, name: String, fileName: String? = nil, mimeType: String? = nil) {
        parts.append(Part(source: .data(data), name: name, fileName: fileName, mimeType: mimeType))
    }

    public mutating func append(_ string: String, name: String) {
        // Swift `String` is always valid UTF-8, so `Data(string.utf8)`
        // cannot fail. The previous `string.data(using: .utf8)` returned
        // `Optional<Data>` and silently dropped the part on `nil`, which
        // could only ever happen via a future encoding regression — not
        // a recoverable user error.
        let data = Data(string.utf8)
        parts.append(Part(source: .data(data), name: name, fileName: nil, mimeType: nil))
    }

    public mutating func append(_ value: Int, name: String) {
        append(String(value), name: name)
    }

    /// Appends a numeric form field.
    ///
    /// - Throws: ``NetworkError/configuration(reason:)`` with
    ///   ``NetworkConfigurationFailureReason/invalidRequest(_:)`` when
    ///   `value` is `NaN` or infinite. Such values would otherwise
    ///   serialize as `"nan"` or `"inf"` and silently misrepresent the
    ///   caller's intent on the wire — a strict server typically rejects
    ///   the entire request, while a lenient one accepts a meaningless
    ///   value. Callers must clamp or substitute a sentinel before
    ///   appending.
    public mutating func append(_ value: Double, name: String) throws {
        guard value.isFinite else {
            throw NetworkError.configuration(
                reason: .invalidRequest(
                    "MultipartFormData.append cannot serialize a non-finite Double for field \"\(name)\"."))
        }
        append(String(value), name: name)
    }

    public mutating func append(_ value: Bool, name: String) {
        append(value ? "true" : "false", name: name)
    }

    /// Appends a file by URL without reading its contents.
    ///
    /// File reachability is checked at append time so the encoder fails
    /// fast at the call site instead of swallowing missing files at
    /// encode time. The bytes themselves are streamed later — lazily
    /// into memory by `encode()` or chunk-by-chunk to disk by
    /// ``writeEncodedData(to:)``. Prefer the latter for any payload that
    /// could exceed a few megabytes.
    ///
    /// - Parameters:
    ///   - url: Local file URL.
    ///   - name: Form field name.
    ///   - mimeType: Optional MIME override; otherwise inferred from the
    ///     file extension. The provided string is written verbatim into
    ///     `Content-Type` after CR/LF/control bytes are neutralised —
    ///     `;`/`=`/`"` are **not** escaped, so callers retain control
    ///     over `charset` / `boundary` parameter syntax. Treat this
    ///     parameter as trusted input.
    /// - Throws: ``NetworkError/configuration(reason:)`` with
    ///   ``NetworkConfigurationFailureReason/invalidRequest(_:)`` when the
    ///   URL does not point at a regular readable file.
    public mutating func appendFile(at url: URL, name: String, mimeType: String? = nil) throws {
        guard url.isFileURL else {
            throw NetworkError.configuration(
                reason: .invalidRequest(
                    "MultipartFormData.appendFile expects a file URL; got \(url.scheme ?? "non-file")."
                )
            )
        }
        // `attributesOfItem` surfaces the underlying POSIX/permission error
        // verbatim instead of `fileExists`'s lossy boolean. Callers can
        // therefore distinguish "not found" from "EACCES" / "EISDIR" /
        // "ENOTDIR" — the failure reason is preserved on the underlying
        // `NSError`.
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch {
            throw NetworkError.configuration(
                reason: .invalidRequest(
                    "MultipartFormData.appendFile could not read attributes at \(url.path): \(error.localizedDescription)"
                ))
        }
        let fileType = attributes[.type] as? FileAttributeType
        guard fileType == .typeRegular || fileType == .typeSymbolicLink else {
            throw NetworkError.configuration(
                reason: .invalidRequest(
                    "MultipartFormData.appendFile expects a regular file at \(url.path); got \(fileType?.rawValue ?? "unknown")."
                )
            )
        }
        let fileName = url.lastPathComponent
        let detectedMimeType = mimeType ?? Self.mimeType(for: url.pathExtension)
        parts.append(Part(source: .file(url), name: name, fileName: fileName, mimeType: detectedMimeType))
    }

    /// Returns the encoded multipart body as a single in-memory `Data`.
    ///
    /// Use this for small bodies where memory pressure is not a concern.
    /// For large file uploads, prefer ``writeEncodedData(to:)`` so the
    /// body is streamed chunk-by-chunk to disk and uploaded via
    /// `URLSession.upload(for:fromFile:)`.
    ///
    /// - Parameter maxInMemoryBytes: Upper bound on the size of the
    ///   produced `Data`. The estimator runs first and the call throws
    ///   when the encoded body would exceed this cap, before any source
    ///   files are read. The cap is **also** enforced incrementally while
    ///   writing each part: if a file part has grown between the
    ///   estimator and the read (TOCTOU), or an inline data part was
    ///   miscounted, the running byte total is compared against the cap
    ///   after every part and the encoder throws as soon as the limit is
    ///   crossed. Defaults to 16 MiB; pass a larger value when the
    ///   caller knows the body is bounded, or call
    ///   ``writeEncodedData(to:)`` for unbounded payloads.
    /// - Throws:
    ///   - ``NetworkError/configuration(reason:)`` with
    ///     ``NetworkConfigurationFailureReason/invalidRequest(_:)`` when
    ///     the estimated size or the running byte total exceeds
    ///     `maxInMemoryBytes`.
    ///   - Any I/O error encountered while reading a file part. Earlier
    ///     versions silently skipped unreadable file parts; that masked
    ///     configuration bugs (typoed paths, files removed between
    ///     ``appendFile(at:name:mimeType:)`` and encoding) so reads now
    ///     surface their underlying error to the caller.
    public func encode(maxInMemoryBytes: Int = 16 << 20) throws -> Data {
        let cap = Int64(maxInMemoryBytes)
        let estimated = estimatedEncodedSize
        if estimated > cap {
            throw NetworkError.configuration(
                reason: .invalidRequest(
                    "MultipartFormData.encode produces ~\(estimated) bytes which exceeds the \(maxInMemoryBytes)-byte in-memory cap; use writeEncodedData(to:) for large payloads."
                ))
        }
        var body = Data()
        let boundaryPrefix = "--\(boundary)\r\n"
        let collisionMarker = Self.boundaryCollisionMarker(for: boundary)

        for part in parts {
            let partData: Data
            switch part.source {
            case .data(let data):
                partData = data
                if Self.partContains(collisionMarker, in: data) {
                    throw Self.boundaryCollisionError(boundary: boundary, partName: part.name)
                }
            case .file(let url):
                // Stat the file *before* allocating the buffer so a grown file
                // cannot transiently OOM the process between the estimator and
                // the cap check. `fileSize(at:)` resolves symlinks, matching
                // what `Data(contentsOf:)` actually reads — measuring the link
                // node itself would report its own size and let a symlink
                // pointing at a large target slip past this guard. The post-write check
                // below still catches any delta if the stat and the read
                // disagree (e.g. a file that grew between them).
                if let size = Self.fileSize(at: url) {
                    let projected = Int64(body.count) + size
                    if projected > cap {
                        throw NetworkError.configuration(
                            reason: .invalidRequest(
                                "MultipartFormData.encode would exceed the \(maxInMemoryBytes)-byte in-memory cap: file part at \(url.lastPathComponent) is \(size) bytes; running total would reach \(projected). A file part likely grew between estimation and read."
                            ))
                    }
                }
                partData = try Data(contentsOf: url)
                if Self.partContains(collisionMarker, in: partData) {
                    throw Self.boundaryCollisionError(boundary: boundary, partName: part.name)
                }
            }
            body.append(Data(boundaryPrefix.utf8))
            let contentLength: Int64? = includesPartContentLength ? Int64(partData.count) : nil
            body.append(part.headerData(contentLength: contentLength))
            body.append(partData)
            body.append(Data("\r\n".utf8))
            if Int64(body.count) > cap {
                throw NetworkError.configuration(
                    reason: .invalidRequest(
                        "MultipartFormData.encode exceeded the \(maxInMemoryBytes)-byte in-memory cap after writing \(body.count) bytes; a part likely grew between the estimate and the read."
                    ))
            }
        }

        body.append(Data("--\(boundary)--\r\n".utf8))
        if Int64(body.count) > cap {
            throw NetworkError.configuration(
                reason: .invalidRequest(
                    "MultipartFormData.encode finalised at \(body.count) bytes which exceeds the \(maxInMemoryBytes)-byte in-memory cap."
                ))
        }
        return body
    }

    /// Streams the encoded multipart body to a file on disk, reading file
    /// parts in 64 KiB chunks so peak memory stays bounded regardless of
    /// the source file's size.
    ///
    /// This method performs synchronous disk I/O and may block its caller for
    /// large bodies. Invoke it from a background context rather than from
    /// `MainActor` or latency-sensitive structured tasks.
    ///
    /// If a write fails, the destination may be left partially written.
    /// Callers should remove the temporary file before retrying or surfacing
    /// the failure, typically with `defer { try? FileManager.default.removeItem(at: fileURL) }`.
    ///
    /// - Parameter fileURL: Destination URL. Any existing file at this
    ///   location is overwritten. The caller is responsible for placing the
    ///   destination on a writable volume — typically the temp directory.
    /// - Throws: Any I/O error encountered while opening the destination
    ///   file or reading source files.
    public func writeEncodedData(to fileURL: URL) throws {
        let manager = FileManager.default
        if manager.fileExists(atPath: fileURL.path) {
            try manager.removeItem(at: fileURL)
        }
        manager.createFile(atPath: fileURL.path, contents: nil, attributes: nil)
        let handle = try FileHandle(forWritingTo: fileURL)

        // Manual close handling: `defer { try? handle.close() }` would
        // swallow disk-full or fsync errors detected at flush time, so
        // close explicitly on the success path and best-effort on
        // failure (after the original error has been captured).
        do {
            try writeBody(to: handle)
            if synchronizesEncodedFile {
                try handle.synchronize()
            }
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
    }

    /// Encodes the form into a temporary file, invokes `body` with the
    /// file's URL, and removes the temporary file before returning —
    /// regardless of whether encoding failed or `body` returned normally
    /// or threw.
    ///
    /// `writeEncodedData(to:)` leaves cleanup to the caller, which is
    /// the right contract for the network executor (it hands the
    /// staged file to URLSession and disposes of it after the upload
    /// completes). For ad-hoc callers — tests, scripts, one-off
    /// inspection — that ergonomics is a footgun: a thrown error or
    /// an early `return` from the block strands the staged bytes in
    /// `NSTemporaryDirectory()` indefinitely. This helper closes that
    /// gap by tying the file's lifetime to the block.
    ///
    /// The temporary file is created via
    /// `FileManager.default.url(for: .itemReplacementDirectory, ...)`
    /// to land on the same volume as `inheritingDirectoryFrom`, so the
    /// eventual `URLSession` move (which only succeeds within a single
    /// volume) does not have to cross filesystems. When the inheritance
    /// URL is `nil` the file is placed in `NSTemporaryDirectory()`.
    ///
    /// - Parameters:
    ///   - inheritingDirectoryFrom: A URL whose containing volume the
    ///     staged file should share. Pass the eventual upload
    ///     destination, or `nil` to use `NSTemporaryDirectory()`.
    ///   - body: Receives the URL of the encoded file. The file is
    ///     readable until `body` returns; do not retain the URL beyond
    ///     the call.
    /// - Returns: The value returned by `body`.
    /// - Throws: Any error thrown by `writeEncodedData(to:)` or by
    ///   `body`. Cleanup failures from `FileManager.removeItem` are
    ///   swallowed because they would otherwise mask the caller's
    ///   primary error.
    public func withEncodedData<R>(
        inheritingDirectoryFrom: URL? = nil,
        _ body: (URL) throws -> R
    ) throws -> R {
        let manager = FileManager.default
        let baseDirectory: URL
        let createdReplacementDirectory: Bool
        if let inheritingDirectoryFrom {
            do {
                baseDirectory = try manager.url(
                    for: .itemReplacementDirectory,
                    in: .userDomainMask,
                    appropriateFor: inheritingDirectoryFrom,
                    create: true
                )
                createdReplacementDirectory = true
            } catch {
                baseDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                createdReplacementDirectory = false
            }
        } else {
            baseDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            createdReplacementDirectory = false
        }
        let stagedURL = baseDirectory.appendingPathComponent(
            "InnoNetwork.multipart.\(UUID().uuidString)",
            isDirectory: false
        )
        // Registered before the write: a write that fails part-way, such
        // as a file part that changed while it was read, leaves partial
        // bytes that must not outlive the call either.
        defer {
            try? manager.removeItem(at: stagedURL)
            if createdReplacementDirectory {
                try? manager.removeItem(at: baseDirectory)
            }
        }
        try writeEncodedData(to: stagedURL)
        return try body(stagedURL)
    }

    private func writeBody(to handle: FileHandle) throws {
        let boundaryPrefix = Data("--\(boundary)\r\n".utf8)
        let crlf = Data("\r\n".utf8)
        let chunkSize = 64 * 1024
        let collisionMarker = Self.boundaryCollisionMarker(for: boundary)

        for part in parts {
            try handle.write(contentsOf: boundaryPrefix)
            let contentLength: Int64?
            if includesPartContentLength {
                switch part.source {
                case .data(let data):
                    contentLength = Int64(data.count)
                case .file(let url):
                    // Follow symlinks so the header matches the bytes the
                    // file handle below actually streams.
                    contentLength = Self.fileSize(at: url)
                }
            } else {
                contentLength = nil
            }
            try handle.write(contentsOf: part.headerData(contentLength: contentLength))

            switch part.source {
            case .data(let data):
                if Self.partContains(collisionMarker, in: data) {
                    throw Self.boundaryCollisionError(boundary: boundary, partName: part.name)
                }
                try handle.write(contentsOf: data)
            case .file(let url):
                let source = try FileHandle(forReadingFrom: url)
                defer { try? source.close() }
                // Maintain a tail-overlap so the boundary marker can be
                // detected even when it straddles two consecutive chunks.
                var tail = Data()
                let overlap = collisionMarker.count - 1
                var streamedByteCount: Int64 = 0
                while true {
                    let chunk = try source.read(upToCount: chunkSize) ?? Data()
                    if chunk.isEmpty { break }
                    var window = tail
                    window.append(chunk)
                    if Self.partContains(collisionMarker, in: window) {
                        throw Self.boundaryCollisionError(boundary: boundary, partName: part.name)
                    }
                    try handle.write(contentsOf: chunk)
                    streamedByteCount += Int64(chunk.count)
                    if window.count > overlap {
                        tail = window.suffix(overlap)
                    } else {
                        tail = window
                    }
                }
                // The header was written from the file's size before it was
                // read. A file that changed in between would leave a part
                // whose announced length is not its length.
                if let contentLength, streamedByteCount != contentLength {
                    throw NetworkError.configuration(
                        reason: .invalidRequest(
                            "MultipartFormData file part at \(url.lastPathComponent) changed while it was encoded: its Content-Length announces \(contentLength) bytes but \(streamedByteCount) were read."
                        ))
                }
            }
            try handle.write(contentsOf: crlf)
        }

        try handle.write(contentsOf: Data("--\(boundary)--\r\n".utf8))
    }

    /// The `Content-Type` value that announces ``boundary``.
    ///
    /// RFC 2046 lets a boundary contain `(`, `)`, `,`, `/`, `:`, `=` and `?`,
    /// which are not HTTP token characters, so such a boundary is written as
    /// a quoted string (`boundary="a:b"`). A boundary made only of token
    /// characters, like the default one, is written as is.
    public var contentTypeHeader: String {
        "multipart/form-data; boundary=\(Self.boundaryParameterValue(boundary))"
    }

    /// Quotes `boundary` unless every character is an RFC 9110 token
    /// character. The initializer keeps only RFC 2046 boundary characters,
    /// none of which is `"` or `\`, so quoting never needs escapes.
    static func boundaryParameterValue(_ boundary: String) -> String {
        boundary.unicodeScalars.allSatisfy(isHTTPTokenScalar) ? boundary : "\"\(boundary)\""
    }

    private static func isHTTPTokenScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A:
            return true
        // ! # $ % & ' * + - . ^ _ ` | ~
        case 0x21, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2A, 0x2B, 0x2D, 0x2E, 0x5E, 0x5F, 0x60, 0x7C, 0x7E:
            return true
        default:
            return false
        }
    }

    /// Estimated encoded size in bytes, used by the executor to decide whether
    /// to keep the body in memory or stream it to disk.
    ///
    /// For data parts the size is exact. For file parts the size is read from
    /// the file's attributes after resolving symbolic links, so it describes
    /// the target that is actually read. If metadata lookup fails, the estimator
    /// returns `Int64.max` so the executor unconditionally prefers the
    /// streaming upload path. (The previous `Int64.max / 4` sentinel was
    /// large enough to defeat the in-memory threshold but small enough that
    /// summing several unreadable parts could still overflow back into the
    /// in-memory branch.) The per-part headers and boundary frame are
    /// accounted for so the result is a tight upper bound when all file
    /// metadata is available.
    public var estimatedEncodedSize: Int64 {
        let boundaryLine = "--\(boundary)\r\n".utf8.count
        let trailingBoundary = "--\(boundary)--\r\n".utf8.count
        let crlf = "\r\n".utf8.count

        var total: Int64 = Int64(trailingBoundary)
        func add(_ value: Int64) {
            let added = total.addingReportingOverflow(value)
            total = added.overflow ? Int64.max : added.partialValue
        }

        for part in parts {
            add(Int64(boundaryLine))
            let partSize: Int64
            switch part.source {
            case .data(let data):
                partSize = Int64(data.count)
            case .file(let url):
                if let size = Self.fileSize(at: url) {
                    partSize = size
                } else {
                    return Int64.max
                }
            }
            let contentLength: Int64? = includesPartContentLength ? partSize : nil
            add(Int64(part.headerData(contentLength: contentLength).count))
            add(partSize)
            add(Int64(crlf))
        }
        return total
    }

    /// Size of the file a part streams, following symbolic links.
    ///
    /// `FileManager.attributesOfItem(atPath:)` and `URLResourceValues`
    /// both describe a symlink node itself, so on the link's own path they
    /// report the link's size rather than the target's. Resolving the path
    /// first measures the file that `Data(contentsOf:)` and
    /// `FileHandle(forReadingFrom:)` actually read. The lookup is not cached,
    /// so a file that changed since an earlier call is measured afresh.
    static func fileSize(at url: URL) -> Int64? {
        let resolvedPath = url.resolvingSymlinksInPath().path
        let attributes = try? FileManager.default.attributesOfItem(atPath: resolvedPath)
        return (attributes?[.size] as? NSNumber)?.int64Value
    }

    static func mimeType(for pathExtension: String) -> String {
        // UTType is available on every platform InnoNetwork ships against
        // (iOS 16+, macOS 14+, tvOS 16+, watchOS 9+, visionOS 1+), so it
        // can replace the hand-curated extension table without an
        // availability shim. The fallback matches the previous default of
        // application/octet-stream for unknown extensions.
        UTType(filenameExtension: pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }

    private static func sanitizedBoundary(_ boundary: String) -> String? {
        var sanitized = ""
        sanitized.reserveCapacity(min(boundary.count, 70))
        var containsAllowedScalar = false

        for scalar in boundary.unicodeScalars {
            guard sanitized.count < 70 else { break }
            if isAllowedBoundaryScalar(scalar) {
                sanitized.unicodeScalars.append(scalar)
                containsAllowedScalar = true
            } else if sanitized.last != "-" {
                sanitized.append("-")
            }
        }

        return containsAllowedScalar ? sanitized : nil
    }

    private static func isAllowedBoundaryScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A:
            return true
        case 0x27, 0x28, 0x29, 0x2B, 0x2C, 0x2D, 0x2E, 0x2F, 0x3A, 0x3D, 0x3F, 0x5F:
            return true
        default:
            return false
        }
    }

    /// The byte sequence that would let a part body terminate or interleave
    /// the multipart frame: `\r\n--<boundary>`. Detecting this inside a
    /// part means the chosen boundary is unsafe — the receiver would see
    /// the part body close itself prematurely and treat the next bytes
    /// as headers of a fabricated part.
    static func boundaryCollisionMarker(for boundary: String) -> Data {
        Data("\r\n--\(boundary)".utf8)
    }

    static func partContains(_ marker: Data, in payload: Data) -> Bool {
        guard !marker.isEmpty, payload.count >= marker.count else { return false }
        return payload.range(of: marker) != nil
    }

    static func boundaryCollisionError(boundary: String, partName: String) -> NetworkError {
        NetworkError.configuration(
            reason: .invalidRequest(
                "MultipartFormData detected the boundary token '\(boundary)' inside the body of part '\(partName)'. The boundary must not appear in any part. Construct the form with the default initializer to receive an auto-generated random boundary, or pick a longer/more-unique boundary string."
            ))
    }
}


extension MultipartFormData {
    struct Part: Sendable {
        let source: Source
        let name: String
        let fileName: String?
        let mimeType: String?

        func headerData(contentLength: Int64? = nil) -> Data {
            // For non-ASCII field names, emit both the legacy `name=`
            // (with non-ASCII collapsed to `_`) and an RFC 5987
            // `name*=UTF-8''<percent>` companion so receivers that
            // understand the extended syntax can decode the original UTF-8
            // bytes. The `name=` ASCII fallback alone is ambiguous when
            // multiple non-ASCII parts collide on `_`.
            //
            // Interop note: RFC 7578 (multipart/form-data) does NOT
            // standardize `name*=` — only RFC 6266's `filename*=` is widely
            // interoperable. Most lenient parsers ignore the unknown
            // parameter and fall back to `name=`; strict implementations
            // could in theory reject it. In practice common stacks
            // (Express/multer, Spring, Rails, ASP.NET) tolerate it. Callers
            // who must target a strict parser can keep field names ASCII
            // to suppress emission. The companion is only added when the
            // name actually contains non-ASCII scalars; pure-ASCII names
            // keep wire-format unchanged.
            // Normalise once at the boundary so the ASCII fallback,
            // `requiresExtendedFilename` decision, and `filename*` /
            // `name*` payload all see the same scalar sequence. Without
            // this, APFS-style NFD inputs would route through one form
            // for the ASCII fallback (where every combining mark
            // collapses to `_`) and a *different* NFC form for the
            // extended companion produced by `rfc5987EncodedFilename`,
            // leaving the two parameters describing visually distinct
            // names for the same upload.
            let normalizedName = name.precomposedStringWithCanonicalMapping
            let asciiName = Self.asciiFallbackFilename(normalizedName)
            var disposition = "Content-Disposition: form-data; name=\"\(asciiName)\""
            if Self.requiresExtendedFilename(normalizedName) {
                disposition += "; name*=UTF-8''\(Self.rfc5987EncodedFilename(normalizedName))"
            }
            if let fileName {
                let normalizedFileName = fileName.precomposedStringWithCanonicalMapping
                let asciiFallback = Self.asciiFallbackFilename(normalizedFileName)
                disposition += "; filename=\"\(asciiFallback)\""
                if Self.requiresExtendedFilename(normalizedFileName) {
                    disposition += "; filename*=UTF-8''\(Self.rfc5987EncodedFilename(normalizedFileName))"
                }
            }
            disposition += "\r\n"
            var data = Data(disposition.utf8)
            if let mimeType {
                data.append(Data("Content-Type: \(Self.escapedHeaderValue(mimeType))\r\n".utf8))
            }
            if let contentLength {
                data.append(Data("Content-Length: \(contentLength)\r\n".utf8))
            }
            data.append(Data("\r\n".utf8))
            return data
        }

        /// Detects whether the filename contains any byte that the legacy
        /// ASCII `filename` parameter cannot represent verbatim. RFC 6266
        /// §4.3 directs senders to additionally emit `filename*` (RFC 5987)
        /// in that case so receivers that understand the extended syntax
        /// can decode the original UTF-8 bytes.
        static func requiresExtendedFilename(_ value: String) -> Bool {
            !value.unicodeScalars.allSatisfy { $0.value <= 0x7F }
        }

        /// Builds the RFC 5987 `value-chars` representation of the filename:
        /// each byte that is not in the unreserved set gets percent-encoded.
        ///
        /// Filenames arriving from different sources can use different
        /// Unicode normalisation forms — APFS yields NFD-decomposed
        /// paths (`e` + combining acute) while pasteboards and most
        /// user-typed names use NFC-precomposed scalars (`é` as a
        /// single scalar). Emitting the raw UTF-8 would mean two
        /// uploads of the *same* user-facing filename produce different
        /// `filename*` byte streams, which downstream key-based dedup
        /// (e.g. S3 `Content-MD5`, object storage idempotency keys)
        /// treats as distinct objects. Normalise to NFC up front so the
        /// wire representation is stable regardless of the host
        /// filesystem's chosen form, and so any surrogate/combining
        /// sequence resolves to its canonical composition before
        /// percent-encoding.
        static func rfc5987EncodedFilename(_ value: String) -> String {
            let normalized = value.precomposedStringWithCanonicalMapping
            var encoded = ""
            for byte in normalized.utf8 {
                if Self.isRFC5987Unreserved(byte) {
                    encoded.append(Character(UnicodeScalar(byte)))
                } else {
                    encoded += percentEscape(UInt32(byte))
                }
            }
            return encoded
        }

        /// Produces the ASCII fallback that goes in the legacy `filename`
        /// parameter. Non-ASCII scalars collapse to `_` so the parameter
        /// survives intermediaries that strip the extended `filename*`
        /// counterpart, while CR/LF/quote/backslash continue to use the
        /// existing percent-encoded escapes.
        static func asciiFallbackFilename(_ value: String) -> String {
            var sanitized = ""
            for scalar in value.unicodeScalars {
                if scalar.value > 0x7F {
                    sanitized.append("_")
                } else {
                    sanitized.unicodeScalars.append(scalar)
                }
            }
            return escapedHeaderParameter(sanitized)
        }

        private static func isRFC5987Unreserved(_ byte: UInt8) -> Bool {
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A:
                return true
            case 0x21, 0x23, 0x24, 0x26, 0x2B, 0x2D, 0x2E, 0x5E, 0x5F, 0x60, 0x7C, 0x7E:
                return true
            default:
                return false
            }
        }

        private static func escapedHeaderParameter(_ value: String) -> String {
            var escaped = ""
            escaped.reserveCapacity(value.utf8.count)

            for scalar in value.unicodeScalars {
                switch scalar.value {
                case 0x22:
                    escaped += "%22"
                case 0x5C:
                    escaped += "%5C"
                case 0x0A:
                    escaped += "%0A"
                case 0x0D:
                    escaped += "%0D"
                case 0x00...0x1F, 0x7F:
                    escaped += percentEscape(scalar.value)
                default:
                    escaped.unicodeScalars.append(scalar)
                }
            }

            return escaped
        }

        /// Neutralises CR/LF/control bytes in a header *value* so a part's
        /// MIME type cannot terminate the field early or smuggle a sibling
        /// header. Parameter syntax (`;`, `=`, `"`) and non-ASCII bytes
        /// pass through unchanged — the public `append(... mimeType:)`
        /// surfaces document that callers own quoting and must not pass
        /// untrusted strings here. The function is therefore a defensive
        /// floor against regression, not full RFC 7231 §3.1.1
        /// `media-type` validation.
        private static func escapedHeaderValue(_ value: String) -> String {
            var escaped = ""
            escaped.reserveCapacity(value.utf8.count)

            for scalar in value.unicodeScalars {
                switch scalar.value {
                case 0x0A:
                    escaped += "%0A"
                case 0x0D:
                    escaped += "%0D"
                case 0x00...0x1F, 0x7F:
                    escaped += percentEscape(scalar.value)
                default:
                    escaped.unicodeScalars.append(scalar)
                }
            }

            return escaped
        }

        private static func percentEscape(_ value: UInt32) -> String {
            let hex = String(value, radix: 16, uppercase: true)
            return "%" + String(repeating: "0", count: max(0, 2 - hex.count)) + hex
        }
    }

    enum Source: Sendable {
        case data(Data)
        case file(URL)
    }
}
