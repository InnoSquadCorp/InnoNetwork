import Foundation
import InnoNetworkTestSupport
import Testing
import os

@testable import InnoNetwork

/// A request's cache policy, and whether the session's cookie store adds
/// cookies to it.
enum CookieStoreURLCacheCase: String, Sendable, CaseIterable {
    case storeCookiesUnderProtocolPolicy
    case noStoreCookiesUnderProtocolPolicy
    case storeCookiesUnderCacheFirstPolicy
    case storeCookiesUnderReloadPolicy

    var addsStoreCookies: Bool {
        self != .noStoreCookiesUnderProtocolPolicy
    }

    var configuredPolicy: URLRequest.CachePolicy {
        switch self {
        case .storeCookiesUnderProtocolPolicy, .noStoreCookiesUnderProtocolPolicy: .useProtocolCachePolicy
        case .storeCookiesUnderCacheFirstPolicy: .returnCacheDataElseLoad
        case .storeCookiesUnderReloadPolicy: .reloadIgnoringLocalCacheData
        }
    }

    var expectedPolicy: URLRequest.CachePolicy {
        self == .storeCookiesUnderProtocolPolicy ? .reloadIgnoringLocalCacheData : configuredPolicy
    }

    /// An explicitly cache-first request asks for `URLCache` by name.
    var expectsURLCacheStorage: Bool {
        self == .noStoreCookiesUnderProtocolPolicy || self == .storeCookiesUnderCacheFirstPolicy
    }
}

@Suite("Cookie-store requests and URLSession's cache", .timeLimit(.minutes(1)))
struct CookieStoreURLCacheIsolationTests {
    @Test(
        "A request with cookies from the cookie store neither reads nor stores URLSession's cache",
        arguments: [ResponseBodyBufferingPolicy.buffered(maxBytes: nil), .streaming(maxBytes: nil)]
    )
    func accountSwitchReachesOrigin(policy: ResponseBodyBufferingPolicy) async throws {
        let server = try CookieLoopbackHTTPServer { request in
            LoopbackHTTPResponse(
                headers: ["Content-Type": "application/json", "Cache-Control": "max-age=600"],
                body: #"{"value":"\#(request.headers["cookie"] ?? "none")"}"#
            )
        }
        defer { server.stop() }
        let urlCache = URLCache(memoryCapacity: 1_024 * 1_024, diskCapacity: 0)
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.urlCache = urlCache
        sessionConfiguration.requestCachePolicy = .useProtocolCachePolicy
        let cookieStore = try #require(sessionConfiguration.httpCookieStorage)
        let session = URLSession(configuration: sessionConfiguration)
        defer {
            session.invalidateAndCancel()
            urlCache.removeAllCachedResponses()
        }
        let client = DefaultNetworkClient(
            configuration: NetworkConfiguration(
                baseURL: server.baseURL,
                responseBodyBufferingPolicy: policy,
                allowsInsecureHTTP: true
            ),
            session: session
        )
        func signIn(_ account: String) throws {
            cookieStore.setCookie(
                try #require(
                    HTTPCookie(properties: [
                        .name: "sid", .value: account, .domain: "127.0.0.1", .path: "/account",
                    ])
                )
            )
        }
        let profile = EndpointBuilder<CookieProbeValue>.get("/account/profile")

        try signIn("account-a")
        #expect(try await client.request(profile).value == "sid=account-a")
        // The store holds no cookie for this path, so URLSession may cache it.
        #expect(try await client.request(EndpointBuilder<CookieProbeValue>.get("/public")).value == "none")
        let publicRequest = URLRequest(url: server.baseURL.appendingPathComponent("public"))
        var publicStored = false
        for _ in 0..<100 where !publicStored {
            publicStored = urlCache.cachedResponse(for: publicRequest) != nil
            if !publicStored { try await Task.sleep(for: .milliseconds(20)) }
        }
        // The anonymous response shows this session stores what it may. Once
        // it is stored, the response sent with account A's cookies must still
        // be absent.
        #expect(publicStored)
        let profileRequest = URLRequest(url: server.baseURL.appendingPathComponent("account/profile"))
        #expect(urlCache.cachedResponse(for: profileRequest) == nil)

        try signIn("account-b")
        #expect(try await client.request(profile).value == "sid=account-b")
        #expect(
            server.capturedRequests().filter { $0.path == "/account/profile" }.map { $0.headers["cookie"] }
                == ["sid=account-a", "sid=account-b"]
        )
    }

    @Test(
        "A request keeps out of URLCache exactly when the cookie store adds cookies and it is not cache-first",
        arguments: CookieStoreURLCacheCase.allCases
    )
    func requestIsolation(testCase: CookieStoreURLCacheCase) async throws {
        let session = CookieStoreRecordingSession(storeCookie: testCase.addsStoreCookies ? "sid=account-a" : nil)
        let client = DefaultNetworkClient(
            configuration: NetworkConfiguration(
                baseURL: try #require(URL(string: "https://api.example.com")),
                cachePolicy: testCase.configuredPolicy,
                responseBodyBufferingPolicy: .buffered(maxBytes: nil)
            ),
            session: session
        )

        _ = try await client.request(EndpointBuilder<CookieProbeValue>.get("/profile"))

        let requests = await session.requests
        let contexts = await session.contexts
        try #require(requests.count == 1 && contexts.count == 1)
        #expect(requests[0].cachePolicy == testCase.expectedPolicy)
        #expect(contexts[0].allowsURLCacheStorage == testCase.expectsURLCacheStorage)
    }

    @Test("A stream handshake with cookies from the cookie store keeps out of URLCache")
    func streamHandshakeIsolation() async throws {
        let session = CookieStoreRecordingSession(storeCookie: "sid=account-a")
        let client = DefaultNetworkClient(
            configuration: NetworkConfiguration(baseURL: try #require(URL(string: "https://api.example.com"))),
            session: session
        )

        await #expect(throws: NetworkError.self) {
            for try await _ in client.stream(CookieProbeStream()) {}
        }

        let requests = await session.requests
        let contexts = await session.contexts
        try #require(!requests.isEmpty && requests.count == contexts.count)
        #expect(requests.allSatisfy { $0.cachePolicy == .reloadIgnoringLocalCacheData })
        #expect(contexts.allSatisfy { !$0.allowsURLCacheStorage })
    }

    @Test("A stream handshake that waits for local quota is isolated by the cookies the store holds when it is sent")
    func streamHandshakeIsolationAfterQuotaWait() async throws {
        let clock = TestClock()
        let configuration = NetworkConfiguration(
            baseURL: try #require(URL(string: "https://api.example.com")),
            networkMonitor: nil,
            advancedRateLimitPolicy: AdvancedRateLimitPolicy(
                algorithm: .tokenBucket(capacity: 1, refillPerSecond: 0.1)
            )
        )
        let runtime = RequestExecutionRuntime(
            configuration: configuration,
            inFlight: InFlightRegistry(),
            clock: clock
        )
        // Spend the only token, so that the handshake waits for the next.
        let quotaRequest = URLRequest(url: try #require(URL(string: "https://api.example.com/events")))
        let reservation = try #require(try await runtime.rateLimit?.reserve(for: quotaRequest))
        #expect(await runtime.rateLimit?.commit(reservation) == nil)

        let session = CookieStoreRecordingSession(storeCookie: nil)
        let (sequence, sink) = StreamingOutputSequence<String>.make(buffering: .backpressured)
        let executor = StreamingExecutor(session: session, eventHub: NetworkEventHub())
        let execution = Task {
            await executor.run(
                request: CookieProbeStream(),
                requestID: UUID(),
                configuration: configuration,
                executionRuntime: runtime,
                sink: sink
            )
        }

        // The store holds no cookie when the handshake starts waiting; the
        // account signs in before it is sent.
        #expect(await clock.waitForWaiters(count: 1))
        session.setStoreCookie("sid=account-a")
        clock.advance(by: .seconds(10))

        var iterator = sequence.makeAsyncIterator()
        await #expect(throws: NetworkError.self) {
            _ = try await iterator.next()
        }
        await execution.value

        let requests = await session.requests
        let contexts = await session.contexts
        try #require(requests.count == 1 && contexts.count == 1)
        #expect(requests[0].cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(!contexts[0].allowsURLCacheStorage)
    }
}

private struct CookieProbeStream: StreamingAPIDefinition {
    typealias Output = String

    var path: String { "/events" }
    var method: HTTPMethod { .get }
    var sessionAuthentication: SessionAuthentication { .anonymous }

    func decode(line: String) throws -> String? {
        line.isEmpty ? nil : line
    }
}

/// Records what reaches transport. Its cookie store adds the cookie it holds
/// to a request without its own `Cookie` header, as URLSession's does.
private actor CookieStoreRecordingSession: CookieStoreSession {
    private let storeCookie: OSAllocatedUnfairLock<String?>
    private(set) var requests: [URLRequest] = []
    private(set) var contexts: [NetworkRequestContext] = []

    init(storeCookie: String?) {
        self.storeCookie = OSAllocatedUnfairLock(initialState: storeCookie)
    }

    /// Replaces the cookie the store holds, as signing in or out does.
    nonisolated func setStoreCookie(_ cookie: String?) {
        storeCookie.withLock { $0 = cookie }
    }

    nonisolated func cookieStoreHeaderValue(for request: URLRequest) -> String? {
        guard request.value(forHTTPHeaderField: "Cookie") == nil else { return nil }
        return storeCookie.withLock { $0 }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try response(for: request)
    }

    func data(for request: URLRequest, context: NetworkRequestContext) async throws -> (Data, URLResponse) {
        requests.append(request)
        contexts.append(context)
        return try response(for: request)
    }

    func bytes(for request: URLRequest, context: NetworkRequestContext) async throws -> (
        URLSession.AsyncBytes, URLResponse
    ) {
        requests.append(request)
        contexts.append(context)
        // Only the handshake that reaches transport is under test.
        throw URLError(.cannotConnectToHost)
    }

    private func response(for request: URLRequest) throws -> (Data, URLResponse) {
        guard let url = request.url,
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )
        else {
            throw URLError(.badURL)
        }
        return (Data(#"{"value":"ok"}"#.utf8), response)
    }
}
