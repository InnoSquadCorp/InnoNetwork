import Foundation
import Testing

@testable import InnoNetwork

@Suite("Server reconnect hints for streams")
struct StreamingReconnectDelayTests {
    @Test("A server hint replaces the endpoint delay up to 60 seconds")
    func hintReplacesEndpointDelayUpToCap() {
        let policy = StreamingResumePolicy.serverSentEvents(maxAttempts: 3, retryDelay: 1)

        #expect(policy.reconnectDelay(serverHint: nil) == 1)
        #expect(policy.reconnectDelay(serverHint: 0) == 0)
        #expect(policy.reconnectDelay(serverHint: 5) == 5)
        #expect(policy.reconnectDelay(serverHint: 3_600_000) == 60)
    }

    @Test("An endpoint delay longer than 60 seconds raises the cap to it")
    func longerEndpointDelayRaisesCap() {
        let policy = StreamingResumePolicy.lastEventID(maxAttempts: 3, retryDelay: 300)

        #expect(policy.reconnectDelay(serverHint: 120) == 120)
        #expect(policy.reconnectDelay(serverHint: 3_600) == 300)
    }
}
