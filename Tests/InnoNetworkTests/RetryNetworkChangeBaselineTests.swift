import Foundation
import Testing

@testable import InnoNetwork

private struct BaselineProbeEndpoint: APIDefinition {
    typealias Parameter = EmptyParameter
    typealias APIResponse = BaselineProbeResponse

    var sessionAuthentication: SessionAuthentication { .anonymous }
    var method: HTTPMethod { .get }
    var path: String { "/probe" }
}

private struct BaselineProbeResponse: Codable, Sendable, Equatable {
    let value: String
}

/// A monitor whose path the test moves, and which records the snapshot every
/// wait for a change starts from. A wait reports `recoveredPath` at once.
private actor PathRecordingMonitor: NetworkMonitoring {
    private var current: NetworkSnapshot?
    private let recoveredPath: NetworkSnapshot
    private(set) var waitBaselines: [NetworkSnapshot?] = []

    init(current: NetworkSnapshot, recoveredPath: NetworkSnapshot) {
        self.current = current
        self.recoveredPath = recoveredPath
    }

    func move(to snapshot: NetworkSnapshot) {
        current = snapshot
    }

    func currentSnapshot() async -> NetworkSnapshot? { current }

    func waitForChange(from snapshot: NetworkSnapshot?, timeout: TimeInterval?) async -> NetworkSnapshot? {
        waitBaselines.append(snapshot)
        current = recoveredPath
        return recoveredPath
    }
}

/// Fails the first request with a connectivity error after moving the
/// monitor's path to `pathAtFailure`, as a path that changes while the
/// request is in flight does, and answers every later request.
private final class PathChangingSession: URLSessionProtocol, Sendable {
    private let monitor: PathRecordingMonitor
    private let pathAtFailure: NetworkSnapshot
    private let sent = Counter()

    init(monitor: PathRecordingMonitor, pathAtFailure: NetworkSnapshot) {
        self.monitor = monitor
        self.pathAtFailure = pathAtFailure
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard await sent.increment() > 1 else {
            await monitor.move(to: pathAtFailure)
            throw URLError(.notConnectedToInternet)
        }
        guard let url = request.url,
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )
        else {
            throw URLError(.badServerResponse)
        }
        return (try JSONEncoder().encode(BaselineProbeResponse(value: "ok")), response)
    }

    var sentCount: Int {
        get async { await sent.value }
    }

    private actor Counter {
        private(set) var value = 0

        func increment() -> Int {
            value += 1
            return value
        }
    }
}

@Suite("The path a connectivity failure is judged against")
struct RetryNetworkChangeBaselineTests {
    private static let wifi = NetworkSnapshot(status: .satisfied, interfaceTypes: [.wifi])
    private static let cellular = NetworkSnapshot(status: .satisfied, interfaceTypes: [.cellular])
    private static let offline = NetworkSnapshot(status: .unsatisfied, interfaceTypes: [])

    private static func makeClient(
        monitor: PathRecordingMonitor,
        session: PathChangingSession
    ) -> DefaultNetworkClient {
        DefaultNetworkClient(
            configuration: makeTestNetworkConfiguration(
                baseURL: "https://api.example.com",
                retryPolicy: ExponentialBackoffRetryPolicy(
                    maxRetries: 3,
                    retryDelay: 0,
                    jitterRatio: 0,
                    waitsForNetworkChanges: true,
                    networkChangeTimeout: 30
                ),
                networkMonitor: monitor
            ),
            session: session
        )
    }

    @Test("A path that went down during the request is the one the retry waits out")
    func retryWaitsOutThePathAtFailure() async throws {
        let monitor = PathRecordingMonitor(current: Self.wifi, recoveredPath: Self.wifi)
        let session = PathChangingSession(monitor: monitor, pathAtFailure: Self.offline)
        let client = Self.makeClient(monitor: monitor, session: session)

        let response = try await client.request(BaselineProbeEndpoint())

        #expect(response.value == "ok")
        // Waiting from the path the request started on would end at once,
        // because the path already differs from it, and spend the retry on
        // the same outage.
        #expect(await monitor.waitBaselines == [Self.offline])
        #expect(await session.sentCount == 2)
    }

    @Test("A path that moved to another working one during the request needs no wait")
    func retryDoesNotWaitAfterPathMovedToWorkingOne() async throws {
        let monitor = PathRecordingMonitor(current: Self.wifi, recoveredPath: Self.wifi)
        let session = PathChangingSession(monitor: monitor, pathAtFailure: Self.cellular)
        let client = Self.makeClient(monitor: monitor, session: session)

        let response = try await client.request(BaselineProbeEndpoint())

        #expect(response.value == "ok")
        #expect(await monitor.waitBaselines.isEmpty)
        #expect(await session.sentCount == 2)
    }
}
