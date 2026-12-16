import Foundation
import Testing

@testable import InnoNetwork

@Suite("NetworkError classification helpers")
struct NetworkErrorClassificationTests {
    @Test("category maps each public error case")
    func categoryMapsEachPublicErrorCase() {
        #expect(NetworkError.configuration(reason: .invalidRequest("bad")).category == .configuration)
        #expect(NetworkError.statusCode(response(statusCode: 500)).category == .statusCode)
        #expect(decodingError.category == .decoding)
        #expect(underlyingError.category == .transport)
        #expect(reachabilityError.category == .reachability)
        #expect(NetworkError.trustEvaluationFailed(.missingServerTrust).category == .trust)
        #expect(NetworkError.cancelled.category == .cancellation)
        #expect(NetworkError.timeout(reason: .requestTimeout).category == .timeout)
    }

    @Test("retry hint mirrors built-in transient classes")
    func retryHintMirrorsBuiltInTransientClasses() {
        #expect(NetworkError.statusCode(response(statusCode: 408)).isRetriableHint)
        #expect(NetworkError.statusCode(response(statusCode: 429)).isRetriableHint)
        #expect(NetworkError.statusCode(response(statusCode: 503)).isRetriableHint)
        #expect(NetworkError.statusCode(response(statusCode: 404)).isRetriableHint == false)
        #expect(underlyingError.isRetriableHint)
        #expect(reachabilityError.isRetriableHint)
        #expect(NetworkError.timeout(reason: .connectionTimeout).isRetriableHint)
        #expect(NetworkError.cancelled.isRetriableHint == false)
        #expect(decodingError.isRetriableHint == false)
        #expect(NetworkError.trustEvaluationFailed(.missingServerTrust).isRetriableHint == false)
    }

    @Test(
        "Permanent server failures are not transient",
        arguments: [501, 505, 506, 508, 510, 511]
    )
    func permanentServerFailuresAreNotTransient(_ statusCode: Int) {
        let error = NetworkError.statusCode(response(statusCode: statusCode))
        #expect(error.isTransient == false)
        #expect(error.isRetriableHint == false)
        #expect(NetworkError.isTransientServerFailure(statusCode: statusCode) == false)
    }

    @Test(
        "Other server failures stay transient",
        arguments: [500, 502, 503, 504, 507, 509, 520, 599]
    )
    func otherServerFailuresStayTransient(_ statusCode: Int) {
        let error = NetworkError.statusCode(response(statusCode: statusCode))
        #expect(error.isTransient)
        #expect(error.isRetriableHint)
        #expect(NetworkError.isTransientServerFailure(statusCode: statusCode))
    }

    @Test("Only 408, 429 and transient server failures are transient statuses")
    func transientStatusCodesAreBounded() {
        #expect(NetworkError.isTransientStatusCode(408))
        #expect(NetworkError.isTransientStatusCode(429))
        #expect(NetworkError.isTransientStatusCode(503))
        for statusCode in [200, 304, 400, 404, 409, 501, 600] {
            #expect(NetworkError.isTransientStatusCode(statusCode) == false, "\(statusCode)")
        }
        // The breaker counts server failures only: throttling is no evidence
        // that the host is failing.
        #expect(NetworkError.isTransientServerFailure(statusCode: 408) == false)
        #expect(NetworkError.isTransientServerFailure(statusCode: 429) == false)
    }

    @Test("The default retry policy does not retry a permanent server failure")
    func defaultRetryPolicySkipsPermanentServerFailures() {
        let policy = ExponentialBackoffRetryPolicy(maxRetries: 2, retryDelay: 0)
        let request = URLRequest(url: URL(string: "https://example.com/items")!)
        let permanent = policy.shouldRetry(
            error: .statusCode(response(statusCode: 501)),
            retryIndex: 0,
            request: request,
            response: nil
        )
        let transient = policy.shouldRetry(
            error: .statusCode(response(statusCode: 502)),
            retryIndex: 0,
            request: request,
            response: nil
        )
        #expect(permanent == .noRetry)
        #expect(transient == .retry)
    }

    @Test("user visible hint suppresses programmer errors and cancellation")
    func userVisibleHintSuppressesProgrammerErrorsAndCancellation() {
        #expect(NetworkError.configuration(reason: .invalidBaseURL("bad")).isUserVisible == false)
        #expect(NetworkError.configuration(reason: .invalidRequest("bad")).isUserVisible == false)
        #expect(NetworkError.configuration(reason: .offline("offline")).isUserVisible)
        #expect(NetworkError.cancelled.isUserVisible == false)
        #expect(NetworkError.statusCode(response(statusCode: 500)).isUserVisible)
        #expect(NetworkError.timeout(reason: .requestTimeout).isUserVisible)
    }

    private var decodingError: NetworkError {
        NetworkError.decoding(
            stage: .responseBody,
            underlying: SendableUnderlyingError(domain: "test", code: 1, message: "decode"),
            response: response(statusCode: 200)
        )
    }

    private var underlyingError: NetworkError {
        NetworkError.underlying(
            SendableUnderlyingError(
                domain: NSURLErrorDomain,
                code: URLError.Code.networkConnectionLost.rawValue,
                message: "lost"
            ),
            nil
        )
    }

    private var reachabilityError: NetworkError {
        NetworkError.reachability(
            .notConnectedToInternet,
            SendableUnderlyingError(
                domain: NSURLErrorDomain,
                code: URLError.Code.notConnectedToInternet.rawValue,
                message: "offline"
            ),
            nil
        )
    }

    private func response(statusCode: Int) -> Response {
        let url = URL(string: "https://api.example.com/error")!
        let request = URLRequest(url: url)
        let httpResponse = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: nil
        )!
        return Response(statusCode: statusCode, data: Data(), request: request, response: httpResponse)
    }
}
