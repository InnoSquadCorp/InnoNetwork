import Foundation
import Testing
import os

@testable import InnoNetwork

private struct CookieAccountEndpoint: APIDefinition {
    typealias Parameter = EmptyParameter
    typealias APIResponse = CookieAccountResponse

    var sessionAuthentication: SessionAuthentication { .anonymous }
    var method: HTTPMethod { .get }
    var path: String { "/profile" }
}

private struct CookieAccountResponse: Codable, Sendable, Equatable {
    let account: String
}

/// A session that, like URLSession, adds the session cookie from its cookie
/// store to a request when it sends the request. Each response names the
/// account that cookie identified at that moment. Every request waits at the
/// origin until the test releases them, so a request that the coalescer
/// shares stays in flight while later callers arrive.
private actor CookieAccountSession: CookieStoreSession {
    private nonisolated let cookieStore = OSAllocatedUnfairLock<String?>(initialState: nil)
    private var sentCount = 0
    private var isReleased = false
    private var heldRequests: [CheckedContinuation<Void, Never>] = []
    private var sentCountWaiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

    /// Replaces the session cookie, as signing out of one account and into
    /// another does.
    nonisolated func signIn(as account: String) {
        cookieStore.withLock { $0 = account }
    }

    nonisolated func cookieStoreHeaderValue(for request: URLRequest) -> String? {
        cookieStore.withLock { $0 }.map { "session=\($0)" }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        // The cookie store is read when the request is sent.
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
        return (try JSONEncoder().encode(CookieAccountResponse(account: account)), response)
    }

    /// Answers every held request and lets later requests through.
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

@Suite("Request coalescing across cookie-store identities", .timeLimit(.minutes(1)))
struct RequestCoalescingCookieStoreTests {
    private static func makeClient(session: CookieAccountSession) -> DefaultNetworkClient {
        DefaultNetworkClient(
            configuration: makeTestNetworkConfiguration(
                baseURL: "https://coalescing-cookies.example.com/v1",
                requestCoalescingPolicy: .getOnly
            ),
            session: session
        )
    }

    @Test("A request made after the cookie store switches accounts does not join the previous account's transport")
    func accountSwitchDoesNotJoinPreviousAccountsTransport() async throws {
        let session = CookieAccountSession()
        let client = Self.makeClient(session: session)

        session.signIn(as: "account-a")
        let requestForA = Task { try await client.request(CookieAccountEndpoint()) }
        // A's request has left with A's cookies and is still in flight.
        await session.waitForSentRequests(atLeast: 1)
        session.signIn(as: "account-b")
        let requestForB = Task { try await client.request(CookieAccountEndpoint()) }
        await client.waitForCoalescedCallerCount(atLeast: 2)
        await session.release()

        let answerForA = try await requestForA.value
        let answerForB = try await requestForB.value

        #expect(answerForA.account == "account-a")
        #expect(answerForB.account == "account-b", "account B received the response sent with account A's cookies")
        #expect(await session.sentRequestCount == 2)
    }

    @Test("Requests that the cookie store sends with the same cookies still share one transport")
    func sameCookiesStillShareTransport() async throws {
        let session = CookieAccountSession()
        let client = Self.makeClient(session: session)

        session.signIn(as: "account-a")
        let first = Task { try await client.request(CookieAccountEndpoint()) }
        await session.waitForSentRequests(atLeast: 1)
        let second = Task { try await client.request(CookieAccountEndpoint()) }
        await client.waitForCoalescedCallerCount(atLeast: 2)
        await session.release()

        #expect(try await first.value.account == "account-a")
        #expect(try await second.value.account == "account-a")
        #expect(await session.sentRequestCount == 1)
    }
}

@Suite("Cookie-store cookies in the coalescing key")
struct RequestDedupKeyCookieStoreTests {
    private static let request = URLRequest(url: URL(string: "https://coalescing-key.example.com/v1/profile")!)
    private static let excludingCookie = RequestCoalescingPolicy(excludedHeaderNames: ["User-Agent", "Date", "Cookie"])

    @Test("The key holds a fingerprint of the cookie-store cookies and partitions by it")
    func keyFingerprintsCookieStoreCookies() throws {
        let withoutCookies = try #require(RequestDedupKey(request: Self.request, policy: .getOnly))
        let accountA = try #require(
            RequestDedupKey(request: Self.request, policy: .getOnly, cookieStoreHeader: "session=account-a")
        )
        let accountAAgain = try #require(
            RequestDedupKey(request: Self.request, policy: .getOnly, cookieStoreHeader: "session=account-a")
        )
        let accountB = try #require(
            RequestDedupKey(request: Self.request, policy: .getOnly, cookieStoreHeader: "session=account-b")
        )
        let fingerprint = try #require(accountA.cookieStoreFingerprint)

        #expect(withoutCookies.cookieStoreFingerprint == nil)
        #expect(fingerprint.hasPrefix("sha256:"))
        #expect(!fingerprint.contains("account-a"))
        #expect(accountA == accountAAgain)
        #expect(accountA != accountB)
        #expect(accountA != withoutCookies)
    }

    @Test("Excluding Cookie leaves the cookie-store cookies out of the key too")
    func excludingCookieExcludesCookieStoreCookies() throws {
        var request = Self.request
        request.setValue("explicit=1", forHTTPHeaderField: "Cookie")
        let accountA = try #require(
            RequestDedupKey(request: request, policy: Self.excludingCookie, cookieStoreHeader: "session=account-a")
        )
        let accountB = try #require(
            RequestDedupKey(request: request, policy: Self.excludingCookie, cookieStoreHeader: "session=account-b")
        )

        #expect(accountA.cookieStoreFingerprint == nil)
        #expect(!accountA.headers.contains { $0.hasPrefix("cookie:") })
        #expect(accountA == accountB)
    }

    @Test("The cookie store is read only for a request that coalesces with cookies in its key")
    func cookieStoreIsReadOnlyWhenItCanPartition() {
        var reads = 0
        func readCookieStore() -> String? {
            reads += 1
            return "session=account-a"
        }
        var post = Self.request
        post.httpMethod = "POST"

        #expect(RequestDedupKey(request: Self.request, policy: .disabled, cookieStoreHeader: readCookieStore()) == nil)
        #expect(RequestDedupKey(request: post, policy: .getOnly, cookieStoreHeader: readCookieStore()) == nil)
        #expect(
            RequestDedupKey(request: Self.request, policy: Self.excludingCookie, cookieStoreHeader: readCookieStore())
                != nil
        )
        #expect(reads == 0)
        #expect(
            RequestDedupKey(request: Self.request, policy: .getOnly, cookieStoreHeader: readCookieStore())?
                .cookieStoreFingerprint != nil
        )
        #expect(reads == 1)
    }
}
