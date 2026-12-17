import Foundation
import InnoNetwork
import Testing
import os

@testable import InnoNetworkUpload

/// UIKit's background-session completion handler must be called exactly once,
/// on the main thread. An invalidated session never reports finished events,
/// so shutdown has to return the handler it still holds.
@Suite("Upload shutdown returns background completion handlers")
struct UploadShutdownBackgroundCompletionTests {

    @Test("Shutdown calls a handler that no finished-events report claimed, on the main thread")
    func shutdownReleasesUnclaimedHandler() async {
        let (manager, _, _) = makeUploadHarness()
        let probe = UploadCompletionCallProbe()

        manager.handleBackgroundEvents {
            probe.record(onMainThread: Thread.isMainThread)
        }
        #expect(probe.calls == 0)

        await manager.shutdown()

        #expect(probe.calls == 1)
        #expect(probe.allOnMainThread)
    }

    @Test("A handler handed over after shutdown is called at once")
    func handlerAfterShutdownIsCalledImmediately() async {
        let (manager, _, _) = makeUploadHarness()
        await manager.shutdown()

        let probe = UploadCompletionCallProbe()
        manager.handleBackgroundEvents {
            probe.record(onMainThread: Thread.isMainThread)
        }

        #expect(probe.calls == 1)
    }

    @Test("A finished-events report calls the handler on the main thread, and shutdown does not call it again")
    func finishedEventsCallHandlerOnceOnMainThread() async {
        let (manager, _, channel) = makeUploadHarness()
        let probe = UploadCompletionCallProbe()

        await withCheckedContinuation { continuation in
            manager.handleBackgroundEvents {
                probe.record(onMainThread: Thread.isMainThread)
                continuation.resume()
            }
            channel.send(.backgroundEventsFinished)
        }
        #expect(probe.calls == 1)
        #expect(probe.allOnMainThread)

        await manager.shutdown()

        #expect(probe.calls == 1)
    }

    @Test("A closed store returns the unclaimed handler and hands back later ones")
    func closedStoreReturnsUnclaimedHandler() throws {
        let store = UploadBackgroundCompletionStore()
        let probe = UploadCompletionCallProbe()

        #expect(store.set { probe.record(onMainThread: true) } == nil)
        let unclaimed = try #require(store.close())
        #expect(store.markEventsFinished() == nil)
        #expect(store.close() == nil)

        let returned = try #require(store.set { probe.record(onMainThread: true) })
        unclaimed()
        returned()
        #expect(probe.calls == 2)
    }
}

private final class UploadCompletionCallProbe: Sendable {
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
