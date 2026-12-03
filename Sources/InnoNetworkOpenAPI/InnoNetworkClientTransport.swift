import Foundation
import HTTPTypes
import InnoNetwork
import OpenAPIRuntime
import os

/// An `OpenAPIRuntime.ClientTransport` implementation that routes generated
/// OpenAPI client traffic through a caller-supplied `URLSession`.
///
/// This adapter complements ``OpenAPIRequest``. The
/// adapter wraps an `OpenAPIRestOperation` so it can be dispatched through
/// `DefaultNetworkClient`; the transport is the inverse direction — it
/// lets a `swift-openapi-generator`-produced `Client` dispatch its
/// generated calls through a URLSession that the host application has
/// already configured (timeouts, cache policy, cookie storage, HTTP/3,
/// custom delegate, etc.).
///
/// The transport owns each task's redirect callback so every proposed hop is
/// checked by `DefaultRedirectPolicy` and `NetworkURLAdmission` before it is
/// contacted. Other task-delegate callbacks that this transport does not
/// implement continue to the supplied session's delegate. Background sessions
/// are unsupported because Foundation follows their redirects without calling
/// a task redirect delegate. On cross-origin hops, original request headers are
/// stripped and values from `URLSessionConfiguration.httpAdditionalHeaders`
/// are cleared so Foundation cannot re-inject them after the callback.
///
/// `InnoNetworkClientTransport` does not currently flow requests through
/// `DefaultNetworkClient`'s execution pipeline. The pipeline is shaped
/// around `APIDefinition` (typed parameters, typed response, transport
/// policy, interceptors); the generated client speaks `HTTPRequest` /
/// `HTTPBody` directly without those types. Routing one through the other
/// would require synthesising opaque-typed APIDefinitions and erasing
/// type information back out, with no net behaviour gain for adopters who
/// only need the runtime contract met. Use ``OpenAPIRequest`` when you
/// want the full InnoNetwork pipeline; use this transport when the
/// generated `Client` is the entry point.
///
/// The implementation deliberately mirrors `swift-openapi-urlsession`'s
/// shape so a migration from that transport is a one-line type swap.
///
/// The generated request path is appended after the base URL's path with
/// exactly one `/` between them, and a trailing `/` on the generated path is
/// kept, as `swift-openapi-urlsession` keeps it: `/users/` against
/// `https://api.example.com/v1` is sent to `https://api.example.com/v1/users/`.
/// The generated query is already percent-encoded and is forwarded without
/// re-encoding; it replaces any query in the base URL. A request target with a
/// scheme, an authority, a fragment or a `.` or `..` segment is rejected as
/// ``InnoNetworkClientTransportError/invalidRequestURL(baseURL:path:)``.
public final class InnoNetworkClientTransport: ClientTransport {
    /// Maximum number of bytes the transport will collect from an
    /// outgoing `HTTPBody` before forwarding to URLSession. Defaults to
    /// 50 MiB. Override when generated operations stream payloads larger
    /// than the default ceiling — but consider whether a streaming
    /// transport is a better fit at that point.
    public let requestBodyByteLimit: Int

    /// Maximum number of bytes the transport will stream from the origin
    /// response body before failing the generated client's body consumer.
    /// Defaults to 50 MiB.
    public let responseBodyByteLimit: Int

    private let session: URLSession
    private let allowsInsecureHTTP: Bool
    private static let responseBodyChunkSize = 16 * 1024

    /// Construct a transport backed by the supplied `URLSession`.
    /// - Parameters:
    ///   - session: The URLSession used to dispatch generated requests.
    ///     Construct it from
    ///     `NetworkConfiguration.makeURLSessionConfiguration()` to carry
    ///     session-level timeout, cache, and network-access defaults, then
    ///     mutate `URLSessionConfiguration` directly for cookie storage,
    ///     HTTP/3, TLS, or delegate-owned behavior. `NetworkConfiguration`
    ///     trust policies are evaluated by InnoNetwork's request pipeline and
    ///     are not copied into this bare generated-client transport. Supply a
    ///     default or ephemeral session; background sessions are rejected
    ///     before request dispatch because their redirects cannot be admitted
    ///     per hop.
    ///   - allowsInsecureHTTP: Allows an `http` base URL. Defaults to `false`.
    ///     Keep this disabled outside intentional loopback, LAN, or staging
    ///     environments.
    ///   - requestBodyByteLimit: Maximum collected size for outgoing
    ///     request bodies.
    ///   - responseBodyByteLimit: Maximum streamed size for incoming
    ///     response bodies.
    public init(
        session: URLSession,
        allowsInsecureHTTP: Bool = false,
        requestBodyByteLimit: Int = 50 * 1024 * 1024,
        responseBodyByteLimit: Int = 50 * 1024 * 1024
    ) {
        self.session = session
        self.allowsInsecureHTTP = allowsInsecureHTTP
        self.requestBodyByteLimit = max(0, requestBodyByteLimit)
        self.responseBodyByteLimit = max(0, responseBodyByteLimit)
    }

    public func send(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        guard session.configuration.identifier == nil else {
            throw InnoNetworkClientTransportError.backgroundSessionUnsupported
        }

        let urlRequest = try await makeURLRequest(
            request: request,
            body: body,
            baseURL: baseURL
        )

        let redirectDelegate = InnoNetworkOpenAPIRedirectDelegate(
            originalRequest: urlRequest,
            allowsInsecureHTTP: allowsInsecureHTTP,
            sessionHeaderNames: Set(
                session.configuration.httpAdditionalHeaders?.keys.compactMap { key in
                    key as? String
                } ?? []
            )
        )
        let responseBytes: URLSession.AsyncBytes
        let urlResponse: URLResponse
        do {
            (responseBytes, urlResponse) = try await session.bytes(
                for: urlRequest,
                delegate: redirectDelegate
            )
            if let redirectFailure = redirectDelegate.failure {
                throw redirectFailure
            }
        } catch {
            if let redirectFailure = redirectDelegate.failure {
                throw redirectFailure
            }
            throw error
        }

        guard let httpResponse = urlResponse as? HTTPURLResponse else {
            throw InnoNetworkClientTransportError.nonHTTPResponse(urlResponse)
        }

        // Redirect delegates may intentionally rewrite the method. Response
        // semantics belong to the request that produced this response, not the
        // pre-redirect request originally passed to the transport.
        let responseRequestMethod =
            responseBytes.task.currentRequest?.httpMethod
            ?? urlRequest.httpMethod
            ?? request.method.rawValue
        let responseMustNotCarryBody = Self.responseMustNotCarryBody(
            requestMethod: responseRequestMethod,
            statusCode: httpResponse.statusCode
        )
        if !responseMustNotCarryBody,
            urlResponse.expectedContentLength > Int64(clamping: responseBodyByteLimit)
        {
            throw InnoNetworkClientTransportError.responseBodyTooLarge(
                limit: responseBodyByteLimit,
                received: Int(clamping: urlResponse.expectedContentLength)
            )
        }

        let response = try makeHTTPResponse(from: httpResponse)
        let responseBody = makeResponseBody(
            responseBytes,
            response: httpResponse,
            limit: responseBodyByteLimit,
            mustNotCarryBody: responseMustNotCarryBody
        )
        return (response, responseBody)
    }

    private func makeURLRequest(
        request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL
    ) async throws -> URLRequest {
        guard let path = request.path, !path.contains("#"),
            let requestTarget = URLComponents(string: path),
            requestTarget.scheme == nil,
            requestTarget.host == nil,
            requestTarget.user == nil,
            requestTarget.password == nil,
            requestTarget.fragment == nil
        else {
            throw InnoNetworkClientTransportError.invalidRequestURL(
                baseURL: baseURL,
                path: request.path
            )
        }

        let resolved: URL
        do {
            try NetworkURLAdmission.validate(
                baseURL,
                policy: .http(allowsInsecure: allowsInsecureHTTP)
            )
            let pathURL = try EndpointPathBuilder.makeURL(
                baseURL: baseURL,
                endpointPath: requestTarget.percentEncodedPath,
                allowsInsecureHTTP: allowsInsecureHTTP
            )
            guard var components = URLComponents(url: pathURL, resolvingAgainstBaseURL: false) else {
                throw InnoNetworkClientTransportError.invalidRequestURL(
                    baseURL: baseURL,
                    path: request.path
                )
            }
            components.percentEncodedQuery = requestTarget.percentEncodedQuery
            guard let admittedURL = components.url else {
                throw InnoNetworkClientTransportError.invalidRequestURL(
                    baseURL: baseURL,
                    path: request.path
                )
            }
            resolved = try NetworkURLAdmission.validate(
                admittedURL,
                policy: .http(allowsInsecure: allowsInsecureHTTP)
            )
        } catch let error as InnoNetworkClientTransportError {
            throw error
        } catch {
            throw InnoNetworkClientTransportError.invalidRequestURL(
                baseURL: baseURL,
                path: request.path
            )
        }

        var urlRequest = URLRequest(url: resolved)
        urlRequest.httpMethod = request.method.rawValue
        guard urlRequest.httpMethod == request.method.rawValue else {
            throw InnoNetworkClientTransportError.unsupportedRequestMethod(request.method.rawValue)
        }

        for field in request.headerFields {
            urlRequest.addValue(field.value, forHTTPHeaderField: field.name.canonicalName)
        }

        if let body {
            let collected = try await Data(
                collecting: body,
                upTo: requestBodyByteLimit
            )
            if !collected.isEmpty {
                urlRequest.httpBody = collected
            }
        }

        return urlRequest
    }

    private func makeResponseBody(
        _ bytes: URLSession.AsyncBytes,
        response: HTTPURLResponse,
        limit: Int,
        mustNotCarryBody: Bool
    ) -> HTTPBody? {
        guard !mustNotCarryBody else { return nil }
        if response.expectedContentLength == 0 { return nil }

        let bodyLength: HTTPBody.Length =
            response.expectedContentLength > 0
            ? .known(response.expectedContentLength)
            : .unknown
        let stream = AsyncThrowingStream<HTTPBody.ByteChunk, any Error> { continuation in
            let task = Task {
                var iterator = bytes.makeAsyncIterator()
                var chunk: [UInt8] = []
                chunk.reserveCapacity(Self.responseBodyChunkSize)
                var received = 0

                do {
                    while let byte = try await iterator.next() {
                        let (nextReceived, overflowed) = received.addingReportingOverflow(1)
                        guard !overflowed else {
                            throw InnoNetworkClientTransportError.responseBodyTooLarge(
                                limit: limit,
                                received: Int.max
                            )
                        }
                        received = nextReceived
                        if received > limit {
                            throw InnoNetworkClientTransportError.responseBodyTooLarge(
                                limit: limit,
                                received: received
                            )
                        }
                        chunk.append(byte)
                        if chunk.count >= Self.responseBodyChunkSize {
                            continuation.yield(ArraySlice(chunk))
                            chunk.removeAll(keepingCapacity: true)
                        }
                    }
                    if !chunk.isEmpty {
                        continuation.yield(ArraySlice(chunk))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
        }
        return HTTPBody(stream, length: bodyLength)
    }

    private func makeHTTPResponse(from response: HTTPURLResponse) throws -> HTTPResponse {
        guard let status = HTTPResponse.Status(code: response.statusCode).optional else {
            throw InnoNetworkClientTransportError.invalidStatusCode(response.statusCode)
        }

        var headerFields = HTTPFields()
        for (name, value) in response.allHeaderFields {
            guard
                let nameString = name as? String,
                let valueString = value as? String,
                let fieldName = HTTPField.Name(nameString)
            else { continue }
            // `HTTPURLResponse.allHeaderFields` collapses repeated headers
            // (notably `Set-Cookie`, which may include commas in `Expires`)
            // into a single comma-joined string. Splitting on `, ` for that
            // case alone produces invalid cookies, but emitting a single
            // `Set-Cookie` field keeps RFC 6265 parsers that consume the
            // value as one string working — so we accept the lossy
            // collapse Foundation has already performed and add a single
            // field. Other headers are safe under RFC 9110 comma-join.
            headerFields.append(HTTPField(name: fieldName, value: valueString))
        }
        return HTTPResponse(status: status, headerFields: headerFields)
    }

    package static func responseMustNotCarryBody(
        requestMethod: String,
        statusCode: Int
    ) -> Bool {
        requestMethod == "HEAD"
            || (requestMethod == "CONNECT"
                && (200..<300).contains(statusCode))
            || (100..<200).contains(statusCode)
            || statusCode == 204
            || statusCode == 205
            || statusCode == 304
    }
}

private final class InnoNetworkOpenAPIRedirectDelegate: NSObject, URLSessionTaskDelegate {
    private let originalRequest: URLRequest
    private let allowsInsecureHTTP: Bool
    private let redirectPolicy: DefaultRedirectPolicy
    private let sessionHeaderNames: Set<String>
    private let failureLock = OSAllocatedUnfairLock<InnoNetworkClientTransportError?>(
        initialState: nil
    )

    init(
        originalRequest: URLRequest,
        allowsInsecureHTTP: Bool,
        sessionHeaderNames: Set<String>
    ) {
        self.originalRequest = originalRequest
        self.allowsInsecureHTTP = allowsInsecureHTTP
        self.sessionHeaderNames = sessionHeaderNames
        redirectPolicy = DefaultRedirectPolicy(additionalSensitiveHeaders: sessionHeaderNames)
    }

    var failure: InnoNetworkClientTransportError? {
        failureLock.withLock { $0 }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        _ = (session, task)
        guard
            var admittedRequest = redirectPolicy.redirect(
                request: newRequest,
                response: response,
                originalRequest: originalRequest
            )
        else {
            reject(completionHandler: completionHandler)
            return
        }

        do {
            try NetworkURLAdmission.validate(
                admittedRequest,
                policy: .http(allowsInsecure: allowsInsecureHTTP)
            )
            if !DefaultRedirectPolicy.isSameOrigin(originalRequest.url, admittedRequest.url) {
                // URLSession re-applies `httpAdditionalHeaders` after the
                // redirect delegate returns when a field is absent. Preserve
                // an explicit empty value so cross-origin hops cannot recover
                // the caller's session-configured secret.
                for name in sessionHeaderNames {
                    admittedRequest.setValue("", forHTTPHeaderField: name)
                }
            }
            completionHandler(admittedRequest)
        } catch {
            reject(completionHandler: completionHandler)
        }
    }

    private func reject(completionHandler: @escaping (URLRequest?) -> Void) {
        failureLock.withLock { failure in
            if failure == nil {
                failure = .redirectRejected
            }
        }
        completionHandler(nil)
    }
}

/// Errors raised by ``InnoNetworkClientTransport``.
///
/// Conforms to `Sendable` like every other public error in the package so
/// values can cross isolation boundaries under Swift 6 strict checking, and
/// to `LocalizedError` so `localizedDescription` carries the transport
/// diagnostic instead of the generic Foundation fallback.
public enum InnoNetworkClientTransportError: Error, CustomStringConvertible, LocalizedError, Sendable {
    /// The combination of base URL and request path could not be resolved
    /// to a concrete URL.
    case invalidRequestURL(baseURL: URL, path: String?)
    /// URLSession returned a non-`HTTPURLResponse` (extremely rare, e.g.
    /// for `file://` overrides).
    case nonHTTPResponse(URLResponse)
    /// The origin returned a status code outside the IANA-recognised
    /// range, so `HTTPResponse.Status(code:)` rejected it.
    case invalidStatusCode(Int)
    /// Foundation rewrote a case-sensitive HTTP method token, so URLSession
    /// cannot transmit the generated request faithfully.
    case unsupportedRequestMethod(String)
    /// The supplied session is a background URLSession. Foundation always
    /// follows redirects for background tasks without consulting a task
    /// redirect delegate, so the transport cannot enforce per-hop admission.
    case backgroundSessionUnsupported
    /// An automatic redirect failed the default redirect policy or URL
    /// admission. The rejected URL is intentionally omitted from this error.
    case redirectRejected
    /// The streamed response body exceeded
    /// ``InnoNetworkClientTransport/responseBodyByteLimit``. When the server
    /// reports an oversized `Content-Length`, this can be thrown by
    /// ``InnoNetworkClientTransport/send(_:body:baseURL:operationID:)`` before
    /// the body is returned. For unknown lengths, it can be thrown later while
    /// the generated client consumes the returned `HTTPBody`.
    case responseBodyTooLarge(limit: Int, received: Int)

    /// `LocalizedError` witness so `error.localizedDescription` surfaces the
    /// transport diagnostic. Mirrors ``description``; both strings already
    /// omit credential-bearing URL components by construction.
    public var errorDescription: String? {
        description
    }

    public var description: String {
        switch self {
        case .invalidRequestURL:
            // Invalid URL inputs may contain userinfo or query credentials.
            "InnoNetworkClientTransport: could not resolve or admit request URL"
        case .nonHTTPResponse(let response):
            "InnoNetworkClientTransport: expected HTTPURLResponse, got \(type(of: response))"
        case .invalidStatusCode(let code):
            "InnoNetworkClientTransport: server returned non-recognised status code \(code)"
        case .unsupportedRequestMethod(let method):
            "InnoNetworkClientTransport: URLSession cannot preserve HTTP method token '\(method)'"
        case .backgroundSessionUnsupported:
            "InnoNetworkClientTransport: background URLSession cannot enforce redirect admission"
        case .redirectRejected:
            "InnoNetworkClientTransport: automatic redirect was rejected"
        case .responseBodyTooLarge(let limit, let received):
            "InnoNetworkClientTransport: response body \(received) bytes exceeded limit \(limit)"
        }
    }
}

private extension HTTPResponse.Status {
    /// Treats `unrecognised`-kind statuses as `nil` so the caller can map
    /// to a transport error rather than silently propagate an invalid
    /// HTTP response.
    var optional: HTTPResponse.Status? {
        kind == .invalid ? nil : self
    }
}
