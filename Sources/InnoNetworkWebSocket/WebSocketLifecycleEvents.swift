import Foundation
import InnoNetwork

// Split out of `WebSocketLifecycleReducer.swift` so the reducer's input
// and output value types — `WebSocketLifecycleEvent`,
// `WebSocketLifecycleDecisionContext`, `WebSocketLifecycleEffect`,
// `WebSocketLifecycleTransition`, and `WebSocketStateTransitionResult`
// — live alongside the state model. All types stay `package`.

package enum WebSocketLifecycleEvent: Sendable, Equatable {
    case connect
    case didOpen(generation: Int, protocolName: String?)
    case manualDisconnect(closeCode: WebSocketCloseCode, error: WebSocketError?)
    case didClose(
        generation: Int,
        closeCode: WebSocketCloseCode,
        disposition: WebSocketCloseDisposition,
        error: WebSocketError?
    )
    case failure(generation: Int?, disposition: WebSocketCloseDisposition, error: WebSocketError)
    /// Terminal manager-owned teardown. Unlike an ordinary transport failure,
    /// this event also overrides an in-progress manual close.
    case managerShutdown(error: WebSocketError)
    case closeTimeout(closeCode: WebSocketCloseCode, error: WebSocketError)
    case reconnectTimerFired
    case reconnectWindowExpired
    case reset
}

package struct WebSocketLifecycleDecisionContext: Sendable, Equatable {
    package let reconnectAction: WebSocketReconnectAction?
    package let attempt: Int?

    package init(
        reconnectAction: WebSocketReconnectAction? = nil,
        attempt: Int? = nil
    ) {
        self.reconnectAction = reconnectAction
        self.attempt = attempt
    }
}

package enum WebSocketLifecycleEffect: Sendable, Equatable {
    case startConnection(generation: Int)
    case startHeartbeat
    /// Starts the connection's single receive loop. Emitted only when the
    /// generation-checked open is admitted, so nothing reads the transport
    /// during the handshake: the session completion (with its HTTP status)
    /// is the only handshake failure signal, and no message can be read
    /// before the task is `.connected`. Foundation buffers frames that
    /// arrive before the first `receive()`.
    case startReceiveLoop
    case cancelHeartbeat
    case cancelReconnect
    case cancelMessageListener
    case cleanupRuntime
    case scheduleCloseTimeout(closeCode: WebSocketCloseCode)
    case cancelCloseTimeout
    case publishConnected(protocolName: String?)
    case publishDisconnected(error: WebSocketError?)
    case publishError(WebSocketError)
    case publishTerminalError(WebSocketError)
    case scheduleReconnect
    case finishTerminal(generation: Int)
    case ignoreStaleCallback
}

package struct WebSocketLifecycleTransition: Sendable, Equatable {
    package let state: WebSocketLifecycleState
    package let effects: [WebSocketLifecycleEffect]

    package var isIgnoredCallback: Bool {
        effects == [.ignoreStaleCallback]
    }

    package init(
        state: WebSocketLifecycleState,
        effects: [WebSocketLifecycleEffect]
    ) {
        self.state = state
        self.effects = effects
    }
}

package enum WebSocketStateTransitionResult: Sendable, Equatable {
    case applied(previous: WebSocketState, next: WebSocketState)
    case rejected(previous: WebSocketState, next: WebSocketState)
}
