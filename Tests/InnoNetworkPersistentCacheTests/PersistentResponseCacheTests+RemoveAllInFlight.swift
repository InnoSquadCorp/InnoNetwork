import Foundation
import InnoNetwork
import Testing

@testable import InnoNetworkPersistentCache

extension PersistentResponseCacheTests {
    @Test("removeAll keeps out a response that a client requested before it")
    func removeAllKeepsOutInFlightResponse() async throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = try PersistentResponseCache(
            configuration: PersistentResponseCacheConfiguration(directoryURL: directory)
        )
        let session = InFlightPersistentCacheSession()
        let client = DefaultNetworkClient(
            configuration: NetworkConfiguration(
                baseURL: try #require(URL(string: "https://example.com")),
                responseCachePolicy: .cacheFirst(maxAge: .seconds(60)),
                responseCache: cache,
                responseBodyBufferingPolicy: .buffered(maxBytes: 1_024)
            ),
            session: session
        )
        let endpoint = EndpointBuilder<PersistentCacheUser>.get("/profile")

        // The previous account's response is still in transport when the app
        // clears the cache, for example on sign-out.
        let inFlight = Task { try await client.request(endpoint) }
        await session.waitUntilFirstRequestStarted()
        await cache.removeAll()
        await session.releaseFirstRequest()
        #expect(try await inFlight.value.name == "response-1")

        #expect(await cache.statistics().entryCount == 0)
        // The next request reaches the origin, and its response is stored.
        #expect(try await client.request(endpoint).name == "response-2")
        #expect(try await client.request(endpoint).name == "response-2")
        #expect(await session.requestCount == 2)
    }
}

/// Answers each request with a numbered user, and holds the first response
/// until the test releases it.
private actor InFlightPersistentCacheSession: URLSessionProtocol {
    private(set) var requestCount = 0
    private var firstRequestStarted = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var firstResponseReleased = false
    private var firstResponseGate: CheckedContinuation<Void, Never>?

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requestCount += 1
        let number = requestCount
        if number == 1 {
            firstRequestStarted = true
            for waiter in startWaiters { waiter.resume() }
            startWaiters.removeAll()
            if !firstResponseReleased {
                await withCheckedContinuation { firstResponseGate = $0 }
            }
        }
        guard let url = request.url,
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json", "Cache-Control": "max-age=60"]
            )
        else {
            throw URLError(.badURL)
        }
        let body = try JSONEncoder().encode(PersistentCacheUser(id: number, name: "response-\(number)"))
        return (body, response)
    }

    func waitUntilFirstRequestStarted() async {
        guard !firstRequestStarted else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func releaseFirstRequest() {
        firstResponseReleased = true
        firstResponseGate?.resume()
        firstResponseGate = nil
    }
}
