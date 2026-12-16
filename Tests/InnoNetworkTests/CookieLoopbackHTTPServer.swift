import Foundation
import InnoNetworkTestSupport
import Network

/// One request as ``CookieLoopbackHTTPServer`` received it.
struct LoopbackHTTPRequest: Sendable, Equatable {
    let method: String
    let path: String
    /// Header values by lowercased name.
    let headers: [String: String]
}

/// The response that ``CookieLoopbackHTTPServer`` sends for one request.
struct LoopbackHTTPResponse: Sendable {
    var headers: [String: String] = [:]
    var body = ""
}

/// Loopback HTTP/1.1 server for tests of cookies and `URLCache`.
///
/// URLSession adds cookies from its cookie store, keeps `Set-Cookie` cookies
/// and reads and stores `URLCache` in its own HTTP handling, so these tests
/// need a real socket rather than a `URLProtocol` stub. Every response
/// closes its connection.
final class CookieLoopbackHTTPServer: @unchecked Sendable {
    typealias Responder = @Sendable (LoopbackHTTPRequest) -> LoopbackHTTPResponse

    private let listener: NWListener
    private let queue = DispatchQueue(label: "innonetwork.cookie-loopback-http-server")
    private let responder: Responder
    // Read and written only on `queue`.
    private var requests: [LoopbackHTTPRequest] = []
    // Written once, before the initializer returns.
    private var portValue: UInt16 = 0

    var baseURL: URL {
        URL(string: "http://127.0.0.1:\(portValue)")!
    }

    init(responder: @escaping Responder) throws {
        self.responder = responder
        let listener = try NWListener(using: .tcp, on: .any)
        self.listener = listener

        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state {
                ready.signal()
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        listener.start(queue: queue)

        guard ready.wait(timeout: .now() + TestWaitBudget.upperBound(2.0)) == .success,
            let port = listener.port
        else {
            listener.cancel()
            throw URLError(.cannotConnectToHost)
        }
        portValue = port.rawValue
    }

    func stop() {
        listener.cancel()
    }

    /// The requests received so far, in arrival order.
    func capturedRequests() -> [LoopbackHTTPRequest] {
        queue.sync { requests }
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(on: connection, accumulated: Data())
    }

    private func receive(on connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1_024) {
            [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var accumulated = accumulated
            if let data {
                accumulated.append(data)
            }
            if let request = Self.parseRequest(accumulated) {
                requests.append(request)
                respond(with: responder(request), on: connection)
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                receive(on: connection, accumulated: accumulated)
            }
        }
    }

    private func respond(with response: LoopbackHTTPResponse, on connection: NWConnection) {
        let body = Data(response.body.utf8)
        var head = "HTTP/1.1 200 OK\r\n"
        for (name, value) in response.headers.sorted(by: { $0.key < $1.key }) {
            head += "\(name): \(value)\r\n"
        }
        head += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        connection.send(
            content: Data(head.utf8) + body,
            completion: .contentProcessed { _ in
                connection.cancel()
            }
        )
    }

    /// Parses a request without a body once its header block is complete.
    private static func parseRequest(_ data: Data) -> LoopbackHTTPRequest? {
        guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)),
            let headerText = String(data: data[..<headerEnd.lowerBound], encoding: .utf8)
        else {
            return nil
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return LoopbackHTTPRequest(method: String(parts[0]), path: String(parts[1]), headers: headers)
    }
}
