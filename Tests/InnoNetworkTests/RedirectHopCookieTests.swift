import Foundation
import Testing
import os

@testable import InnoNetwork

private struct RedirectHopProbeEndpoint: APIDefinition {
    typealias Parameter = EmptyParameter
    typealias APIResponse = RedirectHopProbeResponse

    var sessionAuthentication: SessionAuthentication { .anonymous }
    var method: HTTPMethod { .get }
    var path: String { "/profile" }
}

private struct RedirectHopProbeResponse: Codable, Sendable, Equatable {
    let serial: Int
    let account: String
}

/// Redirects every request for an apex host to the same path on its `www`
/// host, which answers with a fresh serial number and a cacheable
/// `Cache-Control`. A response served from the cache is the only way two
/// calls return the same serial. Counts are kept per apex host: every test
/// uses its own.
private final class RedirectingOriginURLProtocol: URLProtocol {
    nonisolated(unsafe) private static var answered: [String: Int] = [:]
    private static let lock = NSLock()

    static func answeredCount(apex: String) -> Int {
        lock.withLock { answered[apex] ?? 0 }
    }

    static func reset(apex: String) {
        lock.withLock { answered[apex] = nil }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host,
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        guard host.hasPrefix("www.") else {
            components.host = "www.\(host)"
            guard let target = components.url,
                let redirect = HTTPURLResponse(
                    url: url,
                    statusCode: 302,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": target.absoluteString, "Content-Length": "0"]
                )
            else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            var next = request
            next.url = target
            // Do not end a followed redirect here: URLSession may apply a
            // terminal event reported after `wasRedirectedTo` to the task.
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: redirect)
            return
        }
        let apex = String(host.dropFirst("www.".count))
        let serial = Self.lock.withLock { () -> Int in
            Self.answered[apex, default: 0] += 1
            return Self.answered[apex] ?? 0
        }
        let account = request.value(forHTTPHeaderField: "Cookie") ?? "none"
        do {
            let data = try JSONEncoder().encode(RedirectHopProbeResponse(serial: serial, account: account))
            guard
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Cache-Control": "max-age=600",
                        "Content-Length": "\(data.count)",
                        "Content-Type": "application/json",
                    ]
                )
            else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}

/// A cached client on a session whose cookie store the test signs in and
/// out of. The client requests the apex host, which redirects to `www`.
private struct RedirectHopCacheHarness {
    let apex: String
    let jar: HTTPCookieStorage
    let session: URLSession
    let client: DefaultNetworkClient

    init() throws {
        apex = "redirect-hop-\(UUID().uuidString.lowercased()).example.com"
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [RedirectingOriginURLProtocol.self]
        sessionConfiguration.urlCache = nil
        jar = try #require(sessionConfiguration.httpCookieStorage)
        session = URLSession(configuration: sessionConfiguration)
        client = DefaultNetworkClient(
            configuration: makeTestNetworkConfiguration(
                baseURL: "https://\(apex)/v1",
                responseCachePolicy: .cacheFirst(maxAge: .seconds(600)),
                responseCache: InMemoryResponseCache()
            ),
            session: session
        )
    }

    var answeredCount: Int { RedirectingOriginURLProtocol.answeredCount(apex: apex) }

    /// Signs in with a session cookie that only the redirect target gets, as
    /// a host-only cookie of the `www` host is.
    func signInOnRedirectTarget(as account: String) {
        signIn(domain: "www.\(apex)", as: account)
    }

    /// Signs in with a session cookie that both hosts get.
    func signInOnBothHosts(as account: String) {
        signIn(domain: ".\(apex)", as: account)
    }

    private func signIn(domain: String, as account: String) {
        for cookie in jar.cookies ?? [] {
            jar.deleteCookie(cookie)
        }
        if let cookie = HTTPCookie(properties: [.domain: domain, .path: "/", .name: "session", .value: account]) {
            jar.setCookie(cookie)
        }
    }

    func fetch() async throws -> Int {
        try await client.request(RedirectHopProbeEndpoint()).serial
    }

    func tearDown() {
        session.invalidateAndCancel()
        RedirectingOriginURLProtocol.reset(apex: apex)
    }
}

/// A session that answers every request as if its origin had redirected it
/// to the same path on the `www` host and, like URLSession, adds the session
/// cookie from its store to that hop. The store holds a cookie for the `www`
/// host only, so the request URL, which the coalescing key reads, never gets
/// one. Every request waits at the origin until the test releases them.
private actor RedirectingCookieSession: CookieStoreSession {
    private nonisolated let cookieStore = OSAllocatedUnfairLock<String?>(initialState: nil)
    private let statusCode: Int
    private var sentCount = 0
    private var isReleased = false
    private var heldRequests: [CheckedContinuation<Void, Never>] = []
    private var sentCountWaiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

    /// - Parameter statusCode: The status the redirect target answers with.
    init(statusCode: Int = 200) {
        self.statusCode = statusCode
    }

    nonisolated func signIn(as account: String) {
        cookieStore.withLock { $0 = account }
    }

    nonisolated func cookieStoreHeaderValue(for request: URLRequest) -> String? {
        guard request.url?.host?.hasPrefix("www.") == true else { return nil }
        return cookieStore.withLock { $0 }.map { "session=\($0)" }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        // The redirect hop carries the store's cookies as they are when the
        // request is sent.
        let account = cookieStore.withLock { $0 } ?? "anonymous"
        sentCount += 1
        let ready = sentCountWaiters.filter { sentCount >= $0.target }
        sentCountWaiters.removeAll { sentCount >= $0.target }
        for waiter in ready {
            waiter.continuation.resume()
        }
        if !isReleased {
            await withCheckedContinuation { continuation in
                heldRequests.append(continuation)
            }
        }
        guard let url = request.url, let host = url.host,
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else {
            throw URLError(.badURL)
        }
        components.host = "www.\(host)"
        guard let finalURL = components.url,
            let response = HTTPURLResponse(
                url: finalURL,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )
        else {
            throw URLError(.badServerResponse)
        }
        let body = RedirectHopProbeResponse(serial: sentCount, account: account)
        return (try JSONEncoder().encode(body), response)
    }

    func release() {
        isReleased = true
        let held = heldRequests
        heldRequests.removeAll()
        for request in held {
            request.resume()
        }
    }

    func waitForSentRequests(atLeast target: Int) async {
        guard sentCount < target else { return }
        await withCheckedContinuation { continuation in
            sentCountWaiters.append((target, continuation))
        }
    }

    var sentRequestCount: Int { sentCount }
}

@Suite("Cookies that a redirect hop carries", .timeLimit(.minutes(1)))
struct RedirectHopCookieTests {
    @Test("A redirected response is not stored when the store adds cookies for its URL that the key does not name")
    func redirectTargetCookiesKeepResponseOutOfCache() async throws {
        let harness = try RedirectHopCacheHarness()
        defer { harness.tearDown() }

        harness.signInOnRedirectTarget(as: "account-a")
        let first = try await harness.fetch()
        harness.signInOnRedirectTarget(as: "account-b")
        let second = try await harness.fetch()

        #expect(first == 1)
        #expect(second == 2, "account B received the response cached for account A")
        #expect(harness.answeredCount == 2)
    }

    @Test("A redirected response is stored when the store adds the same cookies for both URLs")
    func redirectWithSameCookiesIsStored() async throws {
        let harness = try RedirectHopCacheHarness()
        defer { harness.tearDown() }

        harness.signInOnBothHosts(as: "account-a")
        let first = try await harness.fetch()
        let second = try await harness.fetch()

        #expect(first == 1)
        #expect(second == 1)
        #expect(harness.answeredCount == 1)
    }

    @Test("A caller that joined a redirected transport sends its own request when the target's cookies are not keyed")
    func joinedCallerSendsOwnRequestAfterRedirect() async throws {
        let session = RedirectingCookieSession()
        let client = DefaultNetworkClient(
            configuration: makeTestNetworkConfiguration(
                baseURL: "https://coalescing-redirect.example.com/v1",
                requestCoalescingPolicy: .getOnly
            ),
            session: session
        )

        session.signIn(as: "account-a")
        let requestForA = Task { try await client.request(RedirectHopProbeEndpoint()) }
        // A's request has left with A's cookies on the redirect hop.
        await session.waitForSentRequests(atLeast: 1)
        session.signIn(as: "account-b")
        let requestForB = Task { try await client.request(RedirectHopProbeEndpoint()) }
        await client.waitForCoalescedCallerCount(atLeast: 2)
        await session.release()

        #expect(try await requestForA.value.account == "account-a")
        #expect(
            try await requestForB.value.account == "account-b",
            "account B received the response sent with account A's cookies"
        )
        #expect(await session.sentRequestCount == 2)
    }

    @Test("Callers still share a redirected transport when the store adds no cookies for its target")
    func redirectWithoutCookiesIsShared() async throws {
        let session = RedirectingCookieSession()
        let client = DefaultNetworkClient(
            configuration: makeTestNetworkConfiguration(
                baseURL: "https://coalescing-redirect.example.com/v1",
                requestCoalescingPolicy: .getOnly
            ),
            session: session
        )

        let first = Task { try await client.request(RedirectHopProbeEndpoint()) }
        await session.waitForSentRequests(atLeast: 1)
        let second = Task { try await client.request(RedirectHopProbeEndpoint()) }
        await client.waitForCoalescedCallerCount(atLeast: 2)
        await session.release()

        #expect(try await first.value == RedirectHopProbeResponse(serial: 1, account: "anonymous"))
        #expect(try await second.value == RedirectHopProbeResponse(serial: 1, account: "anonymous"))
        #expect(await session.sentRequestCount == 1)
    }

    @Test("A joined caller that must send its own request is refused while the shared response opened the circuit")
    func joinedCallerRechecksCircuitBeforeOwnRequest() async throws {
        let session = RedirectingCookieSession(statusCode: 503)
        let client = DefaultNetworkClient(
            configuration: makeTestNetworkConfiguration(
                baseURL: "https://coalescing-redirect-circuit.example.com/v1",
                requestCoalescingPolicy: .getOnly,
                circuitBreakerPolicy: CircuitBreakerPolicy(failureThreshold: 1, windowSize: 1)
            ),
            session: session
        )

        session.signIn(as: "account-a")
        let first = Task { try await client.request(RedirectHopProbeEndpoint()) }
        await session.waitForSentRequests(atLeast: 1)
        let joined = Task { try await client.request(RedirectHopProbeEndpoint()) }
        await client.waitForCoalescedCallerCount(atLeast: 2)
        // The 503 opens the circuit before the joined caller learns that the
        // response, sent with the store's cookies, is not its own.
        await session.release()

        await #expect(throws: NetworkError.self) { try await first.value }
        do {
            _ = try await joined.value
            Issue.record("the joined caller's own request succeeded")
        } catch let error as NetworkError {
            guard case .policyRejected(.circuitOpen) = error else {
                Issue.record("expected the open circuit to refuse the request, got \(error)")
                return
            }
        }
        #expect(await session.sentRequestCount == 1)
    }

    @Test("URLs whose paths differ only in percent-encoding do not share a cookie scope")
    func percentEncodedPathIsItsOwnCookieScope() throws {
        let host = "cookie-scope-\(UUID().uuidString.lowercased()).example.com"
        let plain = try #require(URL(string: "https://\(host)/a/b"))
        let encoded = try #require(URL(string: "https://\(host)/a%2Fb"))
        let otherQuery = try #require(URL(string: "https://\(host)/a/b?page=2"))
        // `URL.path` decodes both paths alike, but a cookie store matches a
        // cookie's path against the path as sent.
        #expect(plain.path == encoded.path)
        let jar = try #require(URLSessionConfiguration.ephemeral.httpCookieStorage)
        let cookie = try #require(
            HTTPCookie(properties: [.domain: host, .path: "/a/", .name: "session", .value: "account-a"])
        )
        jar.setCookie(cookie)
        #expect(jar.cookies(for: plain)?.map(\.value) == ["account-a"])
        #expect(jar.cookies(for: encoded)?.isEmpty ?? true)

        #expect(RequestExecutor.sharesCookieScope(plain, encoded) == false)
        #expect(RequestExecutor.sharesCookieScope(plain, otherQuery))
    }
}
