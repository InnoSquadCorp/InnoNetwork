import Foundation

/// Protocol abstraction over `URLSessionWebSocketTask` used internally by the
/// WebSocket runtime. The production conformance is `URLSessionWebSocketTask`
/// itself; tests can inject a stub implementation.
package protocol WebSocketURLTask: AnyObject, Sendable {
    var taskIdentifier: Int { get }
    var maximumMessageSize: Int { get set }
    /// The close code of the close frame that ended the connection, or
    /// `.invalid` while no close frame has ended it. Foundation records the
    /// peer's code before it fails the operations that were pending when the
    /// frame arrived, and the local code once a close this side started has
    /// completed. A connection that ends without a close frame (a reset, a
    /// FIN, an oversized message, a plain `cancel()`) keeps `.invalid`.
    var closeCode: URLSessionWebSocketTask.CloseCode { get }
    /// The reason bytes that came with ``closeCode``.
    var closeReason: Data? { get }
    func resume()
    func send(_ message: URLSessionWebSocketTask.Message) async throws
    func receive() async throws -> URLSessionWebSocketTask.Message
    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void)
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
    func cancel()
}


/// Protocol abstraction over `URLSession` for WebSocket task creation.
/// The production conformance is `URLSession`; tests can inject a stub.
///
/// **Invalidation contract.** `WebSocketManager.shutdown()` blocks on an
/// invalidation barrier that is completed only by the session's
/// `didBecomeInvalidWithError` delegate callback. A conforming session MUST
/// deliver that callback (exactly once) after `finishTasksAndInvalidate()`
/// or `invalidateAndCancel()` — real `URLSession` always does; a custom or
/// stub conformance that never fires it will hang `shutdown()` and every
/// caller awaiting it, by design (teardown must not proceed while Foundation
/// may still deliver events).
package protocol WebSocketURLSession: AnyObject, Sendable {
    func makeWebSocketTask(with request: URLRequest) -> any WebSocketURLTask
    func finishTasksAndInvalidate()
    func invalidateAndCancel()
}


extension URLSessionWebSocketTask: WebSocketURLTask {}


extension URLSession: WebSocketURLSession {
    package func makeWebSocketTask(with request: URLRequest) -> any WebSocketURLTask {
        let task: URLSessionWebSocketTask = self.webSocketTask(with: request)
        return task
    }
}
