import Foundation
import OSLog

/// Encoded request payload values returned by ``SingleRequestExecutable/makePayload()``.
///
/// Implementers should choose the case that matches the transport policy expected by
/// ``DefaultNetworkClient``.
/// - none: No request body or query items should be attached to the outgoing request.
/// - data: A fully encoded HTTP body, such as JSON, form-url-encoded bytes, multipart data, or another transport-specific payload.
/// - queryItems: Encoded query parameters to append to the request URL.
///   Names and values are percent-encoded as Foundation encodes a
///   `URLQueryItem`, except that `+` is sent as `%2B`. A query in the
///   configured base URL is kept byte for byte, and these items follow it.
/// - fileURL: A file on disk to be streamed via `URLSession.upload(for:fromFile:)`.
///   Used for large multipart uploads that would otherwise exhaust memory if
///   loaded into a `Data`. The associated `contentType` is set as the
///   request's `Content-Type` header. The caller owns the file lifecycle.
/// - temporaryFileURL: A file created by InnoNetwork for this one request.
///   The executor removes it after upload completion, failure, or cancellation.
@_spi(GeneratedClientSupport) public enum RequestPayload: Sendable {
    case none
    case data(Data)
    case queryItems([URLQueryItem])
    case fileURL(URL, contentType: String)
    case temporaryFileURL(URL, contentType: String)
}

/// Low-level request execution contract implemented by packages that plug custom
/// serialization and decoding into `InnoNetwork`.
///
/// Implementers are responsible for exposing request metadata, producing a transport-ready payload,
/// and decoding the final ``Response`` into `APIResponse`.
///
/// Most consumers should continue using ``APIDefinition`` and
/// ``DefaultNetworkClient/request(_:)``. Reach for this protocol only when you are
/// building a higher-level policy layer that needs to adapt its own request contract
/// onto `InnoNetwork`'s execution engine via ``LowLevelNetworkClient/perform(_:)``.
@_spi(GeneratedClientSupport) public protocol SingleRequestExecutable: Sendable {
    associatedtype APIResponse: Sendable

    /// Logger attached to the request lifecycle.
    var logger: NetworkLogger { get }
    /// Request interceptors applied before the transport executes.
    var requestInterceptors: [RequestInterceptor] { get }
    /// Header-only request signers applied after interceptors and auth refresh.
    var requestSigners: [RequestSigner] { get }
    /// Response interceptors applied after the transport completes.
    var responseInterceptors: [ResponseInterceptor] { get }
    /// HTTP method used for the outgoing request.
    var method: HTTPMethod { get }
    /// Path component appended to the configured base URL. A trailing `/`
    /// is kept.
    var path: String { get }
    /// HTTP headers attached to the outgoing request.
    var headers: HTTPHeaders { get }
    /// Content type derived from the payload encoding, when the request carries
    /// a body. The request builder applies this after endpoint headers and
    /// before request interceptors, so interceptors remain the final authority.
    var bodyContentType: String? { get }

    /// Optional override for the set of acceptable HTTP status codes on this
    /// request. When `nil`, the executor falls back to
    /// the acceptable status codes supplied through ``TransportPack``.
    var acceptableStatusCodes: Set<Int>? { get }

    /// Session bearer-authentication policy carried from the endpoint.
    var sessionAuthentication: SessionAuthentication { get }

    /// Optional per-request override for the request timeout. When non-nil
    /// the value replaces the client-level transport timeout on the built
    /// `URLRequest`.
    var timeoutOverride: TimeInterval? { get }

    /// Optional per-request override for `URLRequest.cachePolicy`. When
    /// non-nil the value replaces the client-level cache policy on
    /// the built `URLRequest`.
    var cachePolicyOverride: URLRequest.CachePolicy? { get }
    /// Optional per-request override for request priority.
    var priorityOverride: RequestPriority? { get }
    /// Optional per-request override for cellular access.
    var allowsCellularAccessOverride: Bool? { get }
    /// Optional per-request override for expensive network access.
    var allowsExpensiveNetworkAccessOverride: Bool? { get }
    /// Optional per-request override for constrained network access.
    var allowsConstrainedNetworkAccessOverride: Bool? { get }

    /// Produces the encoded payload for the request.
    ///
    /// - Returns: A ``RequestPayload`` that matches the expected request transport semantics.
    /// - Throws: Any serialization error encountered while preparing the payload. Implementers should throw
    ///   a consumer-facing `NetworkError` when request configuration is invalid.
    func makePayload() throws -> RequestPayload
    /// Decodes transport output into the typed response value.
    ///
    /// - Parameters:
    ///   - data: Raw response body returned by the transport.
    ///   - response: Metadata describing the completed HTTP response.
    /// - Returns: The fully decoded `APIResponse` value.
    /// - Throws: Any decoding or validation error produced while interpreting the response body.
    func decode(data: Data, response: Response) throws -> APIResponse
}

@_spi(GeneratedClientSupport) public extension SingleRequestExecutable {
    /// Default lifecycle logger for generated executables.
    var logger: NetworkLogger { DefaultNetworkLogger() }
    /// Default executable contracts do not add request interceptors.
    var requestInterceptors: [RequestInterceptor] { [] }
    /// Default executable contracts do not add response interceptors.
    var responseInterceptors: [ResponseInterceptor] { [] }
    /// Default override is `nil`, meaning the session-wide
    /// the client-level acceptable status code policy applies.
    var acceptableStatusCodes: Set<Int>? { nil }
    /// Default body content type is absent; custom executables that return
    /// ``RequestPayload/data(_:)`` or file payloads should override this when
    /// they want InnoNetwork to set `Content-Type`.
    var bodyContentType: String? { nil }
    /// Default executable contracts do not add late request signers.
    var requestSigners: [RequestSigner] { [] }
    /// Default timeout override is `nil` so the client configuration
    /// timeout applies.
    var timeoutOverride: TimeInterval? { nil }
    /// Default cache policy override is `nil` so the client configuration
    /// cache policy applies.
    var cachePolicyOverride: URLRequest.CachePolicy? { nil }
    /// Default priority override is `nil` so the client configuration applies.
    var priorityOverride: RequestPriority? { nil }
    /// Default cellular access override is `nil` so the client configuration applies.
    var allowsCellularAccessOverride: Bool? { nil }
    /// Default expensive network access override is `nil` so the client configuration applies.
    var allowsExpensiveNetworkAccessOverride: Bool? { nil }
    /// Default constrained network access override is `nil` so the client configuration applies.
    var allowsConstrainedNetworkAccessOverride: Bool? { nil }
}

package struct APISingleRequestExecutable<Base: APIDefinition>: SingleRequestExecutable, CredentialExecutable {
    let base: Base
    package let credentialExecution: RequestSecurityExecution?
    // `APIDefinition.transport` may be computed and its default factories
    // create fresh coders. Keep one policy for payload preparation and decode,
    // including every retry attempt in this request execution.
    private let transport: TransportPolicy<Base.APIResponse>

    package init(base: Base) {
        self.base = base
        self.transport = base.transport
        self.credentialExecution = (base as? any RequestSecurityProviding).map {
            RequestSecurityExecution($0.requestSecurity)
        }
    }

    package var logger: NetworkLogger { base.logger }
    package var requestInterceptors: [RequestInterceptor] { base.requestInterceptors }
    package var requestSigners: [RequestSigner] { base.requestSigners }
    package var responseInterceptors: [ResponseInterceptor] { base.responseInterceptors }
    package var method: HTTPMethod { base.method }
    package var path: String { base.path }
    package var headers: HTTPHeaders { base.headers }
    package var acceptableStatusCodes: Set<Int>? { base.acceptableStatusCodes }
    package var sessionAuthentication: SessionAuthentication { base.sessionAuthentication }
    package var timeoutOverride: TimeInterval? { base.timeoutOverride }
    package var cachePolicyOverride: URLRequest.CachePolicy? { base.cachePolicyOverride }
    package var priorityOverride: RequestPriority? { base.priorityOverride }
    package var allowsCellularAccessOverride: Bool? { base.allowsCellularAccessOverride }
    package var allowsExpensiveNetworkAccessOverride: Bool? { base.allowsExpensiveNetworkAccessOverride }
    package var allowsConstrainedNetworkAccessOverride: Bool? { base.allowsConstrainedNetworkAccessOverride }
    package var bodyContentType: String? {
        guard base.parameters != nil else { return nil }
        return transport.requestEncoding.contentTypeHeader
    }

    package func makePayload() throws -> RequestPayload {
        guard let parameters = base.parameters else { return .none }

        switch transport.requestEncoding {
        case .none:
            throw NetworkError.configuration(
                reason: .invalidRequest(
                    "Request parameters cannot be encoded with RequestEncodingPolicy.none. Use MultipartAPIDefinition for multipart bodies, or choose .json, .query, .formURLEncoded, or .custom with an explicit payload strategy."
                ))
        case .query(let encoder, let rootKey):
            return .queryItems(try encodeQueryItems(parameters, encoder: encoder, rootKey: rootKey))
        case .json(let encoder):
            return .data(try encoder.encode(parameters))
        case .preservedJSON(let limits):
            return .data(try PreservedJSONCoding.encode(parameters, limits: limits))
        case .formURLEncoded(let encoder, let rootKey):
            return .data(try encodeForm(parameters, encoder: encoder, rootKey: rootKey))
        }
    }

    package func decode(data: Data, response: Response) throws -> Base.APIResponse {
        try transport.responseDecoder.decode(data: data, response: response)
    }

    private func encodeQueryItems(
        _ parameters: Base.Parameter,
        encoder: URLQueryEncoder,
        rootKey: String?
    ) throws -> [URLQueryItem] {
        do {
            return try encoder.encode(parameters, rootKey: rootKey)
        } catch URLQueryEncoder.EncodingError.unsupportedTopLevelValue {
            throw NetworkError.configuration(
                reason: .invalidRequest("Top-level scalar or array query parameters require queryRootKey to be set."))
        }
    }

    private func encodeForm(
        _ parameters: Base.Parameter,
        encoder: URLQueryEncoder,
        rootKey: String?
    ) throws -> Data {
        do {
            return try encoder.encodeForm(parameters, rootKey: rootKey)
        } catch URLQueryEncoder.EncodingError.unsupportedTopLevelValue {
            throw NetworkError.configuration(
                reason: .invalidRequest("Top-level scalar or array form parameters require queryRootKey to be set."))
        }
    }
}

package struct MultipartSingleRequestExecutable<Base: MultipartAPIDefinition>: SingleRequestExecutable,
    CredentialExecutable
{
    private static var logger: Logger {
        Logger(subsystem: "innosquad.network", category: "Multipart")
    }

    let base: Base
    package let credentialExecution: RequestSecurityExecution?

    package init(base: Base) {
        self.base = base
        self.credentialExecution = (base as? any RequestSecurityProviding).map {
            RequestSecurityExecution($0.requestSecurity)
        }
    }

    package var logger: NetworkLogger { base.logger }
    package var requestInterceptors: [RequestInterceptor] { base.requestInterceptors }
    package var requestSigners: [RequestSigner] { base.requestSigners }
    package var responseInterceptors: [ResponseInterceptor] { base.responseInterceptors }
    package var method: HTTPMethod { base.method }
    package var path: String { base.path }
    package var headers: HTTPHeaders { base.headers }
    package var acceptableStatusCodes: Set<Int>? { base.acceptableStatusCodes }
    package var bodyContentType: String? { base.multipartFormData.contentTypeHeader }
    package var sessionAuthentication: SessionAuthentication { base.sessionAuthentication }
    package var timeoutOverride: TimeInterval? { base.timeoutOverride }
    package var cachePolicyOverride: URLRequest.CachePolicy? { base.cachePolicyOverride }
    package var priorityOverride: RequestPriority? { base.priorityOverride }
    package var allowsCellularAccessOverride: Bool? { base.allowsCellularAccessOverride }
    package var allowsExpensiveNetworkAccessOverride: Bool? { base.allowsExpensiveNetworkAccessOverride }
    package var allowsConstrainedNetworkAccessOverride: Bool? { base.allowsConstrainedNetworkAccessOverride }

    package func makePayload() throws -> RequestPayload {
        let formData = base.multipartFormData
        switch base.uploadStrategy {
        case .inMemory(let cap):
            return .data(try formData.encode(maxInMemoryBytes: cap))
        case .alwaysStream:
            return try Self.streamPayload(formData: formData)
        case .streamingThreshold(let bytes):
            if formData.estimatedEncodedSize > bytes {
                return try Self.streamPayload(formData: formData)
            }
            // The threshold itself is the in-memory cap; reuse it so the
            // encoder also enforces it part-by-part (TOCTOU guard).
            let cap = bytes > Int64(Int.max) ? Int.max : Int(bytes)
            return .data(try formData.encode(maxInMemoryBytes: cap))
        }
    }

    private static func streamPayload(formData: MultipartFormData) throws -> RequestPayload {
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let tempFile = tempDirectory.appendingPathComponent("innonetwork.multipart.\(UUID().uuidString)")
        logger.info(
            "multipart_spilled_to_disk estimatedBytes=\(formData.estimatedEncodedSize, privacy: .public) path=\(tempFile.path, privacy: .private)"
        )
        do {
            try formData.writeEncodedData(to: tempFile)
        } catch {
            // Clean up partial bytes left behind by `writeEncodedData` —
            // the caller never sees the URL, so without this the temp
            // directory accumulates orphaned files.
            try? FileManager.default.removeItem(at: tempFile)
            throw error
        }
        return .temporaryFileURL(tempFile, contentType: formData.contentTypeHeader)
    }

    package func decode(data: Data, response: Response) throws -> Base.APIResponse {
        try base.transport.responseDecoder.decode(data: data, response: response)
    }
}
