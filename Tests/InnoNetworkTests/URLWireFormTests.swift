import Foundation
import HTTPTypes
import InnoNetworkTestSupport
import OpenAPIRuntime
import Testing
import os

@testable import InnoNetwork
@testable import InnoNetworkOpenAPI

// MARK: - Fixtures

/// A query name and value that exercise every escape Foundation applies to a
/// query item, plus the `+` that it leaves literal.
private let plusName = "c++"
private let plusValue = "a+b c&d=e;f/g?h#i%j"

/// Foundation's `URLQueryItem` encoding of the fixtures with only `+` changed
/// to `%2B`: space stays `%20`, and `;`, `/` and `?` stay literal.
private let encodedPlusPair = "c%2B%2B=a%2Bb%20c%26d%3De;f/g?h%23i%25j"

/// A configured base URL query whose `+`, `%2B` and `%20` reach the wire as is.
private let baseQuery = "fixed=a+b&enc=c%2Bd&sp=e%20f"

private struct PlusSearchQuery: Encodable, Sendable {
    let term: String

    enum CodingKeys: String, CodingKey {
        case term = "c++"
    }
}

@APIDefinition(method: .get, path: "/search", auth: .anonymous)
private struct MacroPlusSearch {
    typealias APIResponse = EmptyResponse

    let query: PlusSearchQuery
}

@APIDefinition(method: .get, path: "/users/{id}/", auth: .anonymous)
private struct MacroTrailingSlashUser {
    typealias APIResponse = EmptyResponse

    let id: Int
}

private struct FixedQueryCredentialProvider: RequestCredentialProvider {
    let value: String

    func select(alternatives: [[RequestSecurity.Scheme]], origin: URL) async throws -> RequestSecurity.Selection {
        RequestSecurity.Selection(alternative: 0, realm: "tenant", principal: "user")
    }

    func credential(
        for scheme: RequestSecurity.Scheme, selection: RequestSecurity.Selection, origin: URL
    ) async throws -> RequestSecurity.Credential {
        RequestSecurity.Credential(value: value, realm: selection.realm, principal: selection.principal)
    }
}

private struct QueryKeySearch: APIDefinition, RequestSecurityProviding {
    typealias Parameter = [String: String]
    typealias APIResponse = EmptyResponse

    let requestSecurity: RequestSecurity
    let parameters: [String: String]?

    var sessionAuthentication: SessionAuthentication { .anonymous }
    var method: HTTPMethod { .get }
    var path: String { "/search" }
}

private struct WireLineStream: StreamingAPIDefinition {
    typealias Output = String

    let path: String
    var method: HTTPMethod { .get }
    var sessionAuthentication: SessionAuthentication { .anonymous }

    func decode(line: String) throws -> String? {
        line.isEmpty ? nil : line
    }
}

/// Answers every request with one line of text and records the URL it was
/// sent to, keyed by host so parallel tests never read each other's record.
private final class WireRecordingURLProtocol: URLProtocol {
    private static let recorded = OSAllocatedUnfairLock<[String: [String]]>(initialState: [:])

    static func urls(forHost host: String) -> [String] {
        recorded.withLock { $0[host] ?? [] }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, let host = url.host(),
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "text/plain"]
            )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.recorded.withLock { $0[host, default: []].append(url.absoluteString) }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("ok\n".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private func makeWireRecordingSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [WireRecordingURLProtocol.self]
    return URLSession(configuration: configuration)
}

private func uniqueWireHost() -> String {
    "wire-\(UUID().uuidString.lowercased()).example.com"
}

private func makeCapturingClient(baseURL: String) -> (DefaultNetworkClient, MockURLSession) {
    let session = MockURLSession()
    session.setMockResponse(statusCode: 204)
    let client = DefaultNetworkClient(configuration: makeTestNetworkConfiguration(baseURL: baseURL), session: session)
    return (client, session)
}

/// One endpoint path resolved against one base URL path.
struct WireFormPathCase: Sendable, CustomTestStringConvertible {
    let basePath: String
    let endpointPath: String
    let expectedPath: String

    var testDescription: String {
        "'\(basePath)' + '\(endpointPath)' -> '\(expectedPath)'"
    }
}

/// Endpoint paths that end with `/` and have at least one segment.
private let trailingSlashCases: [WireFormPathCase] = [
    WireFormPathCase(basePath: "", endpointPath: "/users/", expectedPath: "/users/"),
    WireFormPathCase(basePath: "", endpointPath: "users/", expectedPath: "/users/"),
    WireFormPathCase(basePath: "/v1", endpointPath: "/users/", expectedPath: "/v1/users/"),
    WireFormPathCase(basePath: "/v1/", endpointPath: "users/", expectedPath: "/v1/users/"),
    WireFormPathCase(basePath: "/v1", endpointPath: "/users/42/", expectedPath: "/v1/users/42/"),
    WireFormPathCase(basePath: "/v1", endpointPath: "/users//", expectedPath: "/v1/users/"),
    WireFormPathCase(basePath: "/v1", endpointPath: "/files/a%2Fb/", expectedPath: "/v1/files/a%2Fb/"),
]

/// Endpoint paths whose resolution must not change.
private let unchangedPathCases: [WireFormPathCase] = [
    WireFormPathCase(basePath: "", endpointPath: "/users", expectedPath: "/users"),
    WireFormPathCase(basePath: "/v1", endpointPath: "/users", expectedPath: "/v1/users"),
    WireFormPathCase(basePath: "/v1/", endpointPath: "users", expectedPath: "/v1/users"),
    WireFormPathCase(basePath: "/v1", endpointPath: "/files/a%2F", expectedPath: "/v1/files/a%2F"),
    WireFormPathCase(basePath: "", endpointPath: "", expectedPath: "/"),
    WireFormPathCase(basePath: "", endpointPath: "/", expectedPath: "/"),
    WireFormPathCase(basePath: "/v1", endpointPath: "", expectedPath: "/v1"),
    WireFormPathCase(basePath: "/v1/", endpointPath: "/", expectedPath: "/v1"),
    WireFormPathCase(basePath: "/v1", endpointPath: "//", expectedPath: "/v1"),
]

/// The OpenAPI transport rejects a `//` request target as an authority
/// override before it resolves any path, so those cases do not apply to it.
private let transportUnchangedPathCases = unchangedPathCases.filter { !$0.endpointPath.hasPrefix("//") }

// MARK: - Query names and values

@Suite("Query wire encoding")
struct QueryWireEncodingTests {
    @Test("A buffered query sends + in names and values as %2B and changes no other escape")
    func bufferedQueryEscapesPlus() async throws {
        let (client, session) = makeCapturingClient(baseURL: "https://api.example.com/v1")

        _ = try await client.request(EndpointBuilder<EmptyResponse>.get("/search").query([plusName: plusValue]))

        let url = try #require(session.capturedRequest?.url)
        #expect(url.absoluteString == "https://api.example.com/v1/search?\(encodedPlusPair)")
    }

    @Test("The macro-generated query sends + as %2B and keeps space as %20")
    func macroQueryEscapesPlus() async throws {
        let (client, session) = makeCapturingClient(baseURL: "https://api.example.com/v1")

        _ = try await client.request(MacroPlusSearch(query: PlusSearchQuery(term: "+8210 1234")))

        let url = try #require(session.capturedRequest?.url)
        #expect(url.absoluteString == "https://api.example.com/v1/search?c%2B%2B=%2B8210%201234")
    }

    @Test("Appended query items keep the configured base URL query byte for byte")
    func bufferedQueryKeepsBaseQuery() async throws {
        let (client, session) = makeCapturingClient(baseURL: "https://api.example.com/v1?\(baseQuery)")

        _ = try await client.request(EndpointBuilder<EmptyResponse>.get("/search").query(["phone": "+8210"]))

        let url = try #require(session.capturedRequest?.url)
        #expect(url.absoluteString == "https://api.example.com/v1/search?\(baseQuery)&phone=%2B8210")
    }

    @Test("Encoded requests send + in query names and values as %2B")
    func encodedRequestQueryEscapesPlus() async throws {
        let (client, session) = makeCapturingClient(baseURL: "https://api.example.com/v1")
        let options = try EncodedRequestOptions(queryItems: [URLQueryItem(name: plusName, value: plusValue)])
            .addingQuery(["phone": "+8210"])

        _ = try await client.request(
            EncodedRequest<EmptyResponse>(
                method: .get,
                path: "/search",
                auth: .anonymous,
                options: options,
                responseDecoder: .noContent()
            )
        )

        let url = try #require(session.capturedRequest?.url)
        #expect(url.absoluteString == "https://api.example.com/v1/search?\(encodedPlusPair)&phone=%2B8210")
    }

    @Test("A query-placed API key sends + as %2B and keeps the earlier query bytes")
    func queryAPIKeyEscapesPlus() async throws {
        let security = try RequestSecurity(
            origin: try #require(URL(string: "https://api.example.com")),
            alternatives: [[.apiKey(id: "key", name: "api+key", location: .query)]],
            provider: FixedQueryCredentialProvider(value: "AbC+/dE=="),
            allowsQueryCredentials: true
        )
        let (client, session) = makeCapturingClient(baseURL: "https://api.example.com/v1?\(baseQuery)")

        _ = try await client.request(QueryKeySearch(requestSecurity: security, parameters: [plusName: "1+1"]))

        let url = try #require(session.capturedRequest?.url)
        #expect(
            url.absoluteString
                == "https://api.example.com/v1/search?\(baseQuery)&c%2B%2B=1%2B1&api%2Bkey=AbC%2B/dE%3D%3D"
        )
    }

    @Test("A streaming request, which serializes no query, keeps the base URL query byte for byte")
    func streamingKeepsBaseQuery() async throws {
        let host = uniqueWireHost()
        let baseURL = try #require(URL(string: "https://\(host)/v1?\(baseQuery)"))
        let client = DefaultNetworkClient(
            configuration: NetworkConfiguration(baseURL: baseURL),
            session: makeWireRecordingSession()
        )

        var lines: [String] = []
        for try await line in client.stream(WireLineStream(path: "/events")) {
            lines.append(line)
        }

        #expect(lines == ["ok"])
        #expect(WireRecordingURLProtocol.urls(forHost: host) == ["https://\(host)/v1/events?\(baseQuery)"])
    }

    @Test("Log, curl and observability renderings never double-encode %2B")
    func displayRenderingsKeepEncodedPlus() throws {
        let raw = "https://api.example.com/search?\(encodedPlusPair)"
        let url = try #require(URL(string: raw))

        #expect(DefaultNetworkLogger(options: .verbose).sanitize(url: url) == raw)
        #expect(NetworkURLMetadataRedactor.string(from: url, includesQueryValues: true) == raw)
        let redactedRenderings = [
            DefaultNetworkLogger().sanitize(url: url),
            NetworkURLMetadataRedactor.string(from: url),
            NetworkError.redactedURLString(from: url) ?? "",
        ]
        for rendering in redactedRenderings {
            #expect(rendering.hasPrefix("https://api.example.com/search?"))
            #expect(!rendering.contains("%25"))
            #expect(!rendering.contains("a%2Bb"))
        }
    }
}

// MARK: - Endpoint path trailing slash

@Suite("Endpoint path trailing slash")
struct EndpointTrailingSlashTests {
    @Test("EndpointPathBuilder keeps exactly one trailing slash", arguments: trailingSlashCases)
    func builderKeepsTrailingSlash(_ testCase: WireFormPathCase) throws {
        let url = try EndpointPathBuilder.makeURL(
            baseURL: try #require(URL(string: "https://api.example.com\(testCase.basePath)")),
            endpointPath: testCase.endpointPath
        )

        #expect(url.absoluteString == "https://api.example.com\(testCase.expectedPath)")
    }

    @Test("EndpointPathBuilder resolves other paths as before", arguments: unchangedPathCases)
    func builderResolvesOtherPathsAsBefore(_ testCase: WireFormPathCase) throws {
        let url = try EndpointPathBuilder.makeURL(
            baseURL: try #require(URL(string: "https://api.example.com\(testCase.basePath)")),
            endpointPath: testCase.endpointPath
        )

        #expect(url.absoluteString == "https://api.example.com\(testCase.expectedPath)")
    }

    @Test("A trailing slash keeps dot-segment admission", arguments: ["/users/../", "/users/./", "/%2e%2e/"])
    func trailingSlashKeepsDotSegmentAdmission(path: String) throws {
        let baseURL = try #require(URL(string: "https://api.example.com/v1"))

        #expect(throws: NetworkError.self) {
            _ = try EndpointPathBuilder.makeURL(baseURL: baseURL, endpointPath: path)
        }
    }

    @Test("The client sends a trailing slash", arguments: trailingSlashCases)
    func clientKeepsTrailingSlash(_ testCase: WireFormPathCase) async throws {
        let (client, session) = makeCapturingClient(baseURL: "https://api.example.com\(testCase.basePath)")

        _ = try await client.request(EndpointBuilder<EmptyResponse>.get(testCase.endpointPath))

        let url = try #require(session.capturedRequest?.url)
        #expect(url.absoluteString == "https://api.example.com\(testCase.expectedPath)")
    }

    @Test("The client resolves other paths as before", arguments: unchangedPathCases)
    func clientResolvesOtherPathsAsBefore(_ testCase: WireFormPathCase) async throws {
        let (client, session) = makeCapturingClient(baseURL: "https://api.example.com\(testCase.basePath)")

        _ = try await client.request(EndpointBuilder<EmptyResponse>.get(testCase.endpointPath))

        let url = try #require(session.capturedRequest?.url)
        #expect(url.absoluteString == "https://api.example.com\(testCase.expectedPath)")
    }

    @Test("A macro placeholder path keeps its trailing slash after expansion")
    func macroPlaceholderPathKeepsTrailingSlash() async throws {
        let (client, session) = makeCapturingClient(baseURL: "https://api.example.com/v1")

        _ = try await client.request(MacroTrailingSlashUser(id: 42))

        let url = try #require(session.capturedRequest?.url)
        #expect(MacroTrailingSlashUser(id: 42).path == "/users/42/")
        #expect(url.absoluteString == "https://api.example.com/v1/users/42/")
    }

    @Test("A trailing slash comes before the base URL query")
    func trailingSlashPrecedesBaseQuery() async throws {
        let (client, session) = makeCapturingClient(baseURL: "https://api.example.com/v1?\(baseQuery)")

        _ = try await client.request(EndpointBuilder<EmptyResponse>.get("/users/").query(["phone": "+8210"]))

        let url = try #require(session.capturedRequest?.url)
        #expect(url.absoluteString == "https://api.example.com/v1/users/?\(baseQuery)&phone=%2B8210")
    }

    @Test("A streaming request keeps a trailing slash")
    func streamingKeepsTrailingSlash() async throws {
        let host = uniqueWireHost()
        let client = DefaultNetworkClient(
            configuration: NetworkConfiguration(baseURL: try #require(URL(string: "https://\(host)/v1"))),
            session: makeWireRecordingSession()
        )

        var lines: [String] = []
        for try await line in client.stream(WireLineStream(path: "/events/")) {
            lines.append(line)
        }

        #expect(lines == ["ok"])
        #expect(WireRecordingURLProtocol.urls(forHost: host) == ["https://\(host)/v1/events/"])
    }
}

// MARK: - OpenAPI client transport

@Suite("InnoNetworkClientTransport URL resolution")
struct InnoNetworkOpenAPITransportURLTests {
    private func send(path: String, basePath: String) async throws -> (host: String, status: Int) {
        let host = uniqueWireHost()
        let transport = InnoNetworkClientTransport(session: makeWireRecordingSession())
        let (response, _) = try await transport.send(
            HTTPRequest(method: .get, scheme: nil, authority: nil, path: path),
            body: nil,
            baseURL: try #require(URL(string: "https://\(host)\(basePath)")),
            operationID: "wire-form"
        )
        return (host, response.status.code)
    }

    @Test("The OpenAPI transport keeps a trailing slash", arguments: trailingSlashCases)
    func transportKeepsTrailingSlash(_ testCase: WireFormPathCase) async throws {
        let (host, status) = try await send(path: testCase.endpointPath, basePath: testCase.basePath)

        #expect(status == 200)
        #expect(WireRecordingURLProtocol.urls(forHost: host) == ["https://\(host)\(testCase.expectedPath)"])
    }

    @Test("The OpenAPI transport resolves other paths as before", arguments: transportUnchangedPathCases)
    func transportResolvesOtherPathsAsBefore(_ testCase: WireFormPathCase) async throws {
        let (host, status) = try await send(path: testCase.endpointPath, basePath: testCase.basePath)

        #expect(status == 200)
        #expect(WireRecordingURLProtocol.urls(forHost: host) == ["https://\(host)\(testCase.expectedPath)"])
    }

    @Test("The OpenAPI transport keeps a trailing slash before the generated query")
    func transportKeepsTrailingSlashBeforeQuery() async throws {
        let (host, status) = try await send(path: "/users/?b=2&a=1", basePath: "/root")

        #expect(status == 200)
        #expect(WireRecordingURLProtocol.urls(forHost: host) == ["https://\(host)/root/users/?b=2&a=1"])
    }

    @Test("The OpenAPI transport forwards the generated query without re-encoding it")
    func transportForwardsGeneratedQueryVerbatim() async throws {
        let (host, status) = try await send(path: "/search?q=c%2B%2B+d&sp=a%20b", basePath: "/root")

        #expect(status == 200)
        #expect(WireRecordingURLProtocol.urls(forHost: host) == ["https://\(host)/root/search?q=c%2B%2B+d&sp=a%20b"])
    }
}
