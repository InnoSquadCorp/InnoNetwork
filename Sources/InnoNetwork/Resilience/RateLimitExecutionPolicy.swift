import Foundation

/// Experimental fixed-window request-rate limiter for transport attempts.
///
/// The policy limits admission into the remainder of the execution-policy
/// chain. Each retry is an independent transport attempt and therefore consumes
/// capacity. Copies share one limiter, so reuse a policy across clients when
/// they should share a budget.
///
/// This is a client-side pacing control, not a substitute for honoring server
/// `Retry-After` responses through ``RetryPolicy``.
public struct RateLimitExecutionPolicy: RequestExecutionPolicy {
    public let maximumRequests: Int
    public let interval: Duration
    package let limiter: FixedWindowRequestLimiter

    /// Creates a fixed-window limiter. The request count is clamped to one and
    /// non-positive intervals are clamped to one millisecond.
    public init(maximumRequests: Int, per interval: Duration) {
        let normalizedMaximum = max(1, maximumRequests)
        let normalizedInterval = interval > .zero ? interval : .milliseconds(1)
        self.maximumRequests = normalizedMaximum
        self.interval = normalizedInterval
        self.limiter = FixedWindowRequestLimiter(
            maximumRequests: normalizedMaximum,
            interval: normalizedInterval
        )
    }

    public func execute(
        input: RequestExecutionInput,
        context: RequestExecutionContext,
        next: RequestExecutionNext
    ) async throws -> Response {
        NetworkOperationDeadlineContext.mark(.policyAdmission)
        try await limiter.acquire()
        return try await next.execute()
    }
}

package actor FixedWindowRequestLimiter {
    package let maximumRequests: Int
    package let interval: Duration

    private let clock: any InnoNetworkClock
    /// Start of the current window on the clock's monotonic timeline. A
    /// wall-clock correction must neither stall nor refill the window, so the
    /// limiter never compares `Date` values.
    private var windowStart: Duration?
    private var admissions = 0

    package init(
        maximumRequests: Int,
        interval: Duration,
        clock: any InnoNetworkClock = SystemClock()
    ) {
        self.maximumRequests = maximumRequests
        self.interval = interval
        self.clock = clock
    }

    package func acquire() async throws {
        while true {
            try Task.checkCancellation()
            let now = clock.monotonicNow()
            if let windowStart {
                if now - windowStart >= interval {
                    self.windowStart = now
                    admissions = 0
                }
            } else {
                windowStart = now
            }

            if admissions < maximumRequests {
                admissions += 1
                return
            }

            guard let windowStart else { continue }
            let elapsed = max(.zero, now - windowStart)
            let remaining = max(.zero, interval - elapsed)
            // Recheck the window after every slice; a timer slice ending is
            // not permission to admit another request.
            try await clock.sleep(for: min(SchedulingTime.maximumSleepSlice, remaining))
        }
    }
}
