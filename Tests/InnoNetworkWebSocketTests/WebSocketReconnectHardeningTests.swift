import Foundation
import InnoNetworkTestSupport
import Testing
import os

@testable import InnoNetwork
@testable import InnoNetworkWebSocket

@Suite("WebSocket Reconnect Hardening Tests")
struct WebSocketReconnectHardeningTests {

    @Test("Non-finite reconnect settings become values a timer can schedule")
    func nonFiniteReconnectSettingsAreClamped() {
        let infinite = WebSocketConfiguration(
            reconnectDelay: .infinity,
            maxReconnectDelay: .infinity,
            reconnectMaxTotalDuration: .infinity
        )
        #expect(infinite.reconnectDelay == .greatestFiniteMagnitude)
        #expect(infinite.maxReconnectDelay == 0)
        #expect(infinite.reconnectMaxTotalDuration == 0)

        let undefined = WebSocketConfiguration(
            reconnectDelay: .nan,
            maxReconnectDelay: .nan,
            reconnectMaxTotalDuration: .nan
        )
        #expect(undefined.reconnectDelay == 0)
        #expect(undefined.maxReconnectDelay == 0)
        #expect(undefined.reconnectMaxTotalDuration == 0)
    }

    @Test(
        "An infinite delay cap or reconnect budget still schedules the reconnect",
        .timeLimit(.minutes(1)),
        arguments: [false, true]
    )
    func infiniteCapOrBudgetStillReconnects(infiniteCap: Bool) async {
        let clock = TestClock()
        let registry = WebSocketRuntimeRegistry()
        let coordinator = WebSocketReconnectCoordinator(
            configuration: WebSocketConfiguration(
                reconnectDelay: 0.5,
                reconnectJitterRatio: 0,
                maxReconnectDelay: infiniteCap ? .infinity : 0,
                maxReconnectAttempts: 5,
                reconnectMaxTotalDuration: infiniteCap ? 0 : .infinity
            ),
            runtimeRegistry: registry,
            clock: clock
        )
        let task = WebSocketTask(url: URL(string: "wss://example.invalid/infinite-bound")!)
        await task.restoreStateForTesting(.disconnected)
        _ = await task.incrementAttemptedReconnectCount()

        let (started, continuation) = AsyncStream<Void>.makeStream()
        await coordinator.attemptReconnect(task: task) { _ in continuation.yield() }

        // Before the fix the delay could not be computed, so no timer was
        // armed and the task stayed `.reconnecting` with nothing to end it.
        #expect(await clock.waitForWaiters(count: 1))
        clock.advance(by: .seconds(1))
        var iterator = started.makeAsyncIterator()
        #expect(await iterator.next() != nil)
        await registry.cancelReconnectTask(for: task.id)
    }

    @Test("An infinite reconnect delay ends when the reconnect window does", .timeLimit(.minutes(1)))
    func infiniteDelayEndsWithTheReconnectWindow() async {
        let clock = TestClock()
        let registry = WebSocketRuntimeRegistry()
        let coordinator = WebSocketReconnectCoordinator(
            configuration: WebSocketConfiguration(
                reconnectDelay: .infinity,
                reconnectJitterRatio: 0,
                maxReconnectAttempts: 5,
                reconnectMaxTotalDuration: 2
            ),
            runtimeRegistry: registry,
            clock: clock
        )
        let task = WebSocketTask(url: URL(string: "wss://example.invalid/infinite-delay")!)
        await task.restoreStateForTesting(.disconnected)
        _ = await task.incrementAttemptedReconnectCount()

        let (expired, continuation) = AsyncStream<Void>.makeStream()
        await coordinator.attemptReconnect(
            task: task,
            onBudgetExceeded: { _ in continuation.yield() },
            startConnection: { _ in Issue.record("An infinite delay must not start a connection") }
        )

        #expect(await clock.waitForWaiters(count: 1))
        clock.advance(by: .seconds(2))
        var iterator = expired.makeAsyncIterator()
        #expect(await iterator.next() != nil)
        await registry.cancelReconnectTask(for: task.id)
    }

    @Test("Reconnect delay never collapses below the configured floor when count == 0")
    func reconnectDelayClampedAtCountZero() async {
        let clock = TestClock()
        let registry = WebSocketRuntimeRegistry()
        let coordinator = WebSocketReconnectCoordinator(
            configuration: WebSocketConfiguration(
                reconnectDelay: 1.0,
                reconnectJitterRatio: 0,
                maxReconnectAttempts: 5
            ),
            runtimeRegistry: registry,
            clock: clock
        )

        let task = WebSocketTask(url: URL(string: "wss://example.invalid/zero")!)
        await task.restoreStateForTesting(.disconnected)
        // Note: do *not* increment attemptedReconnectCount before kicking off
        // the schedule — the coordinator must defend against the count==0
        // pow(2, -1) underflow.

        let startCalled = OSAllocatedUnfairLock<Bool>(initialState: false)
        await coordinator.attemptReconnect(task: task) { _ in
            startCalled.withLock { $0 = true }
        }

        #expect(await clock.waitForWaiters(count: 1))
        // 0.5s would be enough only if the underflow leaked; 1.0s is the
        // configured floor.
        clock.advance(by: .seconds(0.999))
        try? await Task.sleep(nanoseconds: 20_000_000)
        #expect(startCalled.withLock { $0 } == false, "delay collapsed below configured floor")

        clock.advance(by: .seconds(0.001))
        let dispatched = await waitForCondition(timeout: 1.0) {
            startCalled.withLock { $0 }
        }
        #expect(dispatched)
        await registry.cancelReconnectTask(for: task.id)
    }

    @Test("randomOffset is always invoked with lowerBound <= upperBound")
    func randomOffsetBoundsAreOrdered() async {
        let registry = WebSocketRuntimeRegistry()
        // Force a configuration where jitter dominates the cap so any
        // floating-point round-off in the (cappedBase - jitter) lower bound
        // would otherwise push it above the upper bound.
        let coordinator = WebSocketReconnectCoordinator(
            configuration: WebSocketConfiguration(
                reconnectDelay: 1.0,
                reconnectJitterRatio: 1.0,
                maxReconnectDelay: 0.5,
                maxReconnectAttempts: 20
            ),
            runtimeRegistry: registry,
            clock: TestClock(),
            randomOffset: { range in
                #expect(
                    range.lowerBound <= range.upperBound,
                    "randomOffset received inverted bounds: \(range.lowerBound)...\(range.upperBound)"
                )
                return range.lowerBound
            }
        )
        let task = WebSocketTask(url: URL(string: "wss://example.invalid/bounds")!)
        for _ in 0..<10 {
            _ = await task.incrementAttemptedReconnectCount()
        }
        await task.restoreStateForTesting(.disconnected)
        await coordinator.attemptReconnect(task: task) { _ in }
        await registry.cancelReconnectTask(for: task.id)
    }

    @Test("reconnectMaxTotalDuration returns .exceeded once the cumulative budget is exhausted")
    func reconnectMaxTotalDurationEnforced() async {
        let registry = WebSocketRuntimeRegistry()
        let clock = TestClock()
        let coordinator = WebSocketReconnectCoordinator(
            configuration: WebSocketConfiguration(
                reconnectDelay: 0,
                reconnectJitterRatio: 0,
                maxReconnectAttempts: 1_000,
                reconnectMaxTotalDuration: 5.0
            ),
            runtimeRegistry: registry,
            clock: clock
        )
        let task = WebSocketTask(url: URL(string: "wss://example.invalid/budget")!)

        let first = await coordinator.reconnectAction(task: task)
        #expect(first == .retry, "first reconnect should retry when within budget")

        // Advance the monotonic clock past the configured budget. The next
        // call must return .exceeded even though the per-attempt cap has
        // not been reached.
        clock.advance(by: .milliseconds(5_500))
        let second = await coordinator.reconnectAction(task: task)
        #expect(second == .exceeded(reason: .duration))
    }

    @Test("Successful reconnect clears the cumulative budget window")
    func reconnectWindowClearsAfterSuccess() async {
        let task = WebSocketTask(url: URL(string: "wss://example.invalid/clear")!)
        await task.beginReconnectWindowIfNeeded(now: .seconds(1_000))
        #expect(await task.reconnectWindowStartedAt != nil)
        await task.clearReconnectWindow()
        #expect(await task.reconnectWindowStartedAt == nil)
    }

    @Test("Calling attemptReconnect twice cancels the prior schedule before installing the new one")
    func attemptReconnectCancelsPriorSchedule() async {
        let clock = TestClock()
        let registry = WebSocketRuntimeRegistry()
        let coordinator = WebSocketReconnectCoordinator(
            configuration: WebSocketConfiguration(
                reconnectDelay: 0.5,
                reconnectJitterRatio: 0,
                maxReconnectAttempts: 5
            ),
            runtimeRegistry: registry,
            clock: clock
        )
        let task = WebSocketTask(url: URL(string: "wss://example.invalid/swap")!)
        await task.restoreStateForTesting(.disconnected)
        _ = await task.incrementAttemptedReconnectCount()

        let startCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        await coordinator.attemptReconnect(task: task) { _ in
            startCount.withLock { $0 += 1 }
        }
        // Second attempt must cancel the first before installing itself —
        // otherwise both schedules will fire startConnection back-to-back
        // when the clock advances.
        await coordinator.attemptReconnect(task: task) { _ in
            startCount.withLock { $0 += 1 }
        }

        #expect(await clock.waitForWaiters(count: 1))
        clock.advance(by: .seconds(1))
        try? await Task.sleep(nanoseconds: 30_000_000)
        #expect(
            startCount.withLock { $0 } == 1,
            "duplicate attemptReconnect should not fire startConnection twice"
        )
        await registry.cancelReconnectTask(for: task.id)
    }

    @Test("Non-cancellation sleep failures publish a paired .error event for telemetry")
    func nonCancellationSleepFailurePublishesEvent() async {
        let registry = WebSocketRuntimeRegistry()
        let eventHub = TaskEventHub<WebSocketEvent>()
        let failingClock = ClockFailureInjector(wrapping: TestClock())
        failingClock.setFailureMode(.always(URLError(.timedOut)))
        let coordinator = WebSocketReconnectCoordinator(
            configuration: WebSocketConfiguration(
                reconnectDelay: 0.01,
                reconnectJitterRatio: 0,
                maxReconnectAttempts: 5
            ),
            runtimeRegistry: registry,
            clock: failingClock,
            eventHub: eventHub
        )
        let task = WebSocketTask(url: URL(string: "wss://example.invalid/event")!)
        await task.restoreStateForTesting(.disconnected)
        _ = await task.incrementAttemptedReconnectCount()

        let stream = await eventHub.stream(for: task.id)

        await coordinator.attemptReconnect(task: task) { _ in
            Issue.record("startConnection should not fire when the clock fails")
        }

        var iterator = stream.makeAsyncIterator()
        let observed = await iterator.next()
        if case .error(.reconnectSleepFailed(let underlying)) = observed {
            // Verify the URLError context survived the typed wrapping so
            // observers can read the underlying clock/sleep failure instead
            // of guessing from a generic `.unknown`.
            #expect(underlying.domain == NSURLErrorDomain)
            #expect(underlying.code == URLError.timedOut.rawValue)
        } else {
            Issue.record(
                "expected .error(.reconnectSleepFailed), got \(String(describing: observed))"
            )
        }
        await registry.cancelReconnectTask(for: task.id)
    }
}
