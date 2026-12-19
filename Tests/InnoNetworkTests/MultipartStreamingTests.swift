import Foundation
@_spi(GeneratedClientSupport) import InnoNetwork
import Testing

@testable import InnoNetwork

@Suite("Multipart Streaming Tests")
struct MultipartStreamingTests {

    @Test("writeEncodedData produces the same bytes as encode()")
    func writeMatchesEncodeForDataParts() throws {
        var formData = MultipartFormData(boundary: "fixed-boundary")
        formData.append("alice", name: "user")
        formData.append(
            Data("payload-bytes".utf8), name: "blob", fileName: "blob.bin", mimeType: "application/octet-stream")

        let inMemory = try formData.encode()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "multipart-stream-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: url) }
        try formData.writeEncodedData(to: url)

        let onDisk = try Data(contentsOf: url)
        #expect(onDisk == inMemory)
    }

    @Test("Multipart header parameters escape quotes and CRLF")
    func headerParametersEscapeUnsafeCharacters() throws {
        var formData = MultipartFormData(boundary: "escape-boundary")
        formData.append(
            Data("payload".utf8),
            name: "field\"\r\nInjected-Header: yes\\",
            fileName: "avatar\"\r\nInjected-File: yes\\.png",
            mimeType: "text/plain\r\nInjected-Mime: yes"
        )

        let encoded = try #require(String(data: try formData.encode(), encoding: .utf8))
        #expect(encoded.contains(#"name="field%22%0D%0AInjected-Header: yes%5C""#))
        #expect(encoded.contains(#"filename="avatar%22%0D%0AInjected-File: yes%5C.png""#))
        #expect(encoded.contains("Content-Type: text/plain%0D%0AInjected-Mime: yes"))
        #expect(!encoded.contains("\r\nInjected-Header: yes"))
        #expect(!encoded.contains("\r\nInjected-File: yes"))
        #expect(!encoded.contains("\r\nInjected-Mime: yes"))

        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "multipart-escape-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: url) }
        try formData.writeEncodedData(to: url)

        let onDisk = try #require(String(data: try Data(contentsOf: url), encoding: .utf8))
        #expect(onDisk == encoded)
    }

    @Test("Custom multipart boundary is sanitized before headers and delimiters")
    func customBoundarySanitizesUnsafeCharacters() throws {
        var formData = MultipartFormData(boundary: "safe\r\nInjected: yes")
        formData.append("value", name: "field")

        #expect(!formData.boundary.contains("\r"))
        #expect(!formData.boundary.contains("\n"))
        #expect(formData.boundary.count <= 70)
        #expect(!formData.contentTypeHeader.contains("\r\nInjected"))

        let encoded = try #require(String(data: try formData.encode(), encoding: .utf8))
        #expect(encoded.contains("--\(formData.boundary)\r\n"))
        #expect(!encoded.contains("\r\nInjected"))
    }

    @Test("writeEncodedData streams a file part without loading it whole")
    func writeStreamsFileParts() throws {
        let sourceURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "multipart-source-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: sourceURL) }
        // Write a 256 KiB file so the streaming path runs through multiple
        // 64 KiB chunks; the assertion just compares byte-for-byte equality.
        let payload = Data(repeating: 0x41, count: 256 * 1024)
        try payload.write(to: sourceURL)

        var formData = MultipartFormData(boundary: "stream-boundary")
        try formData.appendFile(at: sourceURL, name: "file", mimeType: "application/octet-stream")

        let outURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "multipart-out-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: outURL) }
        try formData.writeEncodedData(to: outURL)

        let onDisk = try Data(contentsOf: outURL)
        // The encoded body must contain the original payload verbatim.
        #expect(onDisk.range(of: payload) != nil)
        // Boundary delimiters must wrap the part on both sides.
        #expect(String(data: onDisk, encoding: .utf8)?.contains("--stream-boundary") == true)
        #expect(String(data: onDisk, encoding: .utf8)?.contains("--stream-boundary--") == true)
    }

    @Test("appendFile fails fast when the source file does not exist")
    func appendFileRejectsMissingFile() throws {
        let missingURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "multipart-missing-\(UUID().uuidString).bin")

        var formData = MultipartFormData(boundary: "defer-boundary")
        #expect(throws: NetworkError.self) {
            try formData.appendFile(at: missingURL, name: "file", mimeType: "text/plain")
        }
    }

    @Test("encode/writeEncodedData surface file read failures rather than silently skipping")
    func fileReadFailureIsSurfaced() throws {
        let sourceURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "multipart-defer-\(UUID().uuidString).bin")
        try Data("hello".utf8).write(to: sourceURL)

        var formData = MultipartFormData(boundary: "defer-boundary")
        try formData.appendFile(at: sourceURL, name: "file", mimeType: "text/plain")

        // Remove the source between append and encode. Earlier versions
        // silently skipped the part inside encode(); the contract now
        // surfaces the underlying read failure to the caller.
        try FileManager.default.removeItem(at: sourceURL)

        #expect(throws: (any Error).self) {
            _ = try formData.encode()
        }

        let outURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "multipart-defer-out-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: outURL) }
        #expect(throws: (any Error).self) {
            try formData.writeEncodedData(to: outURL)
        }
    }

    @Test("withEncodedData removes its staged file when encoding fails")
    func withEncodedDataRemovesStagedFileWhenEncodingFails() throws {
        let manager = FileManager.default
        let temporaryDirectory = NSTemporaryDirectory()
        func stagedFiles() throws -> Set<String> {
            let names = try manager.contentsOfDirectory(atPath: temporaryDirectory)
            return Set(names.filter { $0.hasPrefix("InnoNetwork.multipart.") })
        }

        // The part carries the boundary delimiter, so encoding fails after
        // the staged file was created and partly written.
        var formData = MultipartFormData(boundary: "staged-boundary")
        formData.append(Data("before\r\n--staged-boundary\r\nafter".utf8), name: "part")

        let before = try stagedFiles()
        #expect(throws: NetworkError.self) {
            try formData.withEncodedData { _ in
                Issue.record("body must not run when encoding fails")
            }
        }
        #expect(try stagedFiles().subtracting(before).isEmpty)
    }

    @Test("Existing append(Data:name:) APIs still produce identical encode() output")
    @MainActor
    func dataAppendKeepsEncodeOutputStable() throws {
        var formData = MultipartFormData(boundary: "compat-boundary")
        formData.append("Alice", name: "user")
        formData.append(42, name: "count")
        formData.append(true, name: "active")

        let encoded = try formData.encode()
        let asString = String(data: encoded, encoding: .utf8) ?? ""
        #expect(asString.contains("name=\"user\""))
        #expect(asString.contains("Alice"))
        #expect(asString.contains("name=\"count\""))
        #expect(asString.contains("42"))
        #expect(asString.contains("name=\"active\""))
        #expect(asString.contains("true"))
        #expect(asString.contains("--compat-boundary--"))
    }

    // MARK: - estimatedEncodedSize

    @Test("estimatedEncodedSize matches encode().count for data-only parts")
    func estimatedSizeMatchesEncodeForDataParts() throws {
        var formData = MultipartFormData(boundary: "size-boundary")
        formData.append("Alice", name: "user")
        formData.append(
            Data(repeating: 0xAB, count: 1024), name: "blob", fileName: "blob.bin", mimeType: "application/octet-stream"
        )

        // estimatedEncodedSize should not be expensive (no bytes are read from
        // the data source twice) but must match the actual encoded length.
        let encoded = try formData.encode()
        #expect(Int64(encoded.count) == formData.estimatedEncodedSize)
    }

    @Test("estimatedEncodedSize accounts for file parts via FileManager attributes")
    func estimatedSizeIncludesFileBytes() throws {
        let tempDir = FileManager.default.temporaryDirectory
        let fileURL = tempDir.appendingPathComponent("estimated-\(UUID().uuidString).bin")
        let payload = Data(repeating: 0xCD, count: 4096)
        try payload.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        var formData = MultipartFormData(boundary: "size-file-boundary")
        try formData.appendFile(at: fileURL, name: "doc")

        // Encoder may stream the file at encode() time, so we compare the
        // estimator against the streaming-encode count to avoid loading the
        // file twice in the assertion.
        let streamedURL = tempDir.appendingPathComponent("written-\(UUID().uuidString).bin")
        try formData.writeEncodedData(to: streamedURL)
        defer { try? FileManager.default.removeItem(at: streamedURL) }
        let streamedSize = try Data(contentsOf: streamedURL).count

        #expect(Int64(streamedSize) == formData.estimatedEncodedSize)
    }
}


// MARK: - MultipartUploadStrategy

@Suite("Multipart Upload Strategy Tests")
struct MultipartUploadStrategyTests {

    private struct InMemoryUpload: MultipartAPIDefinition {
        typealias APIResponse = EmptyResponse
        let multipartFormData: MultipartFormData
        var method: HTTPMethod { .post }
        var path: String { "/upload" }
        var sessionAuthentication: SessionAuthentication { .anonymous }
        var uploadStrategy: MultipartUploadStrategy { .inMemory(maxBytes: 16 << 20) }
    }

    private struct AlwaysStreamUpload: MultipartAPIDefinition {
        typealias APIResponse = EmptyResponse
        let multipartFormData: MultipartFormData
        var method: HTTPMethod { .post }
        var path: String { "/upload" }
        var sessionAuthentication: SessionAuthentication { .anonymous }
        var uploadStrategy: MultipartUploadStrategy { .alwaysStream }
    }

    private struct ThresholdUpload: MultipartAPIDefinition {
        typealias APIResponse = EmptyResponse
        let multipartFormData: MultipartFormData
        let threshold: Int64
        var method: HTTPMethod { .post }
        var path: String { "/upload" }
        var sessionAuthentication: SessionAuthentication { .anonymous }
        var uploadStrategy: MultipartUploadStrategy { .streamingThreshold(bytes: threshold) }
    }

    private static func makeFormData() -> MultipartFormData {
        var formData = MultipartFormData(boundary: "strategy-boundary")
        formData.append("Alice", name: "user")
        return formData
    }

    @Test(".inMemory(maxBytes:) strategy produces RequestPayload.data")
    func inMemoryProducesData() throws {
        let executable = MultipartSingleRequestExecutable(base: InMemoryUpload(multipartFormData: Self.makeFormData()))
        let payload = try executable.makePayload()
        switch payload {
        case .data: break
        default: Issue.record("Expected .data for .inMemory strategy, got \(payload)")
        }
    }

    @Test(".inMemory(maxBytes:) throws when running encoded size exceeds the cap")
    func inMemoryThrowsWhenCapExceeded() throws {
        var formData = MultipartFormData(boundary: "cap-boundary")
        // 4 parts × 1 KiB = ~4 KiB of payload (plus headers/boundaries),
        // safely above a 1 KiB cap.
        for index in 0..<4 {
            formData.append(Data(repeating: 0x41, count: 1024), name: "blob-\(index)")
        }
        struct CappedUpload: MultipartAPIDefinition {
            typealias APIResponse = EmptyResponse
            let multipartFormData: MultipartFormData
            var method: HTTPMethod { .post }
            var path: String { "/upload" }
            var sessionAuthentication: SessionAuthentication { .anonymous }
            var uploadStrategy: MultipartUploadStrategy { .inMemory(maxBytes: 1024) }
        }
        let executable = MultipartSingleRequestExecutable(
            base: CappedUpload(multipartFormData: formData)
        )
        do {
            _ = try executable.makePayload()
            Issue.record("Expected makePayload to throw because the body exceeds the 1 KiB cap")
        } catch let error as NetworkError {
            guard case .configuration(reason: .invalidRequest(let message)) = error else {
                Issue.record("Expected .configuration(.invalidRequest), got \(error)")
                return
            }
            #expect(message.contains("1024"))
        }
    }

    @Test(".alwaysStream produces RequestPayload.temporaryFileURL pointing at a writable temp file")
    func alwaysStreamProducesFileURL() throws {
        let executable = MultipartSingleRequestExecutable(
            base: AlwaysStreamUpload(multipartFormData: Self.makeFormData()))
        let payload = try executable.makePayload()
        switch payload {
        case .temporaryFileURL(let url, let contentType):
            #expect(FileManager.default.fileExists(atPath: url.path))
            #expect(contentType.hasPrefix("multipart/form-data; boundary="))
            try? FileManager.default.removeItem(at: url)
        default:
            Issue.record("Expected .temporaryFileURL for .alwaysStream strategy, got \(payload)")
        }
    }

    @Test(".streamingThreshold uses .data when body is below the threshold")
    func thresholdBelowKeepsInMemory() throws {
        let executable = MultipartSingleRequestExecutable(
            base: ThresholdUpload(
                multipartFormData: Self.makeFormData(),
                threshold: 1_000_000
            )
        )
        let payload = try executable.makePayload()
        switch payload {
        case .data: break
        default: Issue.record("Expected .data when below threshold, got \(payload)")
        }
    }

    @Test(".streamingThreshold switches to .temporaryFileURL when body exceeds the threshold")
    func thresholdAboveStreamsToDisk() throws {
        let executable = MultipartSingleRequestExecutable(
            base: ThresholdUpload(
                multipartFormData: Self.makeFormData(),
                threshold: 0  // any non-trivial body exceeds zero
            )
        )
        let payload = try executable.makePayload()
        switch payload {
        case .temporaryFileURL(let url, _):
            #expect(FileManager.default.fileExists(atPath: url.path))
            try? FileManager.default.removeItem(at: url)
        default:
            Issue.record("Expected .temporaryFileURL above threshold, got \(payload)")
        }
    }

    private struct DefaultStrategyUpload: MultipartAPIDefinition {
        typealias APIResponse = EmptyResponse
        let multipartFormData: MultipartFormData
        var method: HTTPMethod { .post }
        var path: String { "/upload" }
        var sessionAuthentication: SessionAuthentication { .anonymous }
    }

    @Test("Default uploadStrategy is MultipartUploadStrategy.platformDefault")
    func defaultStrategyIsStreamingThreshold() {
        let endpoint = DefaultStrategyUpload(multipartFormData: Self.makeFormData())
        #expect(endpoint.uploadStrategy == .platformDefault)
        #if os(iOS) || os(watchOS) || os(tvOS)
        #expect(endpoint.uploadStrategy == .streamingThreshold(bytes: Int64(16 * 1024 * 1024)))
        #else
        #expect(endpoint.uploadStrategy == .streamingThreshold(bytes: Int64(50 * 1024 * 1024)))
        #endif
    }

    @Test("Default strategy keeps small bodies in memory")
    func defaultStrategySmallBodyStaysInMemory() throws {
        let executable = MultipartSingleRequestExecutable(
            base: DefaultStrategyUpload(multipartFormData: Self.makeFormData())
        )
        let payload = try executable.makePayload()
        switch payload {
        case .data: break
        default: Issue.record("Expected .data for small body under default threshold, got \(payload)")
        }
    }

    private struct PublicMultipartUpload: MultipartAPIDefinition {
        typealias APIResponse = EmptyResponse
        let multipartFormData: MultipartFormData
        var method: HTTPMethod { .post }
        var path: String { "/upload" }
        var sessionAuthentication: SessionAuthentication { .anonymous }
    }

    private struct AuthenticatedMultipartUpload: MultipartAPIDefinition {
        typealias APIResponse = EmptyResponse
        let multipartFormData: MultipartFormData
        var method: HTTPMethod { .post }
        var path: String { "/upload" }
        var sessionAuthentication: SessionAuthentication { .required }
    }

    @Test("Multipart endpoint with default session auth does not require refresh policy")
    func publicMultipartDoesNotRequireRefreshPolicy() {
        let executable = MultipartSingleRequestExecutable(
            base: PublicMultipartUpload(multipartFormData: Self.makeFormData())
        )
        #expect(executable.sessionAuthentication == .anonymous)
    }

    @Test("Multipart endpoint with required session auth requires refresh policy")
    func authenticatedMultipartRequiresRefreshPolicy() {
        let executable = MultipartSingleRequestExecutable(
            base: AuthenticatedMultipartUpload(multipartFormData: Self.makeFormData())
        )
        #expect(executable.sessionAuthentication == .required)
    }

    @Test("Required-auth multipart proactively refreshes a missing current token")
    func authenticatedMultipartRefreshesBeforeTransport() async throws {
        actor RefreshProbe {
            private(set) var currentCalls = 0
            private(set) var refreshCalls = 0

            func currentToken() -> String? {
                currentCalls += 1
                return nil
            }

            func refreshToken() -> String {
                refreshCalls += 1
                return "proactive-multipart-token"
            }
        }

        let mockSession = MockURLSession()
        let probe = RefreshProbe()
        let client = DefaultNetworkClient(
            configuration: makeTestNetworkConfiguration(
                baseURL: "https://api.example.com/v1",
                refreshTokenPolicy: RefreshTokenPolicy(
                    currentToken: { await probe.currentToken() },
                    refreshToken: { await probe.refreshToken() }
                )
            ),
            session: mockSession
        )

        _ = try await client.upload(
            AuthenticatedMultipartUpload(multipartFormData: Self.makeFormData())
        )

        #expect(mockSession.capturedRequestsInOrder.count == 1)
        #expect(
            mockSession.capturedRequest?.value(forHTTPHeaderField: "Authorization")
                == "Bearer proactive-multipart-token"
        )
        #expect(await probe.currentCalls == 1)
        #expect(await probe.refreshCalls == 1)
    }

    @Test("append(_:Double:name:) rejects NaN and infinity")
    func doubleAppendRejectsNonFiniteValues() {
        var formData = MultipartFormData(boundary: "non-finite")
        for value: Double in [.nan, .infinity, -.infinity, .signalingNaN] {
            do {
                try formData.append(value, name: "score")
                Issue.record("Expected throw for non-finite Double \(value)")
            } catch let error as NetworkError {
                if case .configuration(reason: .invalidRequest) = error {
                    continue
                }
                Issue.record("Expected .invalidRequestConfiguration, got \(error)")
            } catch {
                Issue.record("Expected NetworkError, got \(error)")
            }
        }

        // Finite values still pass through.
        try? formData.append(3.14159, name: "pi")
        let body = try? formData.encode()
        #expect(body.map { String(decoding: $0, as: UTF8.self).contains("3.14159") } == true)
    }

    @Test("appendFile surfaces missing-file errors with the underlying reason")
    func appendFileSurfacesMissingFile() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("inno-missing-\(UUID().uuidString)")
        var formData = MultipartFormData(boundary: "appendfile-missing")
        do {
            try formData.appendFile(at: missing, name: "image")
            Issue.record("Expected throw for missing file")
        } catch let error as NetworkError {
            if case .configuration(reason: .invalidRequest(let message)) = error {
                #expect(message.contains(missing.path))
            } else {
                Issue.record("Expected .invalidRequestConfiguration, got \(error)")
            }
        } catch {
            Issue.record("Expected NetworkError, got \(error)")
        }
    }

    @Test("appendFile rejects directories with a clear file-type message")
    func appendFileRejectsDirectories() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("inno-directory-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        var formData = MultipartFormData(boundary: "appendfile-dir")
        do {
            try formData.appendFile(at: directory, name: "image")
            Issue.record("Expected throw for directory URL")
        } catch let error as NetworkError {
            if case .configuration(reason: .invalidRequest(let message)) = error {
                #expect(message.contains("regular file"))
            } else {
                Issue.record("Expected .invalidRequestConfiguration, got \(error)")
            }
        } catch {
            Issue.record("Expected NetworkError, got \(error)")
        }
    }

    @Test("encode() rejects payloads above the in-memory cap")
    func encodeRejectsPayloadAboveCap() throws {
        var formData = MultipartFormData(boundary: "cap-guard")
        formData.append(Data(repeating: 0xAB, count: 32 * 1024), name: "blob")

        do {
            _ = try formData.encode(maxInMemoryBytes: 1024)
            Issue.record("Expected encode to throw when payload exceeds the cap")
        } catch let error as NetworkError {
            if case .configuration(reason: .invalidRequest(let message)) = error {
                #expect(message.contains("in-memory cap"))
                #expect(message.contains("writeEncodedData"))
            } else {
                Issue.record("Expected .invalidRequestConfiguration, got \(error)")
            }
        } catch {
            Issue.record("Expected NetworkError, got \(error)")
        }

        // The same payload encodes successfully when the cap is raised.
        _ = try formData.encode(maxInMemoryBytes: 64 * 1024)
    }

    @Test("encode() default cap is 16 MiB and rejects 32 MiB payloads")
    func encodeDefaultCapIs16MiB() throws {
        var formData = MultipartFormData(boundary: "default-cap")
        // 32 MiB payload — exceeds the 16 MiB default.
        formData.append(Data(repeating: 0x01, count: 32 << 20), name: "blob")

        do {
            _ = try formData.encode()
            Issue.record("Expected encode default cap to throw on 32 MiB payload")
        } catch is NetworkError {
            // Pass.
        } catch {
            Issue.record("Expected NetworkError, got \(error)")
        }
    }

    @Test("estimatedEncodedSize returns Int64.max when file metadata is unreachable")
    func estimatedSizeReturnsMaxWhenMetadataUnreachable() throws {
        // Stage a reachable file, then delete it to simulate a TOCTOU window
        // between `appendFile` and the size estimator.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("inno-toctou-\(UUID().uuidString).bin")
        try Data("payload".utf8).write(to: url)

        var formData = MultipartFormData(boundary: "size-toctou")
        try formData.appendFile(at: url, name: "blob")

        try FileManager.default.removeItem(at: url)
        #expect(formData.estimatedEncodedSize == Int64.max)
    }
}
