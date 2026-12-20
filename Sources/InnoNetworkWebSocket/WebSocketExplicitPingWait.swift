import Foundation
import os

/// One pending ``WebSocketManager/ping(_:)`` that the runtime registry can end
/// from outside the ping.
///
/// Foundation does not complete a ping that is pending when the peer's close
/// frame ends the connection, not even when the session is invalidated. The
/// ping would wait for `pongTimeout`, and without end when that is `0`, while
/// `shutdown()` waits for it. The registry ends the wait when the connection's
/// runtime is torn down and when the manager shuts down, and `ping(_:)` then
/// throws the error the wait was ended with.
final class WebSocketExplicitPingWait: Sendable {
    private struct State: Sendable {
        var endingError: WebSocketError?
        var pingTask: Task<Void, any Error>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// The error the wait was ended with, or `nil` while it has not been ended.
    var endingError: WebSocketError? {
        state.withLock { $0.endingError }
    }

    /// Ends the wait with `error` and cancels its ping. Only the first call
    /// counts.
    func end(throwing error: WebSocketError) {
        let pingTask = state.withLock { state -> Task<Void, any Error>? in
            guard state.endingError == nil else { return nil }
            state.endingError = error
            return state.pingTask
        }
        pingTask?.cancel()
    }

    /// Attaches the task that sends the ping, and cancels it at once when the
    /// wait has already been ended.
    func attach(_ pingTask: Task<Void, any Error>) {
        let isEnded = state.withLock { state -> Bool in
            state.pingTask = pingTask
            return state.endingError != nil
        }
        if isEnded {
            pingTask.cancel()
        }
    }
}
