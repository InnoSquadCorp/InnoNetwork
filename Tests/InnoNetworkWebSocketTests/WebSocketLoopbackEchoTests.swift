import Foundation
import InnoNetworkWebSocket
import Network
import Testing

/// Runs the public `WebSocketManager` API over a real `URLSession` against a
/// WebSocket server on the loopback interface.
///
/// The other messaging tests stub the URL task, and the nightly live smoke
/// needs a third-party echo server. This suite covers the smoke's path without
/// leaving the machine.
@Suite("WebSocket loopback echo")
struct WebSocketLoopbackEchoTests {
    @Test(
        "A real URLSession connects, echoes text and binary, gets a pong and closes normally",
        .timeLimit(.minutes(1))
    )
    func echoesPingsAndClosesNormally() async throws {
        let server = try await WebSocketEchoLoopbackServer()
        defer { server.stop() }

        // The pong and close waits have no deadline that a busy machine could
        // miss. If a frame never arrives, the time limit above ends the test.
        let manager = WebSocketManager(
            configuration: .advanced(
                connection: WebSocketConnectionPack(allowsInsecureWebSocket: true),
                liveness: WebSocketLivenessPack(
                    heartbeatInterval: 0,
                    pongTimeout: 0,
                    closeHandshakeTimeout: .seconds(120)
                ),
                reconnect: WebSocketReconnectPack(maxAttempts: 0)
            )
        )
        let task = await manager.connect(url: server.url)
        let events = await manager.events(for: task)
        // The server answers the opening handshake only from here on, so
        // `.connected` cannot be published before the stream is attached.
        async let accepted: Void = server.acceptConnection()

        let text = "loopback echo"
        // Longer than 65,535 bytes, so the frame needs the 64-bit length field.
        let binary = Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0) })
        var observed: [ObservedEvent] = []
        for await event in events {
            switch event {
            case .connected:
                observed.append(.connected)
                try await manager.send(task, string: text)
            case .string(let echo):
                observed.append(.text(echo))
                try await manager.send(task, message: binary)
            case .message(let echo):
                observed.append(.binary(echo))
                try await manager.ping(task)
                await manager.disconnect(task, closeCode: .normalClosure)
            case .ping(let context):
                observed.append(.ping(attempt: context.attemptNumber))
            case .pong(let context):
                observed.append(.pong(attempt: context.attemptNumber))
            case .disconnected:
                observed.append(.disconnected)
            case .error, .sendDropped:
                observed.append(.unexpected("\(event)"))
            }
        }

        #expect(
            observed == [
                .connected, .text(text), .binary(binary), .ping(attempt: 1), .pong(attempt: 1), .disconnected,
            ]
        )
        // This is the client's view of the close. `URLSession` can end the
        // connection before it has sent its close frame, so a check that the
        // server received that frame would fail now and then.
        #expect(await task.state == .disconnected)
        #expect(await task.closeDisposition == .manual(.normalClosure))
        #expect(await task.closeCode == .normalClosure)
        await accepted
        await manager.shutdown()
    }
}


/// The parts of a `WebSocketEvent` that the suite compares.
private enum ObservedEvent: Equatable {
    case connected
    case text(String)
    case binary(Data)
    case ping(attempt: Int)
    case pong(attempt: Int)
    case disconnected
    case unexpected(String)
}


/// A WebSocket echo server that listens on `127.0.0.1` only.
///
/// Network.framework is the RFC 6455 peer: it frames the messages and answers
/// the opening handshake, pings and the close frame. The server only sends
/// each text and binary message back.
private struct WebSocketEchoLoopbackServer: Sendable {
    let url: URL
    private let listener: NWListener
    private let connections: AsyncStream<NWConnection>
    private let queue = DispatchQueue(label: "innonetwork.websocket-echo-loopback")

    /// Starts listening and returns once the port is known.
    init() async throws {
        let webSocket = NWProtocolWebSocket.Options()
        webSocket.autoReplyPing = true
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(webSocket, at: 0)
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)

        let listener = try NWListener(using: parameters)
        let (connections, connectionContinuation) = AsyncStream.makeStream(of: NWConnection.self)
        let (states, stateContinuation) = AsyncStream.makeStream(of: NWListener.State.self)
        listener.newConnectionHandler = { connectionContinuation.yield($0) }
        listener.stateUpdateHandler = { stateContinuation.yield($0) }
        listener.start(queue: queue)

        waitForPort: for await state in states {
            switch state {
            case .ready:
                break waitForPort
            case .failed(let error), .waiting(let error):
                listener.cancel()
                throw error
            default:
                continue
            }
        }
        guard let port = listener.port?.rawValue, let url = URL(string: "ws://127.0.0.1:\(port)/echo") else {
            listener.cancel()
            throw URLError(.cannotConnectToHost)
        }
        self.url = url
        self.listener = listener
        self.connections = connections
    }

    func stop() {
        listener.cancel()
    }

    /// Accepts the next connection and echoes its messages until it ends.
    ///
    /// A client's opening handshake stays unanswered until this runs.
    func acceptConnection() async {
        guard let connection = await connections.first(where: { _ in true }) else { return }
        Self.echoMessages(on: connection)
        connection.start(queue: queue)
    }

    private static func echoMessages(on connection: NWConnection) {
        connection.receiveMessage { content, context, _, error in
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
            guard error == nil, let metadata = metadata as? NWProtocolWebSocket.Metadata else {
                connection.cancel()
                return
            }
            if metadata.opcode == .text || metadata.opcode == .binary {
                let echo = NWProtocolWebSocket.Metadata(opcode: metadata.opcode)
                connection.send(
                    content: content,
                    contentContext: NWConnection.ContentContext(identifier: "echo", metadata: [echo]),
                    isComplete: true,
                    // Cancelling also fails the pending receive.
                    completion: .contentProcessed { if $0 != nil { connection.cancel() } }
                )
            }
            echoMessages(on: connection)
        }
    }
}
