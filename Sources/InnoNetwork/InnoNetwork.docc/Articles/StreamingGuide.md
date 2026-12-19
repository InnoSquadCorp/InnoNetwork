# Bounded, resumable line streams

Keep response decoder state isolated and make replay an explicit server contract.

## Consume multipart with backpressure

Use `MultipartStreamingResponseDecoder.decode(_:contentType:receive:)` for large
multipart responses or slow consumers. It awaits each callback before parsing
another event or requesting the next input chunk; callback errors and cancellation
propagate. The upstream sequence and callback must cooperate with cancellation.
The original `decode(_:contentType:)` stream remains unbounded for compatibility.

```swift
import Foundation
import InnoNetwork

func consumeMultipart<Chunks: AsyncSequence & Sendable>(
    _ chunks: Chunks,
    receive: @Sendable (MultipartStreamingEvent) async throws -> Void
) async throws where Chunks.Element == Data {
    try await MultipartStreamingResponseDecoder().decode(
        chunks, contentType: "multipart/mixed; boundary=example", receive: receive
    )
}
```

The shared buffered/streaming parser preserves payload bytes across chunk splits,
accepts empty part headers and SP/HTAB delimiter padding, and discards epilogues.
Headers and delimiter padding are capped separately at 1 MiB; boundaries are
limited to 70 UTF-8 bytes. Incremental parsing uses 16 KiB slices plus bounded
lookahead. Caller-owned input chunks, retained events and buffered decode results
are outside the parser memory bound.

## Decode SSE per response

For stateful decoding, implement ``StreamingAPIDefinition/makeDecoder()``.
The executor calls it once for each accepted HTTP response, including resume
attempts. Allocate the decoder inside the factory, not in a shared endpoint
property. Existing stateless `decode(line:)` definitions need no migration.

```swift
struct Updates: StreamingAPIDefinition {
    var method: HTTPMethod { .get }
    var path: String { "/updates" }
    var sessionAuthentication: SessionAuthentication { .anonymous }
    var resumePolicy: StreamingResumePolicy {
        .serverSentEvents(maxAttempts: 3, retryDelay: 1)
    }

    func makeFrameDecoder() -> @Sendable (String) throws -> StreamingDecodedFrame<ServerSentEvent> {
        let decoder = ServerSentEventDecoder()
        return { try decoder.decodeFrame(line: $0, maximumEventBytes: 1024 * 1024) }
    }

    var timeoutPolicy: StreamingTimeoutPolicy {
        .init(firstResponse: .seconds(10), firstEvent: .seconds(15), idle: .seconds(30))
    }
}

for try await event in client.stream(Updates()) {
    // Apply or deduplicate the event according to the server's contract.
    print(event.data)
}
```

The byte cap covers retained UTF-8 data (including data-line separators) and
ID/event metadata. It is separate from the transport's per-line limit.
Overflow releases retained data and throws a redacted decoding failure;
catching it and continuing the same decoder does not bypass the limit.
Comments and unknown fields do not consume retained-event capacity. The
nonthrowing `decode(line:)` overload remains unbounded for compatibility.
`reset()` is for manual use between responses, not concurrent streams.

SSE parsing follows the data-event framing in the
[WHATWG interpretation rules](https://html.spec.whatwg.org/multipage/server-sent-events.html#event-stream-interpretation):
empty `data` fields produce empty payloads, repeated data fields preserve
significant newlines, metadata-only blocks produce no output, and IDs persist
until changed or cleared. A BOM is special only at the response start.
CR, LF, and CRLF delimit lines; an incomplete final event is not dispatched.

The control-aware decoder preserves metadata-only `id:` updates and resets,
and nonnegative `retry:` hints replace the endpoint fallback delay, up to 60
seconds or up to the fallback delay when that is longer.
The EventSource policy can reconnect after clean EOF as well as transient
disconnects. Attempts remain bounded and the optional total timeout never
resets across reconnects. IDs use a deliberately conservative printable-ASCII
subset. Resolve redirecting endpoints before enabling resume.

First-response, first-event, idle-byte, and total budgets are independent.
Only configured budgets run. The idle watchdog uses byte activity, so SSE
comments count as connection liveness without being emitted as application data.
It does not run while a backpressured delivery waits for your consumer to take
an event, because nothing is read from the network meanwhile; the idle window
restarts when the consumer takes it.
When resume is enabled, first-event and idle-byte expirations are transient
disconnects and may reconnect; first-response and total deadline expirations
remain terminal. Every reconnect still consumes the configured attempt budget
and the total deadline never resets. Activity or a decoded event observed at or
after its deadline cannot revive an expired watchdog, even when the timer task
has not yet resumed. EOF and metadata-only frames also recheck the absolute
total deadline before the stream can complete successfully.
The total budget starts before request authentication and adaptation and also
covers rate-limit waits, the dedicated stream-admission queue, response
interceptors, reconnect delay, and backpressured delivery. Stream admission is
acquired before URLSession opens the byte transport; a quota delay releases the
slot before waiting. Cancellation is checked between session and endpoint
request interceptors, token application, and request signers so a completed
callback cannot start the next callback after the caller has cancelled.

## Handshake authentication, circuit breaker, and retry

The handshake is the part of a stream before the server's response is
accepted, so no body byte has been delivered yet. It behaves like a buffered
request in three ways:

- **Session refresh.** A handshake rejected with a refreshable status (`401`
  by default) is replayed once with a refreshed token when the endpoint uses
  `.optional` or `.required` session authentication and the client has a
  ``RefreshTokenPolicy``. A second rejection surfaces
  ``NetworkError/statusCode(_:)``. A refresh that shows the session cannot be
  renewed surfaces ``NetworkError/authentication(_:)`` with
  ``NetworkAuthenticationFailure/refreshFailed(_:)``; a refresh that failed
  because of the network or a transient status of the refresh endpoint keeps
  that failure's case and follows the retry policy, as described in
  <doc:AuthRefresh>. Anonymous streams never refresh. A resumed stream can
  refresh again, because every accepted handshake clears the one-replay
  marker.
- **Circuit breaker.** When the client has a ``CircuitBreakerPolicy``, an open
  circuit rejects the stream before transport with
  ``NetworkError/policyRejected(_:)`` and
  ``NetworkPolicyRejection/circuitOpen(_:)``, and the handshake status or
  transport failure is recorded for the host. Bytes delivered after an
  accepted handshake are not recorded, because a long-lived stream normally
  ends by disconnecting.
- **Retry.** The configured ``RetryPolicy`` applies to a failed handshake,
  and to a failure before it, while the request is adapted, signed, or given
  its session token, because nothing has been sent yet. The stream's own
  first-response and total budgets are the exception: when one runs out, the
  stream ends with ``NetworkError/timeout(reason:underlying:)`` and the
  policy is not asked, even one that retries timeouts. A timeout that the
  transport reports on its own still goes to the policy.
  `waitsForNetworkChanges` defers a handshake retry only after a connectivity
  failure, as it does for buffered requests.

Response caching, request coalescing, and custom execution policies do not
apply to streams. A handshake that carries a credential header bypasses
`URLSession`'s own cache in the same way as a buffered request; see
<doc:CachingStrategies>. After the handshake, reconnecting is governed by the
endpoint's ``StreamingResumePolicy``, not by the retry policy.

## Resume a custom NDJSON protocol

For a server that accepts a custom reconnect header:

```swift
struct Changes: StreamingAPIDefinition {
    struct Output: Decodable, Sendable {
        let cursor: String
        let value: Int
    }
    var method: HTTPMethod { .get }
    var path: String { "/changes" }
    var sessionAuthentication: SessionAuthentication { .anonymous }
    var resumePolicy: StreamingResumePolicy {
        .cursor(header: "X-Resume-Cursor", maxAttempts: 3, retryDelay: 1)
    }
    func decode(line: String) throws -> Output? {
        guard !line.isEmpty else { return nil }
        return try JSONDecoder().decode(Output.self, from: Data(line.utf8))
    }
    func eventID(from output: Output) -> String? { output.cursor }
}
```

Header names are bounded ASCII HTTP tokens; reserved authentication, framing,
routing, cache, and trace fields are rejected before dispatch. Cursor values
must be at most 4,096 printable ASCII bytes. An empty cursor clears an initial
header; malformed/oversized cursors disable recovery for the entire attempt,
even if a later output supplies a valid cursor. Only a timeout or a
``NetworkError/reachability(_:_:_:)`` failure, including
``ReachabilityReason/cellularDataUnavailable``, counts as a transient
disconnect. Decoder failures, cancellation, TLS/trust failures, and arbitrary
errors never trigger mid-stream resume.

The default sequence is lossless and backpressured. Explicit lossy buffering
cannot be combined with either resume policy. `.unbounded` is permitted only
as an explicit memory-growth tradeoff. Neither mode is a durable processing
acknowledgement: applications still own cursor persistence, replay safety,
duplicate handling, and gap detection. A server may legitimately replay the
last delivered output; the library does not silently deduplicate it.
