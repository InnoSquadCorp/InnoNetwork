import Foundation
import Testing

@testable import InnoNetwork

/// What a cookie probe endpoint answers: the `Cookie` header it received, or
/// a fixed value.
struct CookieProbeValue: Decodable, Sendable, Equatable {
    let value: String
}

/// Where a `Cookie` header that the app sends itself comes from.
enum ExplicitCookieSource: String, Sendable, CaseIterable {
    case endpointHeader
    case requestInterceptor
}

private struct CookieAddingInterceptor: RequestInterceptor {
    func adapt(_ urlRequest: URLRequest) async throws -> URLRequest {
        var request = urlRequest
        request.setValue("explicit=1", forHTTPHeaderField: "Cookie")
        return request
    }
}

@Suite("Default client cookies", .timeLimit(.minutes(1)))
struct DefaultClientCookieTests {
    @Test("The default client's session has no cookie store and neither sends nor accepts stored cookies")
    func defaultSessionDeclaresNoCookies() throws {
        let session = DefaultNetworkClient.makeDefaultURLSession(
            configuration: .safeDefaults(baseURL: try #require(URL(string: "https://api.example.com")))
        )
        defer { session.invalidateAndCancel() }

        #expect(session.configuration.httpCookieStorage == nil)
        #expect(session.configuration.httpCookieAcceptPolicy == .never)
        #expect(session.configuration.httpShouldSetCookies == false)
    }

    @Test("The default client neither keeps a Set-Cookie cookie nor sends one, as in 6.x")
    func defaultClientKeepsNoCookies() async throws {
        let server = try CookieLoopbackHTTPServer { request in
            var response = LoopbackHTTPResponse(
                headers: ["Content-Type": "application/json"],
                body: #"{"value":"ok"}"#
            )
            if request.path == "/sign-in" {
                response.headers["Set-Cookie"] = "sid=server-set; Path=/"
            }
            return response
        }
        defer { server.stop() }
        let client = DefaultNetworkClient(
            configuration: NetworkConfiguration(baseURL: server.baseURL, allowsInsecureHTTP: true)
        )

        _ = try await client.request(EndpointBuilder<CookieProbeValue>.get("/sign-in"))
        _ = try await client.request(EndpointBuilder<CookieProbeValue>.get("/profile"))

        let requests = server.capturedRequests()
        #expect(requests.map(\.path) == ["/sign-in", "/profile"])
        #expect(requests.map { $0.headers["cookie"] } == [nil, nil])
    }

    @Test(
        "A Cookie header that the app sets still reaches the server as it is",
        arguments: ExplicitCookieSource.allCases
    )
    func explicitCookieHeaderIsSent(source: ExplicitCookieSource) async throws {
        let server = try CookieLoopbackHTTPServer { _ in
            LoopbackHTTPResponse(headers: ["Content-Type": "application/json"], body: #"{"value":"ok"}"#)
        }
        defer { server.stop() }
        let client = DefaultNetworkClient(
            configuration: NetworkConfiguration(
                baseURL: server.baseURL,
                requestInterceptors: source == .requestInterceptor ? [CookieAddingInterceptor()] : [],
                allowsInsecureHTTP: true
            )
        )
        var endpoint = EndpointBuilder<CookieProbeValue>.get("/profile")
        if source == .endpointHeader {
            endpoint = endpoint.header("Cookie", value: "explicit=1")
        }

        _ = try await client.request(endpoint)

        #expect(server.capturedRequests().map { $0.headers["cookie"] } == ["explicit=1"])
    }
}
