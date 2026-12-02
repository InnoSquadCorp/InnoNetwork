import Foundation

/// Result of ``RequestBuilder/build(_:configuration:)``.
///
/// Combines the prepared ``URLRequest`` with metadata that tells the
/// ``RequestExecutor`` how to deliver the body. The body source is needed
/// because ``RequestPayload/fileURL(_:contentType:)`` requests must be
/// dispatched via `URLSession.upload(for:fromFile:)` rather than the
/// in-memory `data(for:)` path.
package struct BuiltRequest: Sendable {
    package var request: URLRequest
    package var bodySource: BodySource

    package init(request: URLRequest, bodySource: BodySource) {
        self.request = request
        self.bodySource = bodySource
    }
}

package enum BodySource: Sendable {
    /// Request body is either absent or already attached to `URLRequest.httpBody`.
    case inline
    /// Request body must be streamed from disk via `upload(for:fromFile:)`.
    case file(URL, cleanupAfterUse: Bool)
}


package struct RequestBuilder {
    package init() {}

    package func build<D: SingleRequestExecutable>(
        _ executable: D,
        configuration: NetworkConfiguration
    ) throws -> BuiltRequest {
        // Validate the target before asking the executable to materialize a
        // payload. Multipart executables may create a temporary file from
        // `makePayload()`; doing URL validation first prevents an invalid path
        // from orphaning that file before the executor can install cleanup.
        var targetURL = try EndpointPathBuilder.makeURL(
            baseURL: configuration.baseURL,
            endpointPath: executable.path,
            allowsInsecureHTTP: configuration.allowsInsecureHTTP
        )
        if let metadata = executable as? any EncodedExecutableMetadata, !metadata.queryItems.isEmpty {
            targetURL = try Self.appending(metadata.queryItems, to: targetURL)
        }
        let payload = try executable.makePayload()
        var didTransferPayloadOwnership = false
        defer {
            if !didTransferPayloadOwnership,
                case .temporaryFileURL(let temporaryURL, _) = payload
            {
                try? FileManager.default.removeItem(at: temporaryURL)
            }
        }

        // Methods whose specifications do not define request-body semantics
        // are accepted by some servers and silently dropped by others. Reject
        // them so callers get deterministic behaviour before transport.
        if payload.hasBody, executable.method.forbidsRequestBody {
            throw NetworkError.configuration(
                reason: .invalidRequest(
                    "HTTP \(executable.method.rawValue) requests must not carry a request body. Use query parameters or a body-capable method."
                )
            )
        }

        var httpBody: Data?
        var bodySource = BodySource.inline
        var bodyContentType = executable.bodyContentType

        switch payload {
        case .none:
            break
        case .data(let data):
            httpBody = data
        case .queryItems(let queryItems):
            targetURL = try Self.appending(queryItems, to: targetURL)
        case .fileURL(let url, let contentType):
            bodySource = .file(url, cleanupAfterUse: false)
            bodyContentType = contentType
        case .temporaryFileURL(let url, let contentType):
            bodySource = .file(url, cleanupAfterUse: true)
            bodyContentType = contentType
        }

        var request = URLRequest(url: targetURL)
        try Self.assign(executable.method, to: &request)
        request.headers = executable.headers
        refreshDynamicDefaultHeaders(on: &request, configuration: configuration)
        if payload.hasBody, let bodyContentType {
            request.setValue(bodyContentType, forHTTPHeaderField: "Content-Type")
        }
        request.cachePolicy = executable.cachePolicyOverride ?? configuration.cachePolicy
        request.timeoutInterval = executable.timeoutOverride ?? configuration.timeout
        request.networkServiceType = (executable.priorityOverride ?? configuration.requestPriority).networkServiceType
        request.allowsCellularAccess =
            executable.allowsCellularAccessOverride ?? configuration.allowsCellularAccess
        request.allowsExpensiveNetworkAccess =
            executable.allowsExpensiveNetworkAccessOverride ?? configuration.allowsExpensiveNetworkAccess
        request.allowsConstrainedNetworkAccess =
            executable.allowsConstrainedNetworkAccessOverride ?? configuration.allowsConstrainedNetworkAccess
        request.httpBody = httpBody
        didTransferPayloadOwnership = true
        return BuiltRequest(request: request, bodySource: bodySource)
    }

    /// Assigns an HTTP method without allowing Foundation to silently rewrite
    /// its case-sensitive token (for example, `get` to `GET`). URLSession
    /// cannot transmit those spellings faithfully, so fail before transport.
    package static func assign(_ method: HTTPMethod, to request: inout URLRequest) throws {
        request.httpMethod = method.rawValue
        guard request.httpMethod == method.rawValue else {
            throw NetworkError.configuration(
                reason: .invalidRequest(
                    "URLSession cannot preserve the case-sensitive HTTP method token '\(method.rawValue)'."
                )
            )
        }
    }

    /// Appends serialized query items, sending `+` as `%2B` and keeping the
    /// configured base URL's query byte for byte (see `EndpointQueryBuilder`).
    private static func appending(_ queryItems: [URLQueryItem], to url: URL) throws -> URL {
        guard let result = EndpointQueryBuilder.url(url, appending: queryItems) else {
            throw NetworkError.configuration(
                reason: .invalidRequest("Query parameters could not be added to the request URL."))
        }
        return result
    }

    private func refreshDynamicDefaultHeaders(
        on request: inout URLRequest,
        configuration: NetworkConfiguration
    ) {
        replaceHeader(
            name: "User-Agent",
            defaultValue: HTTPHeader.defaultUserAgent.value,
            provider: configuration.userAgentProvider,
            on: &request
        )
        replaceHeader(
            name: "Accept-Language",
            defaultValue: HTTPHeader.defaultAcceptLanguage.value,
            provider: configuration.acceptLanguageProvider,
            on: &request
        )
    }

    private func replaceHeader(
        name: String,
        defaultValue: String,
        provider: @Sendable () -> String,
        on request: inout URLRequest
    ) {
        guard request.value(forHTTPHeaderField: name) == defaultValue else { return }
        request.setValue(provider(), forHTTPHeaderField: name)
    }
}

private extension RequestPayload {
    var hasBody: Bool {
        switch self {
        case .data, .fileURL, .temporaryFileURL:
            return true
        case .none, .queryItems:
            return false
        }
    }
}
