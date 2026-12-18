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

    @Test("removeAll keeps out a response whose request was still in a request interceptor")
    func removeAllKeepsOutResponseOfRequestInInterceptor() async throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = try PersistentResponseCache(
            configuration: PersistentResponseCacheConfiguration(directoryURL: directory)
        )
        let session = NumberedUserSession()
        let interceptorGate = FirstCallerGate()
        let client = DefaultNetworkClient(
            configuration: NetworkConfiguration(
                baseURL: try #require(URL(string: "https://example.com")),
                requestInterceptors: [GatedRequestInterceptor(gate: interceptorGate)],
                responseCachePolicy: .cacheFirst(maxAge: .seconds(60)),
                responseCache: cache,
                responseBodyBufferingPolicy: .buffered(maxBytes: 1_024)
            ),
            session: session
        )
        let endpoint = EndpointBuilder<PersistentCacheUser>.get("/profile")

        // The previous account's request is still in an interceptor when the
        // app clears the cache, so it reaches the response cache only after
        // the removal.
        let inFlight = Task { try await client.request(endpoint) }
        await interceptorGate.waitUntilHolding()
        await cache.removeAll()
        await interceptorGate.open()
        #expect(try await inFlight.value.name == "response-1")

        #expect(await cache.statistics().entryCount == 0)
        #expect(try await client.request(endpoint).name == "response-2")
        #expect(try await client.request(endpoint).name == "response-2")
        #expect(await session.requestCount == 2)
    }

    @Test("removeAll keeps out a response whose request was waiting for a token refresh")
    func removeAllKeepsOutResponseOfRequestWaitingForRefresh() async throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = try PersistentResponseCache(
            configuration: PersistentResponseCacheConfiguration(
                directoryURL: directory,
                storesAuthenticatedResponses: true
            )
        )
        let session = NumberedUserSession()
        let refreshGate = FirstCallerGate()
        let tokens = SessionTokenStore(token: nil)
        let client = DefaultNetworkClient(
            configuration: NetworkConfiguration(
                baseURL: try #require(URL(string: "https://example.com")),
                refreshTokenPolicy: RefreshTokenPolicy(
                    currentToken: { await tokens.token },
                    refreshToken: {
                        await refreshGate.pass()
                        return await tokens.store("token-1")
                    }
                ),
                responseCachePolicy: .cacheFirst(maxAge: .seconds(60)),
                responseCache: cache,
                responseBodyBufferingPolicy: .buffered(maxBytes: 1_024)
            ),
            session: session
        )
        let endpoint = EndpointBuilder<PersistentCacheUser>.get("/profile").authentication(.required)

        // No token is stored yet, so the request refreshes one before it is
        // sent, and the app clears the cache while that refresh runs.
        let inFlight = Task { try await client.request(endpoint) }
        await refreshGate.waitUntilHolding()
        await cache.removeAll()
        await refreshGate.open()
        #expect(try await inFlight.value.name == "response-1")

        #expect(await cache.statistics().entryCount == 0)
        #expect(try await client.request(endpoint).name == "response-2")
        #expect(try await client.request(endpoint).name == "response-2")
        #expect(await session.requestCount == 2)
    }

    @Test("removeAll keeps out the response to a replay after a refresh it interrupted")
    func removeAllKeepsOutResponseOfReplayAfterRefresh() async throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = try PersistentResponseCache(
            configuration: PersistentResponseCacheConfiguration(
                directoryURL: directory,
                storesAuthenticatedResponses: true
            )
        )
        let session = NumberedUserSession(rejectingAuthorization: "Bearer token-1")
        let refreshGate = FirstCallerGate()
        let tokens = SessionTokenStore(token: "token-1")
        let client = DefaultNetworkClient(
            configuration: NetworkConfiguration(
                baseURL: try #require(URL(string: "https://example.com")),
                refreshTokenPolicy: RefreshTokenPolicy(
                    currentToken: { await tokens.token },
                    refreshToken: {
                        await refreshGate.pass()
                        return await tokens.store("token-2")
                    }
                ),
                responseCachePolicy: .cacheFirst(maxAge: .seconds(60)),
                responseCache: cache,
                responseBodyBufferingPolicy: .buffered(maxBytes: 1_024)
            ),
            session: session
        )
        let endpoint = EndpointBuilder<PersistentCacheUser>.get("/profile").authentication(.required)

        // The origin answers the first attempt with 401, and the app clears
        // the cache while the refresh it starts runs. The replay with the new
        // token takes a write token after the removal.
        let inFlight = Task { try await client.request(endpoint) }
        await refreshGate.waitUntilHolding()
        await cache.removeAll()
        await refreshGate.open()
        #expect(try await inFlight.value.name == "response-2")

        #expect(await cache.statistics().entryCount == 0)
        #expect(try await client.request(endpoint).name == "response-3")
        #expect(try await client.request(endpoint).name == "response-3")
        #expect(await session.requestCount == 3)
    }

    @Test("removeAll keeps out the response to a retry that starts after it")
    func removeAllKeepsOutResponseOfLaterRetry() async throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = try PersistentResponseCache(
            configuration: PersistentResponseCacheConfiguration(directoryURL: directory)
        )
        let session = NumberedUserSession(failingFirstRequestWith: URLError(.notConnectedToInternet))
        let networkGate = FirstCallerGate()
        let client = DefaultNetworkClient(
            configuration: NetworkConfiguration(
                baseURL: try #require(URL(string: "https://example.com")),
                retryPolicy: ExponentialBackoffRetryPolicy(
                    maxRetries: 1,
                    retryDelay: 0,
                    jitterRatio: 0,
                    waitsForNetworkChanges: true,
                    networkChangeTimeout: nil
                ),
                networkMonitor: GatedNetworkMonitor(gate: networkGate),
                responseCachePolicy: .cacheFirst(maxAge: .seconds(60)),
                responseCache: cache,
                responseBodyBufferingPolicy: .buffered(maxBytes: 1_024)
            ),
            session: session
        )
        let endpoint = EndpointBuilder<PersistentCacheUser>.get("/profile")

        // The first attempt finds the device offline, and the app clears the
        // cache while the request waits for the network to come back, so the
        // retry starts after the removal.
        let inFlight = Task { try await client.request(endpoint) }
        await networkGate.waitUntilHolding()
        await cache.removeAll()
        await networkGate.open()
        #expect(try await inFlight.value.name == "response-2")

        #expect(await cache.statistics().entryCount == 0)
        #expect(try await client.request(endpoint).name == "response-3")
        #expect(try await client.request(endpoint).name == "response-3")
        #expect(await session.requestCount == 3)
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

/// Answers each request at once with a numbered user that a cache may store
/// even for an authenticated request, except that a request carrying the
/// rejected `Authorization` value gets `401`, and the first request can fail
/// with the given error instead.
private actor NumberedUserSession: URLSessionProtocol {
    private(set) var requestCount = 0
    private let rejectedAuthorization: String?
    private let firstRequestError: URLError?

    init(rejectingAuthorization rejectedAuthorization: String? = nil, failingFirstRequestWith error: URLError? = nil) {
        self.rejectedAuthorization = rejectedAuthorization
        self.firstRequestError = error
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requestCount += 1
        let number = requestCount
        if number == 1, let firstRequestError {
            throw firstRequestError
        }
        let isRejected =
            rejectedAuthorization != nil
            && request.value(forHTTPHeaderField: "Authorization") == rejectedAuthorization
        guard let url = request.url,
            let response = HTTPURLResponse(
                url: url,
                statusCode: isRejected ? 401 : 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json", "Cache-Control": "public, max-age=60"]
            )
        else {
            throw URLError(.badURL)
        }
        let body = try JSONEncoder().encode(PersistentCacheUser(id: number, name: "response-\(number)"))
        return (body, response)
    }
}

/// Holds the first caller of ``pass()`` until the test opens the gate; later
/// callers pass at once.
private actor FirstCallerGate {
    private var isHolding = false
    private var isOpen = false
    private var holdingWaiters: [CheckedContinuation<Void, Never>] = []
    private var heldCaller: CheckedContinuation<Void, Never>?

    func pass() async {
        guard !isHolding else { return }
        isHolding = true
        for waiter in holdingWaiters { waiter.resume() }
        holdingWaiters.removeAll()
        if !isOpen {
            await withCheckedContinuation { heldCaller = $0 }
        }
    }

    func waitUntilHolding() async {
        guard !isHolding else { return }
        await withCheckedContinuation { holdingWaiters.append($0) }
    }

    func open() {
        isOpen = true
        heldCaller?.resume()
        heldCaller = nil
    }
}

private struct GatedRequestInterceptor: RequestInterceptor {
    let gate: FirstCallerGate

    func adapt(_ urlRequest: URLRequest) async throws -> URLRequest {
        await gate.pass()
        return urlRequest
    }
}

/// Reports the device offline, and holds the first wait for a network change
/// at the gate before it reports Wi-Fi.
private struct GatedNetworkMonitor: NetworkMonitoring {
    let gate: FirstCallerGate

    func currentSnapshot() async -> NetworkSnapshot? {
        NetworkSnapshot(status: .unsatisfied, interfaceTypes: [])
    }

    func waitForChange(from snapshot: NetworkSnapshot?, timeout: TimeInterval?) async -> NetworkSnapshot? {
        await gate.pass()
        return NetworkSnapshot(status: .satisfied, interfaceTypes: [.wifi])
    }
}

/// The app's stored session token.
private actor SessionTokenStore {
    private(set) var token: String?

    init(token: String?) {
        self.token = token
    }

    func store(_ token: String) -> String {
        self.token = token
        return token
    }
}
