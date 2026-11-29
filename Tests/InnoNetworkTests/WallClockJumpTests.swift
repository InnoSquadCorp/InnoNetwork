import Foundation
import InnoNetworkTestSupport
import Testing
import os

@testable import InnoNetwork

/// Interval policies must measure elapsed time on the monotonic clock. These
/// tests move the wall clock independently of monotonic time to prove that a
/// clock correction neither stalls the rate limiter nor stretches the refresh
/// failure cooldown.
@Suite("Wall-clock jumps")
struct WallClockJumpTests {

    // MARK: - Fixed-window rate limiter

    @Test("A backward wall-clock jump does not stall the fixed-window limiter")
    func fixedWindowIgnoresBackwardWallClockJump() async throws {
        let clock = SkewedWallClock()
        let limiter = FixedWindowRequestLimiter(maximumRequests: 1, interval: .seconds(10), clock: clock)
        try await limiter.acquire()

        clock.jumpWallClock(bySeconds: -3_600)
        let waiting = Task { try await limiter.acquire() }
        #expect(await clock.base.waitForEnqueuedCount(atLeast: 1, timeout: 5))
        clock.base.advance(by: .seconds(10))

        enum Outcome: Sendable { case admitted, sleptAgain, timedOut }
        let outcome = await withTaskGroup(of: Outcome.self) { group in
            group.addTask {
                do {
                    try await waiting.value
                    return .admitted
                } catch {
                    return .timedOut
                }
            }
            group.addTask {
                await clock.base.waitForEnqueuedCount(atLeast: 2, timeout: 5) ? .sleptAgain : .timedOut
            }
            let first = await group.next() ?? .timedOut
            waiting.cancel()
            group.cancelAll()
            return first
        }
        #expect(outcome == .admitted)
    }

    // MARK: - Refresh failure cooldown

    @Test("A backward wall-clock jump does not lengthen the refresh cooldown")
    func refreshCooldownIgnoresBackwardWallClockJump() async throws {
        let script = RefreshScript()
        let clock = SkewedWallClock()
        let coordinator = try Self.coordinator(script: script, clock: clock)
        let request = Self.request

        await #expect(throws: RefreshDenied.self) {
            _ = try await coordinator.refreshAndApply(to: request)
        }
        #expect(await script.calls == 1)

        clock.jumpWallClock(bySeconds: -3_600)
        clock.base.advance(by: .seconds(6))

        await #expect(throws: RefreshDenied.self) {
            _ = try await coordinator.refreshAndApply(to: request)
        }
        #expect(await script.calls == 2)
    }

    @Test("A caller at the end of the cooldown starts one tracked refresh")
    func callerAtCooldownBoundaryStartsOneTrackedRefresh() async throws {
        let script = RefreshScript()
        let clock = SkewedWallClock()
        let coordinator = try Self.coordinator(script: script, clock: clock)
        let request = Self.request

        // The first failure opens a 5 s cooldown.
        await #expect(throws: RefreshDenied.self) {
            _ = try await coordinator.refreshAndApply(to: request)
        }
        #expect(await script.calls == 1)

        // This caller reads the clock 1 ms before the cooldown ends; time
        // reaches the end immediately after that read. One reading decides,
        // so the caller still sees the cooldown and must not start an
        // untracked refresh.
        await script.setMode(.succeed)
        clock.base.advanceWithoutResuming(by: .seconds(5) - .milliseconds(1))
        clock.stepOnNextRead(by: .milliseconds(1))
        await #expect(throws: RefreshDenied.self) {
            _ = try await coordinator.refreshAndApply(to: request)
        }
        #expect(await script.calls == 1)

        // Two callers now arrive exactly when the cooldown has ended: one
        // starts the refresh and the other joins it.
        await script.setMode(.gatedSuccess)
        let first = Task {
            try await coordinator.recoverAfterAuthenticationFailure(request: request, observedGeneration: 0)
        }
        let second = Task {
            try await coordinator.recoverAfterAuthenticationFailure(request: request, observedGeneration: 0)
        }
        #expect(await script.waitForGatedCalls(atLeast: 1))
        await script.openGate()
        let firstApplied = try await first.value
        let secondApplied = try await second.value
        #expect(firstApplied.request.value(forHTTPHeaderField: "Authorization") == "Bearer fresh")
        #expect(secondApplied.request.value(forHTTPHeaderField: "Authorization") == "Bearer fresh")
        #expect(firstApplied.generation == 1)
        #expect(secondApplied.generation == 1)
        #expect(await script.calls == 2)

        // Success reset the failure count: the next failure opens the base
        // 5 s cooldown again rather than the doubled 10 s one.
        await script.setMode(.fail)
        await #expect(throws: RefreshDenied.self) {
            _ = try await coordinator.refreshAndApply(to: request)
        }
        #expect(await script.calls == 3)
        clock.base.advance(by: .seconds(5))
        await #expect(throws: RefreshDenied.self) {
            _ = try await coordinator.refreshAndApply(to: request)
        }
        #expect(await script.calls == 4)
    }

    // MARK: - Helpers

    private static let request = URLRequest(url: URL(string: "https://api.example.com/users/1")!)

    private static func coordinator(
        script: RefreshScript,
        clock: SkewedWallClock
    ) throws -> RefreshTokenCoordinator {
        let configuration = NetworkConfiguration(
            baseURL: URL(string: "https://api.example.com")!,
            refreshTokenPolicy: RefreshTokenPolicy(
                failureCooldown: .exponentialBackoff(base: 5, max: 60),
                currentToken: { await script.currentToken },
                refreshToken: { try await script.refresh() }
            )
        )
        let runtime = RequestExecutionRuntime(
            configuration: configuration,
            inFlight: InFlightRegistry(),
            clock: clock
        )
        return try #require(runtime.refreshCoordinator)
    }
}

private struct RefreshDenied: Error, Sendable {}

private actor RefreshScript {
    enum Mode: Sendable {
        case fail
        case succeed
        case gatedSuccess
    }

    private(set) var calls = 0
    private(set) var currentToken: String? = "old"
    private var mode: Mode = .fail
    private var gateOpen = false
    private var gateWaiters: [CheckedContinuation<Void, Never>] = []
    private var gatedCalls = 0

    func setMode(_ mode: Mode) {
        self.mode = mode
    }

    func refresh() async throws -> String {
        calls += 1
        switch mode {
        case .fail:
            throw RefreshDenied()
        case .succeed:
            break
        case .gatedSuccess:
            gatedCalls += 1
            if !gateOpen {
                await withCheckedContinuation { gateWaiters.append($0) }
            }
        }
        currentToken = "fresh"
        return "fresh"
    }

    func openGate() {
        gateOpen = true
        let waiters = gateWaiters
        gateWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    func waitForGatedCalls(atLeast target: Int) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while gatedCalls < target {
            guard ContinuousClock.now < deadline else { return false }
            await Task.yield()
        }
        return true
    }
}

/// Virtual clock whose wall time can jump independently of monotonic time.
///
/// Monotonic time and sleeps come from ``TestClock``. `now()` adds a wall
/// offset that ``jumpWallClock(bySeconds:)`` moves without touching monotonic
/// time. ``stepOnNextRead(by:)`` advances time right after the next clock
/// read, so a test can place one reading just before a deadline and every
/// later reading at it.
private final class SkewedWallClock: InnoNetworkClock, Sendable {
    private struct State: Sendable {
        var wallOffset: TimeInterval = 0
        var pendingStep: Duration?
    }

    let base = TestClock(epoch: Date(timeIntervalSince1970: 1_700_000_000))
    private let state = OSAllocatedUnfairLock(initialState: State())

    func jumpWallClock(bySeconds seconds: TimeInterval) {
        state.withLock { $0.wallOffset += seconds }
    }

    func stepOnNextRead(by duration: Duration) {
        state.withLock { $0.pendingStep = duration }
    }

    func sleep(for duration: Duration) async throws {
        try await base.sleep(for: duration)
    }

    func now() -> Date {
        let offset = state.withLock { $0.wallOffset }
        let value = base.now().addingTimeInterval(offset)
        consumePendingStep()
        return value
    }

    func monotonicNow() -> Duration {
        let value = base.monotonicNow()
        consumePendingStep()
        return value
    }

    private func consumePendingStep() {
        let step = state.withLock { state -> Duration? in
            defer { state.pendingStep = nil }
            return state.pendingStep
        }
        if let step {
            base.advanceWithoutResuming(by: step)
        }
    }
}
