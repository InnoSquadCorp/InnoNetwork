import Foundation

/// Read-only representation of the bytes that an outgoing request will send.
///
/// A signer receives this value only after request interceptors and the active
/// refresh-token policy have finished adapting the request. File-backed bodies
/// point at an InnoNetwork-owned immutable snapshot, not at the caller's source
/// file, so the bytes hashed by a signer are the same bytes handed to
/// `URLSession.upload(for:fromFile:)`.
public enum RequestBody: Sendable {
    /// The request has no body.
    case none
    /// The request body is held in memory.
    case data(Data)
    /// The request body will be uploaded from this stable file snapshot.
    case file(URL)
}

/// Produces headers for the final outgoing request without being able to
/// replace its URL, method, or body.
///
/// Signers run after configuration-level and endpoint-level
/// ``RequestInterceptor`` values and after ``RefreshTokenPolicy`` applies its
/// current token. Configuration signers run first, followed by endpoint
/// signers. Each signer sees headers emitted by the preceding signer and may
/// return only headers, which the executor applies with single-value
/// replacement semantics.
///
/// The stage runs once per retry attempt and again after a refresh-token replay
/// so signatures always cover the request that reaches the transport.
///
/// Signed requests bypass response caching and in-flight request coalescing.
/// A signer may establish the authentication principal, so sharing under the
/// unsigned request identity could return one principal's response to another.
/// Circuit-breaker health remains keyed by the unsigned origin because it
/// represents transport availability rather than response identity.
public protocol RequestSigner: Sendable {
    /// Returns signature or late-authentication headers for `request`.
    ///
    /// - Parameters:
    ///   - request: The final adapted request envelope. Mutating this local
    ///     value cannot alter the executor-owned request.
    ///   - body: The exact body bytes that the transport will send.
    /// - Returns: Headers to merge into the outgoing request.
    func signatureHeaders(for request: URLRequest, body: RequestBody) async throws -> HTTPHeaders
}

package extension RequestBody {
    /// Streams the body through `consume` without forcing file-backed uploads
    /// into one large in-memory allocation.
    func forEachChunk(
        byteCount: Int = 64 * 1024,
        _ consume: (Data) throws -> Void
    ) throws {
        switch self {
        case .none:
            return
        case .data(let data):
            try Task.checkCancellation()
            try consume(data)
        case .file(let fileURL):
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }

            while true {
                try Task.checkCancellation()
                guard let chunk = try handle.read(upToCount: byteCount), !chunk.isEmpty else {
                    return
                }
                try consume(chunk)
            }
        }
    }
}

package extension BodySource {
    func signingBody(for request: URLRequest) throws -> RequestBody {
        switch self {
        case .file(let fileURL, _):
            return .file(fileURL)
        case .inline:
            guard request.httpBodyStream == nil else {
                throw NetworkError.configuration(
                    reason: .invalidRequest(
                        "RequestSigner cannot inspect URLRequest.httpBodyStream. Use RequestPayload.data(_:) or RequestPayload.fileURL(_:contentType:) for signed requests."
                    )
                )
            }
            if let body = request.httpBody {
                return .data(body)
            }
            return .none
        }
    }
}

package extension URLRequest {
    func preparingForSignedTransport() -> URLRequest {
        var prepared = self
        prepared.cachePolicy = .reloadIgnoringLocalCacheData

        let existing = prepared.value(forHTTPHeaderField: "Cache-Control")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let containsNoStore =
            existing?
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .contains("no-store") == true
        if !containsNoStore {
            let value = existing.flatMap { $0.isEmpty ? nil : "\($0), no-store" } ?? "no-store"
            prepared.setValue(value, forHTTPHeaderField: "Cache-Control")
        }
        return prepared
    }

    /// Whether the request carries a credential header: one of
    /// `HeaderValueNormalizer.defaultSensitiveHeaderNames` (`Authorization`,
    /// `Proxy-Authorization`, `Cookie`, `X-API-Key`, `X-Auth-Token`) or a
    /// header the configuration marks as sensitive.
    func carriesCredentialHeader(sensitiveHeaderNames: Set<String>) -> Bool {
        guard let fields = allHTTPHeaderFields, !fields.isEmpty else { return false }
        return fields.keys.contains { name in
            let lowercased = name.lowercased()
            return HeaderValueNormalizer.defaultSensitiveHeaderNames.contains(lowercased)
                || sensitiveHeaderNames.contains { $0.lowercased() == lowercased }
        }
    }
}

/// Keeps `URLSession`'s own cache out of a request that carries a credential.
///
/// `URLCache` keys entries by URL and ignores credential headers and cookies,
/// so a response fetched for one identity could otherwise be served to, or
/// stored for, the next identity that requests the same URL. Signed and
/// request-security transports already isolate themselves through
/// `preparingForSignedTransport()` and a restricted request context; this
/// covers every other way a credential reaches the request — a request
/// interceptor, a session token, or a cookie that the session's cookie store
/// adds — at the last point before transport.
///
/// A credentialed request never lets the per-task delegate store its response
/// in `URLCache`, and under the default `.useProtocolCachePolicy` it does not
/// read `URLCache` either (`.reloadIgnoringLocalCacheData`). The only
/// exceptions are the explicitly cache-first policies,
/// `.returnCacheDataElseLoad` and `.returnCacheDataDontLoad`, which ask for
/// `URLCache` by name. The library's own response cache, which keys entries
/// by credential fingerprint, is not affected.
package enum CredentialedURLCacheIsolation {
    /// Returns `request` and `context` as they must reach `session`.
    ///
    /// Callers call this after their last wait, right before the session
    /// sends the request. The cookie store is read here rather than reused
    /// from the cache key: the key is not built when neither the response
    /// cache nor coalescing is enabled, and the store can change while a
    /// request waits for rate limiting or admission after it was keyed.
    package static func isolate(
        _ request: URLRequest,
        context: NetworkRequestContext,
        sensitiveHeaderNames: Set<String>,
        session: any URLSessionProtocol
    ) -> (request: URLRequest, context: NetworkRequestContext) {
        switch request.cachePolicy {
        case .returnCacheDataElseLoad, .returnCacheDataDontLoad:
            // An explicit cache-first choice for this request.
            return (request, context)
        default:
            break
        }
        guard
            request.carriesCredentialHeader(sensitiveHeaderNames: sensitiveHeaderNames)
                || (session as? any CookieStoreSession)?.cookieStoreHeaderValue(for: request) != nil
        else {
            return (request, context)
        }
        guard request.cachePolicy == .useProtocolCachePolicy else {
            // Already bypasses cached data on load; a reload would still
            // store the response for the next reader of the shared cache.
            return (request, context.disallowingURLCacheStorage())
        }
        var isolated = request
        isolated.cachePolicy = .reloadIgnoringLocalCacheData
        return (isolated, context.disallowingURLCacheStorage())
    }
}
