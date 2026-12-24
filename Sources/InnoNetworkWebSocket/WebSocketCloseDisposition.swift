import Foundation
import InnoNetwork

/// Observable classification of how a WebSocket connection terminated. The
/// library classifies every close into one of these cases so the manager can
/// decide whether to reconnect; exposing the enum publicly lets consumers
/// observe that same classification via ``WebSocketTask/closeDisposition``
/// and branch their own UX on it (e.g. surface a "retrying..." state for
/// ``WebSocketCloseDisposition/peerRetryable(_:_:)`` or distinguish
/// ``WebSocketCloseDisposition/peerApplicationFailure(_:_:)`` from RFC
/// protocol failures).
///
/// The *classification policy* (how a specific close code or status code
/// maps to a case) remains library-owned — the static `classifyPeerClose`
/// and `classifyHandshake` factories stay `package`-scoped. Consumers only
/// read the result, they do not customize the mapping.
///
/// > Note: New cases may be added in minor releases. When switching
/// > exhaustively, prefer `@unknown default` to stay forward compatible.
public enum WebSocketCloseDisposition: Sendable, Equatable {
    /// Client invoked ``WebSocketManager/disconnect(_:closeCode:)`` or
    /// ``WebSocketManager/disconnectAll(closeCode:)``. Reconnect is
    /// disabled for this path.
    case manual(WebSocketCloseCode)
    /// Peer closed normally (1000 Normal Closure). No reconnect.
    case peerNormal(WebSocketCloseCode, String?)
    /// Peer closed with a retryable code (1001 Going Away, 1005 No Status
    /// Received, 1011 Internal
    /// Server Error, 1012 Service Restart, 1013 Try Again Later, 1014
    /// Bad Gateway, 1015 TLS Handshake Failure, 1006 Abnormal Closure).
    /// Reconnect will be attempted per the configuration's backoff policy.
    case peerRetryable(WebSocketCloseCode, String?)
    /// Peer closed with an RFC-defined protocol or policy failure
    /// (1002, 1003, 1007, 1008, 1009, 1010). No reconnect.
    case peerProtocolFailure(WebSocketCloseCode, String?)
    /// Peer closed with an application-defined custom code. No reconnect.
    case peerApplicationFailure(WebSocketCloseCode, String?)
    /// Peer closed with a terminal code that predates the split between RFC
    /// protocol failures and application-defined failures.
    /// No reconnect.
    case peerTerminal(WebSocketCloseCode, String?)
    /// Handshake responded with HTTP 401. Terminal.
    case handshakeUnauthorized(Int)
    /// Handshake responded with HTTP 403. Terminal.
    case handshakeForbidden(Int)
    /// Handshake responded with a retryable server error: `429`, or a `5xx`
    /// other than `501`, `505`, `506`, `508`, `510` and `511`. Reconnect
    /// attempted.
    case handshakeServerUnavailable(Int)
    /// Transient network-layer error during handshake (DNS, connection
    /// lost, timeout). Reconnect attempted.
    case handshakeTransientNetwork(SendableUnderlyingError)
    /// Handshake responded with a status that every attempt reproduces: a
    /// `4xx` other than 401/403, a permanent server failure (`501`, `505`,
    /// `506`, `508`, `510`, `511`), or a `2xx`/`3xx` that does not upgrade
    /// the connection. No reconnect.
    case handshakeTerminalHTTP(Int)
    /// Network-layer error during handshake that reconnecting cannot cure:
    /// the system does not trust the server certificate, the client
    /// certificate or credential was refused, the URL is malformed or
    /// unsupported, App Transport Security blocks it, or the redirects loop.
    /// No reconnect.
    case handshakeTerminalNetwork(SendableUnderlyingError)
    /// Client initiated a close, and the manager did not process the
    /// system's report of it within the close-handshake timeout. The report
    /// can be missing, or it can have arrived in time and still be waiting
    /// behind other events of the same manager, for example while a callback
    /// handler runs. Treated as terminal.
    case handshakeTimeout(WebSocketCloseCode)
    /// A transport-level error surfaced after the handshake completed
    /// (e.g. ping timeout, read error). Reconnect attempted.
    case transportFailure(WebSocketError)

    /// Whether the reconnect coordinator should attempt another connection
    /// after observing this disposition. Mirrors the library's internal
    /// policy.
    public var shouldReconnect: Bool {
        switch self {
        case .peerRetryable, .handshakeServerUnavailable, .handshakeTransientNetwork, .transportFailure:
            return true
        case .manual, .peerNormal, .peerProtocolFailure, .peerApplicationFailure, .peerTerminal,
            .handshakeUnauthorized, .handshakeForbidden, .handshakeTerminalHTTP, .handshakeTerminalNetwork,
            .handshakeTimeout:
            return false
        }
    }

    /// Classifies a peer-initiated close using the library's typed close-code
    /// enum. Package-scoped: the classification policy is library-owned.
    /// Consumers observe the result via
    /// ``WebSocketTask/closeDisposition``.
    package static func classifyPeerClose(
        _ code: WebSocketCloseCode,
        reason: String?
    ) -> WebSocketCloseDisposition {
        switch code {
        case .normalClosure:
            return .peerNormal(code, reason)
        case .goingAway,
            .abnormalClosure,
            .internalServerError,
            .serviceRestart,
            .tryAgainLater,
            .badGateway,
            .tlsHandshakeFailure,
            .noStatusReceived:
            return .peerRetryable(code, reason)
        case .unsupportedData,
            .invalidFramePayloadData,
            .policyViolation,
            .messageTooBig,
            .mandatoryExtensionMissing,
            .protocolError:
            return .peerProtocolFailure(code, reason)
        case .custom:
            return .peerApplicationFailure(code, reason)
        }
    }

    package static func classifyHandshake(
        statusCode: Int?,
        error: SendableUnderlyingError
    ) -> WebSocketCloseDisposition {
        if let statusCode {
            switch statusCode {
            case 401:
                return .handshakeUnauthorized(statusCode)
            case 403:
                return .handshakeForbidden(statusCode)
            case 429:
                return .handshakeServerUnavailable(statusCode)
            case 500...599 where NetworkError.isTransientServerFailure(statusCode: statusCode):
                return .handshakeServerUnavailable(statusCode)
            case 200...599:
                // The server answered without upgrading the connection
                // (`2xx`/`3xx`), refused the request (`4xx`), or reported a
                // server failure that every attempt reproduces (`501`,
                // `505`, `506`, `508`, `510`, `511`).
                return .handshakeTerminalHTTP(statusCode)
            default:
                return .transportFailure(.connectionFailed(error))
            }
        }

        if isTransientNetworkError(error) {
            return .handshakeTransientNetwork(error)
        }

        // The same `URLError` codes the request pipeline never retries: an
        // untrusted server certificate, a refused credential, a malformed or
        // unsupported URL, an App Transport Security block, or a redirect
        // loop. Reconnecting reproduces them.
        if NetworkError.isDeterministicTransportFailure(error) {
            return .handshakeTerminalNetwork(error)
        }

        return .transportFailure(.connectionFailed(error))
    }

    private static func isTransientNetworkError(_ error: SendableUnderlyingError) -> Bool {
        guard error.domain == NSURLErrorDomain else { return false }
        let code = URLError.Code(rawValue: error.code)

        // Prefer the typed `.reachability` classification so WebSocket and
        // request-pipeline transience semantics stay aligned: if a URLError
        // code is recognised as reachability by `NetworkError.mapTransportError`,
        // it is transient by construction.
        if case .reachability = NetworkError.mapTransportError(URLError(code)) {
            return true
        }

        // Remaining transient URLError codes that classify outside the
        // `.reachability` set (timeouts, captive-portal/socket refusal, TLS
        // failures the user can recover from). Carrier-side blocking —
        // `dataNotAllowed`, `internationalRoamingOff`, `callIsActive` — is
        // `.reachability(.cellularDataUnavailable)` and handled above.
        switch code {
        case .timedOut,
            .cannotConnectToHost,
            .resourceUnavailable,
            .secureConnectionFailed:
            return true
        default:
            return false
        }
    }

    public static func == (lhs: WebSocketCloseDisposition, rhs: WebSocketCloseDisposition) -> Bool {
        switch (lhs, rhs) {
        case (.manual(let l), .manual(let r)):
            return l == r
        case (.peerNormal(let lc, let lr), .peerNormal(let rc, let rr)):
            return lc == rc && lr == rr
        case (.peerRetryable(let lc, let lr), .peerRetryable(let rc, let rr)):
            return lc == rc && lr == rr
        case (.peerProtocolFailure(let lc, let lr), .peerProtocolFailure(let rc, let rr)):
            return lc == rc && lr == rr
        case (.peerApplicationFailure(let lc, let lr), .peerApplicationFailure(let rc, let rr)):
            return lc == rc && lr == rr
        case (.peerTerminal(let lc, let lr), .peerTerminal(let rc, let rr)):
            return lc == rc && lr == rr
        case (.handshakeUnauthorized(let l), .handshakeUnauthorized(let r)):
            return l == r
        case (.handshakeForbidden(let l), .handshakeForbidden(let r)):
            return l == r
        case (.handshakeServerUnavailable(let l), .handshakeServerUnavailable(let r)):
            return l == r
        case (.handshakeTransientNetwork(let l), .handshakeTransientNetwork(let r)):
            return l == r
        case (.handshakeTerminalHTTP(let l), .handshakeTerminalHTTP(let r)):
            return l == r
        case (.handshakeTerminalNetwork(let l), .handshakeTerminalNetwork(let r)):
            return l == r
        case (.handshakeTimeout(let l), .handshakeTimeout(let r)):
            return l == r
        case (.transportFailure(let l), .transportFailure(let r)):
            return l == r
        default:
            return false
        }
    }
}
