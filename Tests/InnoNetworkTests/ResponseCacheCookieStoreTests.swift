import Foundation
import InnoNetworkTestSupport
import Testing

@testable import InnoNetwork

private struct CookieStoreProbeEndpoint: APIDefinition {
    typealias Parameter = EmptyParameter
    typealias APIResponse = CookieStoreProbeResponse

    var sessionAuthentication: SessionAuthentication { .anonymous }
    var method: HTTPMethod { .get }
    var path: String { "/profile" }
}

private struct CookieStoreProbeResponse: Codable, Sendable, Equatable {
    let serial: Int
}

/// Answers every request with a fresh serial number and a cacheable
/// `Cache-Control`, so a response served from the cache is the only way two
/// calls can return the same serial. A test may also run a hook when the
/// request arrives, standing in for an account switch at send time. State is
/// kept per host: every test uses its own host.
private final class CookieStoreOriginURLProtocol: URLProtocol {
    private struct HostState {
        var requestCount = 0
        var onRequest: (@Sendable () -> Void)?
    }

    nonisolated(unsafe) private static var states: [String: HostState] = [:]
    private static let lock = NSLock()

    static func register(host: String, onRequest: (@Sendable () -> Void)? = nil) {
        lock.lock()
        states[host] = HostState(onRequest: onRequest)
        lock.unlock()
    }

    static func setOnRequest(host: String, _ onRequest: (@Sendable () -> Void)?) {
        lock.lock()
        states[host, default: HostState()].onRequest = onRequest
        lock.unlock()
    }

    static func requestCount(host: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return states[host]?.requestCount ?? 0
    }

    static func reset(host: String) {
        lock.lock()
        states[host] = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.lock.lock()
        Self.states[host, default: HostState()].requestCount += 1
        let serial = Self.states[host]?.requestCount ?? 0
        let onRequest = Self.states[host]?.onRequest
        Self.lock.unlock()
        onRequest?()

        do {
            let data = try JSONEncoder().encode(CookieStoreProbeResponse(serial: serial))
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

/// Counts finished stale-while-revalidate refreshes. The refresh publishes
/// its terminal event after its store attempt, so a test that waits for it
/// sees the cache as the refresh left it.
private actor CookieStoreRevalidationObserver: NetworkEventObserving {
    private var finishedCount = 0
    private var waiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func handle(_ event: NetworkEvent) async {
        guard case .cacheRevalidation(_, let state) = event else { return }
        switch state {
        case .scheduled:
            return
        case .completed, .notModified, .failed:
            finishedCount += 1
            let ready = waiters.filter { finishedCount >= $0.target }
            waiters.removeAll { finishedCount >= $0.target }
            for waiter in ready {
                waiter.continuation.resume()
            }
        }
    }

    func waitForFinished(_ target: Int) async {
        guard finishedCount < target else { return }
        await withCheckedContinuation { continuation in
            waiters.append((target, continuation))
        }
    }
}

/// A client on an injected session whose cookie store holds one session
/// cookie, the way a cookie-authenticated app signs a user in.
private struct CookieStoreHarness {
    let host: String
    let baseURL: String
    let jar: HTTPCookieStorage
    let session: URLSession
    let client: DefaultNetworkClient

    init(
        responseCachePolicy: ResponseCachePolicy = .cacheFirst(maxAge: .seconds(600)),
        responseCache: any ResponseCache = InMemoryResponseCache(),
        eventObservers: [any NetworkEventObserving] = [],
        clock: (any InnoNetworkClock)? = nil
    ) throws {
        host = "cookie-store-\(UUID().uuidString.lowercased()).example.com"
        baseURL = "https://\(host)/v1"
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [CookieStoreOriginURLProtocol.self]
        sessionConfiguration.urlCache = nil
        jar = try #require(sessionConfiguration.httpCookieStorage)
        session = URLSession(configuration: sessionConfiguration)
        let configuration = makeTestNetworkConfiguration(
            baseURL: baseURL,
            eventObservers: eventObservers,
            responseCachePolicy: responseCachePolicy,
            responseCache: responseCache
        )
        if let clock {
            client = DefaultNetworkClient(configuration: configuration, session: session, clock: clock)
        } else {
            client = DefaultNetworkClient(configuration: configuration, session: session)
        }
        CookieStoreOriginURLProtocol.register(host: host)
    }

    var originRequestCount: Int { CookieStoreOriginURLProtocol.requestCount(host: host) }

    /// Replaces the session cookie, as signing out of one account and into
    /// another does.
    func signIn(as account: String) {
        Self.signIn(jar: jar, host: host, as: account)
    }

    static func signIn(jar: HTTPCookieStorage, host: String, as account: String) {
        for cookie in jar.cookies ?? [] {
            jar.deleteCookie(cookie)
        }
        if let cookie = HTTPCookie(properties: [
            .domain: host,
            .path: "/",
            .name: "session",
            .value: account,
        ]) {
            jar.setCookie(cookie)
        }
    }

    /// Switches the account when the next request reaches the origin, after
    /// the client has keyed it and looked it up in the cache.
    func switchAccountAtSend(to account: String) {
        let jar = jar
        let host = host
        CookieStoreOriginURLProtocol.setOnRequest(host: host) {
            CookieStoreOriginURLProtocol.setOnRequest(host: host, nil)
            Self.signIn(jar: jar, host: host, as: account)
        }
    }

    func fetch() async throws -> Int {
        try await client.request(CookieStoreProbeEndpoint()).serial
    }

    func tearDown() {
        session.invalidateAndCancel()
        CookieStoreOriginURLProtocol.reset(host: host)
    }
}

@Suite("Response cache identity of cookie-store cookies", .timeLimit(.minutes(1)))
struct ResponseCacheCookieStoreTests {
    @Test("A response cached for one account is not served after the cookie store switches accounts")
    func accountSwitchMissesPreviousAccountsEntry() async throws {
        let harness = try CookieStoreHarness()
        defer { harness.tearDown() }

        harness.signIn(as: "account-a")
        let first = try await harness.fetch()
        harness.signIn(as: "account-b")
        let second = try await harness.fetch()

        #expect(first == 1)
        #expect(second == 2, "account B received account A's cached response")
        #expect(harness.originRequestCount == 2)
    }

    @Test("Entries stay partitioned per account and are reused when the same cookies return")
    func entriesArePartitionedPerAccount() async throws {
        let harness = try CookieStoreHarness()
        defer { harness.tearDown() }

        harness.signIn(as: "account-a")
        let firstForA = try await harness.fetch()
        let secondForA = try await harness.fetch()
        harness.signIn(as: "account-b")
        let firstForB = try await harness.fetch()
        harness.signIn(as: "account-a")
        let thirdForA = try await harness.fetch()

        #expect(firstForA == 1)
        #expect(secondForA == 1)
        #expect(firstForB == 2)
        #expect(thirdForA == 1)
        #expect(harness.originRequestCount == 2)
    }

    @Test("A response is not stored when the cookie store changed after the request was keyed")
    func cookieStoreChangeBeforeSendIsNotStored() async throws {
        let harness = try CookieStoreHarness()
        defer { harness.tearDown() }

        harness.signIn(as: "account-a")
        harness.switchAccountAtSend(to: "account-b")
        let answeredForB = try await harness.fetch()
        harness.signIn(as: "account-a")
        let nextForA = try await harness.fetch()

        #expect(answeredForB == 1)
        #expect(nextForA == 2, "account A received the response the origin produced for account B")
        #expect(harness.originRequestCount == 2)
    }

    @Test("A background refresh that the origin answers for another account is not stored")
    func backgroundRefreshAfterSwitchIsNotStored() async throws {
        let clock = TestClock()
        let observer = CookieStoreRevalidationObserver()
        let harness = try CookieStoreHarness(
            responseCachePolicy: .staleWhileRevalidate(maxAge: .seconds(1), staleWindow: .seconds(600)),
            eventObservers: [observer],
            clock: clock
        )
        defer { harness.tearDown() }

        harness.signIn(as: "account-a")
        let storedForA = try await harness.fetch()
        clock.advance(by: .seconds(2))
        harness.switchAccountAtSend(to: "account-b")
        let staleForA = try await harness.fetch()
        await observer.waitForFinished(1)

        harness.signIn(as: "account-a")
        let nextForA = try await harness.fetch()

        #expect(storedForA == 1)
        #expect(staleForA == 1)
        #expect(nextForA == 1, "account A received the refresh the origin produced for account B")
        // Only a stale entry schedules another refresh. Let it finish before
        // the session is torn down.
        if nextForA == 1 {
            await observer.waitForFinished(2)
            #expect(harness.originRequestCount == 3)
        }
    }
}

@Suite("Cookie-store cookies in the response cache key")
struct ResponseCacheCookieStoreKeyTests {
    private static let url = URL(string: "https://cookie-key.example.com/v1/profile")!

    private static func cookie(
        _ name: String,
        _ value: String,
        host: String = "cookie-key.example.com",
        path: String = "/"
    ) throws -> HTTPCookie {
        try #require(HTTPCookie(properties: [.domain: host, .path: path, .name: name, .value: value]))
    }

    enum NoCookieCase: String, CaseIterable, Sendable {
        case sessionDoesNotSetCookies
        case requestDoesNotHandleCookies
        case sessionHasNoCookieStorage
        case storeHasNoCookieForURL
    }

    @Test("URLSession reports the cookies its cookie store adds, in the order it sends them")
    func sessionReportsCookieStoreHeader() throws {
        let configuration = URLSessionConfiguration.ephemeral
        let jar = try #require(configuration.httpCookieStorage)
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        // Set after the session exists, as a sign-in does.
        jar.setCookie(try Self.cookie("session", "account-a"))
        jar.setCookie(try Self.cookie("scope", "v1", path: "/v1"))
        jar.setCookie(try Self.cookie("unrelated", "other", host: "other.example.com"))

        let header = session.cookieStoreHeaderValue(for: URLRequest(url: Self.url))

        #expect(header == HTTPCookie.requestHeaderFields(with: jar.cookies(for: Self.url) ?? [])["Cookie"])
        #expect(header?.contains("session=account-a") == true)
        #expect(header?.contains("scope=v1") == true)
        #expect(header?.contains("unrelated") == false)
    }

    @Test("URLSession reports no cookie-store header when it sends no stored cookies", arguments: NoCookieCase.allCases)
    func sessionReportsNothingWithoutStoredCookies(_ noCookieCase: NoCookieCase) throws {
        let configuration = URLSessionConfiguration.ephemeral
        let jar = try #require(configuration.httpCookieStorage)
        var request = URLRequest(url: Self.url)
        switch noCookieCase {
        case .sessionDoesNotSetCookies:
            configuration.httpShouldSetCookies = false
            jar.setCookie(try Self.cookie("session", "account-a"))
        case .requestDoesNotHandleCookies:
            request.httpShouldHandleCookies = false
            jar.setCookie(try Self.cookie("session", "account-a"))
        case .sessionHasNoCookieStorage:
            configuration.httpCookieStorage = nil
        case .storeHasNoCookieForURL:
            jar.setCookie(try Self.cookie("session", "account-a", host: "other.example.com"))
        }
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        #expect(session.cookieStoreHeaderValue(for: request) == nil)
    }

    enum ExplicitCookieHeader: String, CaseIterable, Sendable {
        case value
        case empty
        case lowercaseName
    }

    @Test(
        "A request's own Cookie header replaces the cookie store, which then adds nothing to the key",
        arguments: ExplicitCookieHeader.allCases
    )
    func explicitCookieHeaderReplacesCookieStore(_ header: ExplicitCookieHeader) throws {
        let configuration = URLSessionConfiguration.ephemeral
        let jar = try #require(configuration.httpCookieStorage)
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        jar.setCookie(try Self.cookie("session", "account-a"))
        var request = URLRequest(url: Self.url)
        // URLSession sends a request's own `Cookie` header as it is, even an
        // empty one, and adds no stored cookies to it.
        switch header {
        case .value:
            request.setValue("explicit=1", forHTTPHeaderField: "Cookie")
        case .empty:
            request.setValue("", forHTTPHeaderField: "Cookie")
        case .lowercaseName:
            request.allHTTPHeaderFields = ["cookie": "explicit=1"]
        }

        #expect(session.cookieStoreHeaderValue(for: request) == nil)
    }

    @Test("The key holds a fingerprint of the cookie-store cookies and partitions by it")
    func keyFingerprintsCookieStoreCookies() throws {
        let request = URLRequest(url: Self.url)
        let withoutCookies = try #require(ResponseCacheKey(request: request))
        let accountA = try #require(ResponseCacheKey(request: request, cookieStoreHeader: "session=account-a"))
        let accountAAgain = try #require(ResponseCacheKey(request: request, cookieStoreHeader: "session=account-a"))
        let accountB = try #require(ResponseCacheKey(request: request, cookieStoreHeader: "session=account-b"))
        let fingerprint = try #require(accountA.cookieStoreFingerprint)

        #expect(withoutCookies.cookieStoreFingerprint == nil)
        #expect(!withoutCookies.headers.contains { $0.hasPrefix("cookie-store:") })
        #expect(fingerprint.hasPrefix("sha256:"))
        #expect(accountA.headers.contains("cookie-store:\(fingerprint)"))
        #expect(!accountA.headers.contains { $0.contains("account-a") })
        #expect(ResponseCacheKey.isSensitiveNormalizedHeader("cookie-store:\(fingerprint)"))
        #expect(accountA == accountAAgain)
        #expect(accountA != accountB)
        #expect(accountA != withoutCookies)
        #expect(ResponseCacheKey(method: "GET", url: Self.url.absoluteString).cookieStoreFingerprint == nil)
    }

    @Test("A request header with the same name cannot replace the cookie-store fingerprint")
    func requestHeaderCannotReplaceFingerprint() throws {
        var request = URLRequest(url: Self.url)
        request.setValue("forged", forHTTPHeaderField: "Cookie-Store")
        let key = try #require(ResponseCacheKey(request: request, cookieStoreHeader: "session=account-a"))
        let fingerprint = try #require(key.cookieStoreFingerprint)

        #expect(key.headers.contains("cookie-store:forged"))
        #expect(key.headers.contains("cookie-store:\(fingerprint)"))
        #expect(key.headers == key.headers.sorted())
    }
}
