import Foundation
import InnoNetworkTestSupport
import Testing

@testable import InnoNetwork

private actor ScopedCredentialProvider: OAuthCredentialRefreshing {
    let clock: TestClock
    let scopes: [String]?
    let expiry: Date?
    let renewedScopes: [String]?
    let changedIdentity: Bool
    let failsRefresh: Bool
    let holdsRefresh: Bool
    var refreshes = 0
    var selections = 0
    var renewed = false

    init(
        clock: TestClock, scopes: [String]? = ["Read"], expiry: Date? = Date(timeIntervalSince1970: 100),
        renewedScopes: [String]? = ["Read"], changedIdentity: Bool = false,
        failsRefresh: Bool = false, holdsRefresh: Bool = false
    ) {
        self.clock = clock
        self.scopes = scopes
        self.expiry = expiry
        self.renewedScopes = renewedScopes
        self.changedIdentity = changedIdentity
        self.failsRefresh = failsRefresh
        self.holdsRefresh = holdsRefresh
    }

    func select(alternatives: [[RequestSecurity.Scheme]], origin: URL) -> RequestSecurity.Selection {
        selections += 1
        return .init(alternative: 0, realm: "tenant", principal: "user")
    }

    func credential(for scheme: RequestSecurity.Scheme, selection: RequestSecurity.Selection, origin: URL)
        -> RequestSecurity.Credential
    {
        .init(
            value: renewed ? "fresh-token" : "old-token", realm: selection.realm, principal: selection.principal,
            grantedScopes: renewed ? renewedScopes : scopes,
            expiresAt: renewed ? clock.now().addingTimeInterval(100) : expiry)
    }

    func refreshCredential(for scheme: RequestSecurity.Scheme, selection: RequestSecurity.Selection, origin: URL)
        async throws -> RequestSecurity.Credential
    {
        refreshes += 1
        if holdsRefresh { try await clock.sleep(for: .seconds(1)) }
        if failsRefresh { throw NSError(domain: "secret-token", code: 1) }
        renewed = true
        return .init(
            value: "fresh-token", realm: selection.realm, principal: changedIdentity ? "other" : selection.principal,
            grantedScopes: renewedScopes, expiresAt: clock.now().addingTimeInterval(100))
    }
}

/// Supplies an already expired credential and fails every renewal with a
/// transport error, as a provider does when its token endpoint is unreachable.
private actor TransportFailingRenewalProvider: OAuthCredentialRefreshing {
    let clock: TestClock
    let renewalError: any Error
    var refreshes = 0

    init(clock: TestClock, renewalError: any Error) {
        self.clock = clock
        self.renewalError = renewalError
    }

    func select(alternatives: [[RequestSecurity.Scheme]], origin: URL) -> RequestSecurity.Selection {
        .init(alternative: 0, realm: "tenant", principal: "user")
    }

    func credential(for scheme: RequestSecurity.Scheme, selection: RequestSecurity.Selection, origin: URL)
        -> RequestSecurity.Credential
    {
        .init(
            value: "old-token", realm: selection.realm, principal: selection.principal,
            grantedScopes: ["Read"], expiresAt: clock.now())
    }

    func refreshCredential(for scheme: RequestSecurity.Scheme, selection: RequestSecurity.Selection, origin: URL)
        async throws -> RequestSecurity.Credential
    {
        refreshes += 1
        throw renewalError
    }
}

/// Supplies an expired credential and fails the first `failingRenewals`
/// renewals with a transport error before renewing successfully.
private actor FlakyRenewalProvider: OAuthCredentialRefreshing {
    let clock: TestClock
    var failingRenewals: Int
    var refreshes = 0

    init(clock: TestClock, failingRenewals: Int) {
        self.clock = clock
        self.failingRenewals = failingRenewals
    }

    func select(alternatives: [[RequestSecurity.Scheme]], origin: URL) -> RequestSecurity.Selection {
        .init(alternative: 0, realm: "tenant", principal: "user")
    }

    func credential(for scheme: RequestSecurity.Scheme, selection: RequestSecurity.Selection, origin: URL)
        -> RequestSecurity.Credential
    {
        .init(
            value: "old-token", realm: selection.realm, principal: selection.principal,
            grantedScopes: ["Read"], expiresAt: clock.now())
    }

    func refreshCredential(for scheme: RequestSecurity.Scheme, selection: RequestSecurity.Selection, origin: URL)
        async throws -> RequestSecurity.Credential
    {
        refreshes += 1
        if failingRenewals > 0 {
            failingRenewals -= 1
            throw URLError(.networkConnectionLost)
        }
        return .init(
            value: "fresh-token", realm: selection.realm, principal: selection.principal,
            grantedScopes: ["Read"], expiresAt: clock.now().addingTimeInterval(100))
    }
}

/// Serves a token that has not expired by its own clock but that the server
/// rejects, and stores the renewed one. Its first renewal times out.
private actor TimingOutRenewalProvider: OAuthCredentialRefreshing {
    let clock: TestClock
    var refreshes = 0
    var renewed = false

    init(clock: TestClock) {
        self.clock = clock
    }

    func select(alternatives: [[RequestSecurity.Scheme]], origin: URL) -> RequestSecurity.Selection {
        .init(alternative: 0, realm: "tenant", principal: "user")
    }

    func credential(for scheme: RequestSecurity.Scheme, selection: RequestSecurity.Selection, origin: URL)
        -> RequestSecurity.Credential
    {
        .init(
            value: renewed ? "fresh-token" : "old-token", realm: selection.realm, principal: selection.principal,
            grantedScopes: ["Read"], expiresAt: clock.now().addingTimeInterval(100))
    }

    func refreshCredential(for scheme: RequestSecurity.Scheme, selection: RequestSecurity.Selection, origin: URL)
        async throws -> RequestSecurity.Credential
    {
        refreshes += 1
        if refreshes == 1 { throw URLError(.timedOut) }
        renewed = true
        return .init(
            value: "fresh-token", realm: selection.realm, principal: selection.principal,
            grantedScopes: ["Read"], expiresAt: clock.now().addingTimeInterval(100))
    }
}

/// A barrier a renewal provider waits on. It ignores cancellation, so the
/// provider always returns and reports whether its task was cancelled,
/// instead of being cut short.
private actor RenewalGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let ready = waiters
        waiters.removeAll()
        for waiter in ready { waiter.resume() }
    }
}

/// Records what renewal providers did, so a test observes the provider
/// itself rather than its waiters, and can wait until some have ended.
private actor ProviderEndings {
    enum Ending: Sendable, Equatable {
        case completed
        case cancelled
    }

    private(set) var starts = 0
    private var endings: [Ending] = []
    private var waiters: [(count: Int, continuation: CheckedContinuation<[Ending], Never>)] = []

    func start() { starts += 1 }

    func record(_ ending: Ending) {
        endings.append(ending)
        let ready = waiters.filter { $0.count <= endings.count }
        waiters.removeAll { $0.count <= endings.count }
        for waiter in ready { waiter.continuation.resume(returning: endings) }
    }

    func wait(for count: Int) async -> [Ending] {
        if endings.count >= count { return endings }
        return await withCheckedContinuation { waiters.append((count, $0)) }
    }
}

/// An endpoint on the same origin that carries no credential.
private struct OpenEndpoint: APIDefinition {
    typealias Parameter = EmptyParameter
    typealias APIResponse = EmptyResponse
    var sessionAuthentication: SessionAuthentication { .anonymous }
    var method: HTTPMethod { .get }
    var path: String { "/open" }
}

private struct ScopedCredentialEndpoint: APIDefinition, RequestSecurityProviding {
    typealias Parameter = EmptyParameter
    typealias APIResponse = EmptyResponse
    let requestSecurity: RequestSecurity
    var sessionAuthentication: SessionAuthentication { .anonymous }
    var method: HTTPMethod = .get
    var path: String { "/scope" }
    var requestSigners: [any RequestSigner] = []
}

private struct ExpiringCredentialSigner: RequestSigner {
    let clock: TestClock
    func signatureHeaders(for request: URLRequest, body: RequestBody) async throws -> HTTPHeaders {
        clock.advance(by: .seconds(200))
        return ["X-Signed": "yes"]
    }
}

@Suite("Scoped OAuth credential boundary")
struct OAuthCredentialTests {
    private let origin = URL(string: "https://oauth.example")!
    private let scheme = RequestSecurity.Scheme.oauth2(id: "oauth", scopes: ["Read"])

    private func security(_ provider: any RequestCredentialProvider) throws -> RequestSecurity {
        try RequestSecurity(origin: origin, alternatives: [[scheme]], provider: provider)
    }

    private func client(_ session: MockURLSession, clock: TestClock) -> DefaultNetworkClient {
        DefaultNetworkClient(
            configuration: makeTestNetworkConfiguration(baseURL: origin.absoluteString), session: session, clock: clock)
    }

    @Test("exact granted scopes and finite expiry are required", arguments: [0, 1, 2, 3, 4])
    func metadata(_ scenario: Int) async throws {
        let clock = TestClock()
        let provider = ScopedCredentialProvider(
            clock: clock, scopes: scenario == 0 ? nil : scenario == 1 ? ["read"] : ["Read"],
            expiry: scenario == 2
                ? nil : scenario == 3 ? Date(timeIntervalSince1970: .infinity) : clock.now().addingTimeInterval(100))
        let session = MockURLSession()
        session.setMockResponse(statusCode: 204)
        do {
            _ = try await client(session, clock: clock).request(
                ScopedCredentialEndpoint(requestSecurity: security(provider)))
            #expect(scenario == 4)
        } catch {
            #expect(scenario != 4)
            let expected: RequestSecurityFailure = scenario == 1 ? .insufficientScope : .scopeMetadataUnavailable
            #expect((error as? NetworkError)?.credentialFailure == expected)
            #expect(session.capturedRequest == nil)
        }
        #expect(await provider.refreshes == 0)
    }

    @Test("expiry renews before dispatch; renewal preserves identity and scopes", arguments: [0, 1, 2, 3])
    func proactive(_ scenario: Int) async throws {
        let clock = TestClock()
        let provider = ScopedCredentialProvider(
            clock: clock, expiry: clock.now(), renewedScopes: scenario == 1 ? [] : ["Read"],
            changedIdentity: scenario == 2, failsRefresh: scenario == 3)
        let session = MockURLSession()
        session.setMockResponse(statusCode: 204)
        do {
            _ = try await client(session, clock: clock).request(
                ScopedCredentialEndpoint(requestSecurity: security(provider)))
            #expect(scenario == 0)
            #expect(session.capturedRequest?.value(forHTTPHeaderField: "Authorization") == "Bearer fresh-token")
        } catch {
            #expect(scenario != 0)
            let expected: RequestSecurityFailure =
                scenario == 1 ? .insufficientScope : scenario == 2 ? .identityChanged : .refreshFailed
            #expect((error as? NetworkError)?.credentialFailure == expected)
            #expect(!String(reflecting: error).contains("secret-token"))
            #expect(session.capturedRequest == nil)
        }
        #expect(await provider.refreshes == 1)
        #expect(await provider.selections == 1)
    }

    @Test("invalid_token replays GET once but never POST or insufficient_scope", arguments: [0, 1, 2, 3])
    func reactive(_ scenario: Int) async throws {
        let clock = TestClock()
        let provider = ScopedCredentialProvider(clock: clock)
        let session = MockURLSession()
        let challenge = scenario == 2 ? "Bearer error=insufficient_scope, scope=Admin" : "Bearer error=invalid_token"
        session.setScriptedResponses([
            .http(statusCode: scenario == 2 ? 403 : 401, headers: ["WWW-Authenticate": challenge]),
            .http(statusCode: scenario == 3 ? 401 : 204, headers: ["WWW-Authenticate": challenge]),
        ])
        do {
            _ = try await client(session, clock: clock).request(
                ScopedCredentialEndpoint(requestSecurity: security(provider), method: scenario == 1 ? .post : .get))
            #expect(scenario == 0)
        } catch {
            #expect(scenario != 0)
            #expect((error as? NetworkError)?.response?.statusCode == (scenario == 2 ? 403 : 401))
        }
        #expect(await provider.refreshes == (scenario == 0 || scenario == 3 ? 1 : 0))
        #expect(session.capturedRequestsInOrder.count == (scenario == 0 || scenario == 3 ? 2 : 1))
        if scenario == 0 {
            #expect(session.capturedRequestsInOrder[0].value(forHTTPHeaderField: "Authorization") == "Bearer old-token")
            #expect(
                session.capturedRequestsInOrder[1].value(forHTTPHeaderField: "Authorization") == "Bearer fresh-token")
        }
    }

    @Test("expiry is checked again after an asynchronous signer")
    func expiresDuringSigning() async throws {
        let clock = TestClock()
        let provider = ScopedCredentialProvider(clock: clock)
        let session = MockURLSession()
        do {
            _ = try await client(session, clock: clock).request(
                ScopedCredentialEndpoint(
                    requestSecurity: security(provider), requestSigners: [ExpiringCredentialSigner(clock: clock)]))
            Issue.record("Expired signed token must not dispatch")
        } catch {
            #expect(
                (error as? NetworkError)?.credentialFailure == .credentialExpired)
        }
        #expect(session.capturedRequest == nil)
    }

    @Test("proactive renewal consumes the same logical-request renewal budget")
    func oneRenewalBudget() async throws {
        let clock = TestClock()
        let provider = ScopedCredentialProvider(clock: clock, expiry: clock.now())
        let session = MockURLSession()
        session.setScriptedResponses([
            .http(statusCode: 401, headers: ["WWW-Authenticate": "Bearer error=invalid_token"])
        ])
        do {
            _ = try await client(session, clock: clock).request(
                ScopedCredentialEndpoint(requestSecurity: security(provider)))
            Issue.record("Second renewal must not hide the rejection")
        } catch { #expect((error as? NetworkError)?.response?.statusCode == 401) }
        #expect(await provider.refreshes == 1)
        #expect(session.capturedRequestsInOrder.count == 1)
    }

    @Test("overlapping renewals share identity but cancelled callers cannot cancel peers")
    func singleFlightCancellation() async throws {
        let clock = TestClock()
        let provider = ScopedCredentialProvider(clock: clock, expiry: clock.now(), holdsRefresh: true)
        let security = try security(provider)
        let session = MockURLSession()
        session.setMockResponse(statusCode: 204)
        let client = client(session, clock: clock)
        let first = Task { try await client.request(ScopedCredentialEndpoint(requestSecurity: security)) }
        let second = Task { try await client.request(ScopedCredentialEndpoint(requestSecurity: security)) }
        defer {
            first.cancel()
            second.cancel()
            clock.advance(by: .seconds(1))
        }
        try await waitForWaiters(2, coordinator: security.oauthRefreshes)
        first.cancel()
        do {
            _ = try await first.value
            Issue.record("Cancelled waiter succeeded")
        } catch { #expect(NetworkError.isCancellation(error)) }
        #expect(await provider.refreshes == 1)
        clock.advance(by: .seconds(1))
        _ = try await second.value
        #expect(session.capturedRequestsInOrder.count == 1)
        #expect(await security.oauthRefreshes.inFlightWaiterCount == 0)
    }

    @Test(
        "cancelled waiters leave their renewals running; different scopes and identities never join",
        .timeLimit(.minutes(1))
    )
    func refreshIsolation() async throws {
        let clock = TestClock()
        let coordinator = OAuthCredentialRefreshCoordinator()
        let endings = ProviderEndings()
        let selections: [RequestSecurity.Selection] = [
            .init(alternative: 0, realm: "a", principal: "user"),
            .init(alternative: 0, realm: "b", principal: "user"),
            .init(alternative: 0, realm: "a", principal: "other"),
            .init(alternative: 0, realm: "a", principal: "user"),
        ]
        let tasks = selections.enumerated().map { index, selection in
            Task {
                try await coordinator.refresh(
                    scheme: .oauth2(id: "oauth", scopes: index == 3 ? ["Write"] : ["Read"]), selection: selection
                ) {
                    do {
                        try await clock.sleep(for: .seconds(10))
                    } catch {
                        await endings.record(.cancelled)
                        throw error
                    }
                    await endings.record(Task.isCancelled ? .cancelled : .completed)
                    return .init(value: "token", realm: selection.realm, principal: selection.principal)
                }
            }
        }
        defer {
            tasks.forEach { $0.cancel() }
            clock.advance(by: .seconds(10))
        }
        try await waitForWaiters(4, coordinator: coordinator)
        // Four providers sleep at once, so none of these renewals joined another.
        #expect(await clock.waitForEnqueuedCount(atLeast: 4))
        tasks.forEach { $0.cancel() }
        for task in tasks {
            do {
                _ = try await task.value
                Issue.record("Cancelled refresh succeeded")
            } catch { #expect(NetworkError.isCancellation(error)) }
        }
        #expect(await coordinator.inFlightWaiterCount == 0)
        // Cancelling a provider runs its clock cancellation handler before
        // its last waiter is answered, so had any provider been cancelled,
        // its sleep would already be gone. All four still sleep, and each
        // renewal still holds its group.
        #expect(clock.waiterCount == 4)
        #expect(await coordinator.inFlightGroupCount == 4)
        clock.advance(by: .seconds(10))
        #expect(await endings.wait(for: 4) == Array(repeating: .completed, count: 4))
        try await waitForGroups(0, coordinator: coordinator)
    }

    @Test("a renewal that every waiter left is not cancelled and runs to completion", .timeLimit(.minutes(1)))
    func abandonedRenewalRunsToCompletion() async throws {
        let coordinator = OAuthCredentialRefreshCoordinator()
        let release = RenewalGate()
        let endings = ProviderEndings()
        let waiters = ["first-exchange", "second-exchange"].map { exchange in
            startRenewal(coordinator, exchange: exchange, release: release, endings: endings)
        }
        try await waitForWaiters(2, coordinator: coordinator)
        waiters.forEach { $0.cancel() }
        for waiter in waiters {
            do {
                _ = try await waiter.value
                Issue.record("A cancelled waiter received the renewal")
            } catch { #expect(NetworkError.isCancellation(error)) }
        }
        #expect(await coordinator.inFlightWaiterCount == 0)
        // The renewal keeps its group while its provider runs.
        #expect(await coordinator.inFlightGroupCount == 1)
        await release.open()
        // The provider ran once and returned on its own, never cancelled.
        #expect(await endings.wait(for: 1) == [.completed])
        #expect(await endings.starts == 1)
        // No waiter is left, so the result is dropped and the group released.
        try await waitForGroups(0, coordinator: coordinator)
    }

    @Test(
        "a request that arrives after every waiter left joins the running renewal",
        .timeLimit(.minutes(1))
    )
    func lateRequestJoinsAbandonedRenewal() async throws {
        let coordinator = OAuthCredentialRefreshCoordinator()
        let release = RenewalGate()
        let endings = ProviderEndings()
        let first = startRenewal(coordinator, exchange: "first-exchange", release: release, endings: endings)
        try await waitForWaiters(1, coordinator: coordinator)
        first.cancel()
        do {
            _ = try await first.value
            Issue.record("The cancelled waiter received the renewal")
        } catch { #expect(NetworkError.isCancellation(error)) }
        #expect(await coordinator.inFlightGroupCount == 1)

        // Every earlier waiter has left, and the provider has not finished.
        let late = startRenewal(coordinator, exchange: "second-exchange", release: release, endings: endings)
        try await waitForWaiters(1, coordinator: coordinator)
        await release.open()
        let credential = try await late.value

        // The late request received the running exchange's result instead of
        // starting a second exchange with the same refresh token.
        #expect(credential.value == "first-exchange")
        #expect(await endings.starts == 1)
        #expect(await endings.wait(for: 1) == [.completed])
        #expect(await coordinator.inFlightGroupCount == 0)
    }

    @Test("challenge parsing ignores quoted tricks, duplicates and combined challenges")
    func challenges() {
        #expect(OAuthBearerChallenge.error(in: "Bearer realm=example, error=invalid_token") == "invalid_token")
        #expect(OAuthBearerChallenge.error(in: "bEaReR error=\"invalid_token\"") == "invalid_token")
        for header in [
            "Basic error=invalid_token", "Bearer realm=\"error=invalid_token\"",
            "Bearer error=invalid_token, error=insufficient_scope", "Bearer error=invalid_token, Basic realm=x",
            "Bearer error=invalid_token,", "Bearer error=\"invalid_token", "Bearer error=invalid_token\r\nX: y",
            String(repeating: "x", count: 8193),
        ] { #expect(OAuthBearerChallenge.error(in: header) == nil) }
    }

    @Test("a renewal whose transport fails keeps that classification instead of asking to sign in")
    func renewalTransportFailure() async throws {
        let clock = TestClock()
        let provider = TransportFailingRenewalProvider(clock: clock, renewalError: URLError(.notConnectedToInternet))
        let session = MockURLSession()
        session.setMockResponse(statusCode: 204)

        let error = await #expect(throws: NetworkError.self) {
            _ = try await client(session, clock: clock).request(
                ScopedCredentialEndpoint(requestSecurity: security(provider)))
        }

        guard case .reachability(.notConnectedToInternet, let underlying, nil) = error else {
            Issue.record("Expected a connectivity failure, got \(String(describing: error))")
            return
        }
        #expect(underlying.domain == NSURLErrorDomain)
        #expect(underlying.message == "Credential-protected transport failed.")
        #expect(error?.credentialFailure == nil)
        #expect(error?.summary(method: .get, authentication: .anonymous).recovery == .waitForConnectivity)
        #expect(session.capturedRequest == nil)
        #expect(await provider.refreshes == 1)
    }

    @Test("a renewal with an untrusted certificate keeps its classification instead of asking to sign in")
    func renewalCertificateFailure() async throws {
        let clock = TestClock()
        let provider = TransportFailingRenewalProvider(
            clock: clock,
            renewalError: URLError(.serverCertificateUntrusted)
        )
        let session = MockURLSession()
        session.setMockResponse(statusCode: 204)

        let error = await #expect(throws: NetworkError.self) {
            _ = try await client(session, clock: clock).request(
                ScopedCredentialEndpoint(requestSecurity: security(provider)))
        }

        // A replay cannot cure the provider's certificate, but signing in
        // again cannot either: it is no verdict on the grant.
        guard case .underlying(let underlying, nil) = error else {
            Issue.record("Expected the provider's transport failure, got \(String(describing: error))")
            return
        }
        #expect(underlying.domain == NSURLErrorDomain)
        #expect(underlying.code == URLError.Code.serverCertificateUntrusted.rawValue)
        #expect(underlying.message == "Credential-protected transport failed.")
        #expect(error?.credentialFailure == nil)
        #expect(error?.summary(method: .get, authentication: .anonymous).recovery == .doNotRetry)
        #expect(session.capturedRequest == nil)
        #expect(await provider.refreshes == 1)
    }

    @Test("a renewal stopped by a local decision about the provider's transport does not ask to sign in")
    func renewalLocalRejectionKeepsItsClassification() async throws {
        let clock = TestClock()
        let provider = TransportFailingRenewalProvider(
            clock: clock,
            renewalError: NetworkError.policyRejected(.admissionQueueFull)
        )
        let session = MockURLSession()
        session.setMockResponse(statusCode: 204)

        let error = await #expect(throws: NetworkError.self) {
            _ = try await client(session, clock: clock).request(
                ScopedCredentialEndpoint(requestSecurity: security(provider)))
        }

        // A full queue on the provider's own client says nothing about the
        // grant, so the session refresh rule applies: keep the rejection.
        guard case .policyRejected(.admissionQueueFull) = error else {
            Issue.record("Expected the provider's policy rejection, got \(String(describing: error))")
            return
        }
        #expect(error?.credentialFailure == nil)
        #expect(error?.summary(method: .get, authentication: .anonymous).recovery != .reauthenticate)
        #expect(session.capturedRequest == nil)
        #expect(await provider.refreshes == 1)
    }

    @Test("an unreachable credential provider does not open the API host's circuit")
    func providerFailureDoesNotCountAgainstHost() async throws {
        let clock = TestClock()
        let provider = TransportFailingRenewalProvider(clock: clock, renewalError: URLError(.notConnectedToInternet))
        let session = MockURLSession()
        session.setMockResponse(statusCode: 204)
        let client = DefaultNetworkClient(
            configuration: makeTestNetworkConfiguration(
                baseURL: origin.absoluteString,
                circuitBreakerPolicy: CircuitBreakerPolicy(failureThreshold: 1, windowSize: 1, resetAfter: .seconds(60))
            ),
            session: session,
            clock: clock
        )

        for _ in 0..<3 {
            await #expect(throws: NetworkError.self) {
                _ = try await client.request(ScopedCredentialEndpoint(requestSecurity: security(provider)))
            }
        }

        // With a threshold of one, a single counted failure would have opened
        // the circuit for this host. The token service being down is not
        // evidence about the API host, so an uncredentialed request still goes.
        _ = try await client.request(OpenEndpoint())
        #expect(session.capturedRequestsInOrder.count == 1)
        #expect(await provider.refreshes == 3)
    }

    @Test("a renewal that fails in transit does not use up the request's single renewal")
    func transientRenewalFailureLeavesRenewalForRetry() async throws {
        let clock = TestClock()
        let provider = FlakyRenewalProvider(clock: clock, failingRenewals: 1)
        let session = MockURLSession()
        session.setMockResponse(statusCode: 204)
        let client = DefaultNetworkClient(
            configuration: makeTestNetworkConfiguration(
                baseURL: origin.absoluteString,
                retryPolicy: ExponentialBackoffRetryPolicy(maxRetries: 1, retryDelay: 0, jitterRatio: 0)
            ),
            session: session,
            clock: clock
        )

        _ = try await client.request(ScopedCredentialEndpoint(requestSecurity: security(provider)))

        // The first renewal could not reach the provider's token endpoint; the
        // retry renewed instead of failing with `credentialExpired`.
        #expect(await provider.refreshes == 2)
        #expect(session.capturedRequest?.value(forHTTPHeaderField: "Authorization") == "Bearer fresh-token")
    }

    @Test("a renewal asked for by invalid_token that times out is still owed, so the retry renews before it sends")
    func timedOutReactiveRenewalStaysOwed() async throws {
        let clock = TestClock()
        let provider = TimingOutRenewalProvider(clock: clock)
        let session = MockURLSession()
        // The mock answers in order, whatever token a request carries, so the
        // tokens it captured are what show whether the retry renewed first.
        session.setScriptedResponses([
            .http(statusCode: 401, headers: ["WWW-Authenticate": "Bearer error=invalid_token"]),
            .http(statusCode: 204),
        ])
        let client = DefaultNetworkClient(
            configuration: makeTestNetworkConfiguration(
                baseURL: origin.absoluteString,
                retryPolicy: ExponentialBackoffRetryPolicy(maxRetries: 1, retryDelay: 0, jitterRatio: 0)
            ),
            session: session,
            clock: clock
        )

        _ = try await client.request(ScopedCredentialEndpoint(requestSecurity: security(provider)))

        // The server rejected the old token, and the renewal it asked for
        // timed out. The retry renewed first instead of sending the rejected
        // token again.
        let sent = session.capturedRequestsInOrder.map { $0.value(forHTTPHeaderField: "Authorization") }
        #expect(sent == ["Bearer old-token", "Bearer fresh-token"])
        #expect(await provider.refreshes == 2)
    }

    @Test(
        "renewal groups and waiters are bounded; a renewal its waiters left keeps its group",
        .timeLimit(.minutes(1)),
        arguments: [true, false]
    )
    func refreshBounds(_ separateGroups: Bool) async throws {
        let clock = TestClock()
        let coordinator = OAuthCredentialRefreshCoordinator()
        let count = separateGroups ? 64 : 128
        let tasks = (0..<count).map { index in
            let selection = RequestSecurity.Selection(
                alternative: 0, realm: "tenant", principal: separateGroups ? "user-\(index)" : "user")
            return Task {
                try await coordinator.refresh(scheme: scheme, selection: selection) {
                    try await clock.sleep(for: .seconds(100))
                    return .init(value: "token", realm: selection.realm, principal: selection.principal)
                }
            }
        }
        defer {
            tasks.forEach { $0.cancel() }
            clock.advance(by: .seconds(100))
        }
        try await waitForWaiters(count, coordinator: coordinator)
        await expectRefusedRenewal(coordinator, principal: separateGroups ? "overflow" : "user")
        tasks.forEach { $0.cancel() }
        for task in tasks { _ = await task.result }
        #expect(await coordinator.inFlightWaiterCount == 0)

        // Every waiter left, but each provider still runs and keeps its
        // group, so another group is still refused until one returns.
        #expect(await coordinator.inFlightGroupCount == (separateGroups ? 64 : 1))
        if separateGroups {
            await expectRefusedRenewal(coordinator, principal: "overflow")
        }
        #expect(await clock.waitForEnqueuedCount(atLeast: separateGroups ? 64 : 1))
        clock.advance(by: .seconds(100))
        try await waitForGroups(0, coordinator: coordinator)
        let admitted = try await coordinator.refresh(
            scheme: scheme, selection: .init(alternative: 0, realm: "tenant", principal: "overflow")
        ) {
            .init(value: "admitted", realm: "tenant", principal: "overflow")
        }
        #expect(admitted.value == "admitted")
    }

    @Test("invalid scope and colliding bearer contracts fail at construction")
    func invalidContracts() {
        let provider = ScopedCredentialProvider(clock: TestClock())
        for scopes in [["read write"], ["Read", "Read"], [""], Array(repeating: "x", count: 65)] {
            #expect(throws: RequestSecurityFailure.invalidRequirements) {
                try RequestSecurity(
                    origin: origin, alternatives: [[.oauth2(id: "oauth", scopes: scopes)]], provider: provider)
            }
        }
        #expect(throws: RequestSecurityFailure.invalidRequirements) {
            try RequestSecurity(origin: origin, alternatives: [[scheme, .bearer(id: "other")]], provider: provider)
        }
    }

    private func waitForWaiters(_ count: Int, coordinator: OAuthCredentialRefreshCoordinator) async throws {
        let deadline = ContinuousClock.now.advanced(by: TestWaitBudget.upperBound(.seconds(5)))
        while await coordinator.inFlightWaiterCount < count {
            try #require(ContinuousClock.now < deadline, "Refresh waiters did not register")
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    private func waitForGroups(_ count: Int, coordinator: OAuthCredentialRefreshCoordinator) async throws {
        let deadline = ContinuousClock.now.advanced(by: TestWaitBudget.upperBound(.seconds(5)))
        while await coordinator.inFlightGroupCount > count {
            try #require(ContinuousClock.now < deadline, "Finished renewals did not release their groups")
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    /// Starts a renewal for one fixed group whose provider records itself in
    /// `endings` and returns `exchange` once `release` opens.
    private func startRenewal(
        _ coordinator: OAuthCredentialRefreshCoordinator,
        exchange: String,
        release: RenewalGate,
        endings: ProviderEndings
    ) -> Task<RequestSecurity.Credential, any Error> {
        let selection = RequestSecurity.Selection(alternative: 0, realm: "tenant", principal: "user")
        return Task {
            try await coordinator.refresh(scheme: scheme, selection: selection) {
                await endings.start()
                await release.wait()
                await endings.record(Task.isCancelled ? .cancelled : .completed)
                return .init(value: exchange, realm: selection.realm, principal: selection.principal)
            }
        }
    }

    private func expectRefusedRenewal(_ coordinator: OAuthCredentialRefreshCoordinator, principal: String) async {
        do {
            _ = try await coordinator.refresh(
                scheme: scheme, selection: .init(alternative: 0, realm: "tenant", principal: principal)
            ) {
                Issue.record("Over-budget provider must not start")
                return .init(value: "token", realm: "tenant", principal: principal)
            }
            Issue.record("Over-budget renewal succeeded")
        } catch {
            #expect((error as? NetworkError)?.credentialFailure == .refreshFailed)
        }
    }
}
