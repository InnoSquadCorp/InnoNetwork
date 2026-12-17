import Foundation
import InnoNetworkTestSupport
import Testing
import os

@testable import InnoNetwork
@testable import InnoNetworkDownload

/// UIKit's background-session completion handler must be called exactly once,
/// on the main thread. An invalidated session never reports finished events,
/// so shutdown has to return every handler it still holds.
@Suite("Download shutdown returns background completion handlers")
struct DownloadShutdownBackgroundCompletionTests {

    @Test("Shutdown calls a handler that no finished-events report claimed, on the main thread")
    func shutdownReleasesUnclaimedHandler() async throws {
        let harness = try StubDownloadHarness(
            backgroundTransfers: true,
            label: "shutdown-releases-completion"
        )
        #expect(await harness.manager.waitForRestoration())
        let probe = CompletionCallProbe()

        harness.handleBackgroundSessionCompletion {
            probe.record(onMainThread: Thread.isMainThread)
        }
        try? await Task.sleep(for: .milliseconds(25))
        #expect(probe.calls == 0)

        await harness.manager.shutdown()

        #expect(probe.calls == 1)
        #expect(probe.allOnMainThread)
    }

    @Test("A handler handed over after shutdown is called at once")
    func handlerAfterShutdownIsCalledImmediately() async throws {
        let harness = try StubDownloadHarness(
            backgroundTransfers: true,
            label: "completion-after-shutdown"
        )
        #expect(await harness.manager.waitForRestoration())
        await harness.manager.shutdown()

        let probe = CompletionCallProbe()
        harness.handleBackgroundSessionCompletion {
            probe.record(onMainThread: Thread.isMainThread)
        }

        #expect(probe.calls == 1)
    }

    @Test("A handler already returned by a finished-events report is not called again by shutdown")
    func claimedHandlerIsCalledOnce() async throws {
        let harness = try StubDownloadHarness(
            backgroundTransfers: true,
            label: "claimed-completion-once"
        )
        #expect(await harness.manager.waitForRestoration())
        let probe = CompletionCallProbe()

        harness.handleBackgroundSessionCompletion {
            probe.record(onMainThread: Thread.isMainThread)
        }
        harness.injectBackgroundEventsFinished()
        let deadline = ContinuousClock().now.advanced(by: TestWaitBudget.upperBound(.seconds(2)))
        while probe.calls == 0, ContinuousClock().now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(probe.calls == 1)

        await harness.manager.shutdown()

        #expect(probe.calls == 1)
    }

    @Test("A closed store refuses new handlers and returns the unclaimed ones")
    func closedStoreReturnsUnclaimedHandlers() throws {
        let store = BackgroundCompletionStore()
        let probe = CompletionCallProbe()

        #expect(store.set { probe.record(onMainThread: true) })
        #expect(store.set { probe.record(onMainThread: true) })
        let claimed = try #require(store.take())

        let unclaimed = store.close()
        #expect(unclaimed.count == 1)
        #expect(store.take() == nil)
        #expect(!store.set { probe.record(onMainThread: true) })
        #expect(store.close().isEmpty)

        claimed()
        unclaimed.forEach { $0() }
        #expect(probe.calls == 2)
    }
}

private final class CompletionCallProbe: Sendable {
    private struct State {
        var calls = 0
        var allOnMainThread = true
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func record(onMainThread: Bool) {
        state.withLock {
            $0.calls += 1
            $0.allOnMainThread = $0.allOnMainThread && onMainThread
        }
    }

    var calls: Int { state.withLock { $0.calls } }
    var allOnMainThread: Bool { state.withLock { $0.allOnMainThread } }
}
