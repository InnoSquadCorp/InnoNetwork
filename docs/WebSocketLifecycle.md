# WebSocket Lifecycle

`WebSocketManager` exposes a typed state machine that mirrors the underlying
`URLSessionWebSocketTask` plus the library's reconnect bookkeeping. Internally,
the lifecycle is driven by a package-scoped reducer that stores connection
generation, reconnect attempt, manual-disconnect, close-code, disposition, and
error payloads together. Public `WebSocketState` remains the stable projection.
This page documents the allowed transitions, the invariants enforced across
reconnect, and the corner cases that informed the current contract.

## State machine

```mermaid
stateDiagram-v2
    [*] --> idle

    idle --> connecting : connect(_:)
    connecting --> connected : URLSession didOpenWithProtocol
    connecting --> failed : handshake error (terminal)
    connecting --> disconnected : peer close before open
    connecting --> disconnecting : disconnect(_:closeCode:)

    connected --> disconnecting : disconnect(_:closeCode:)
    connected --> reconnecting : peer close (retryable)
    connected --> failed : transport failure (terminal)
    connected --> disconnected : peer close (manual / terminal)

    reconnecting --> connecting : backoff elapsed, attempt
    reconnecting --> connected : reattach succeeded mid-attempt
    reconnecting --> failed : maxReconnectAttempts exhausted
    reconnecting --> disconnected : disconnect(_:closeCode:)

    disconnecting --> disconnected : URLSession reports the close, or the close timeout fires
```

`isTerminal` is `true` only for `disconnected` and `failed`. Every other state is observable
as a "moving" state from the manager's perspective.

Terminal states have no outgoing transition on the same logical task.
``WebSocketManager/retry(_:)`` is a relationship between two tasks: it retires
an eligible terminal source and returns a result containing a fresh task with a
new `id` plus a bounded stream registered before transport resume. It does
not reset or reconnect the source state machine.

The public contract exposes the current `WebSocketState` projection and its
`isTerminal` classification. The transition table is manager-owned rather than
an application API: production state mutation goes through
[`WebSocketLifecycleReducer.swift`](../Sources/InnoNetworkWebSocket/WebSocketLifecycleReducer.swift),
which returns the next internal lifecycle state plus ordered effects such as
runtime cleanup, event publication, reconnect scheduling, and terminal finish.
Test-only state injection is separated from production mutation via
`restoreStateForTesting(_:)`.

## Reconnect classification

Whether a close or a failure moves the task to `reconnecting`, `disconnected` or
`failed` is decided by
[`WebSocketCloseDisposition`](../Sources/InnoNetworkWebSocket/WebSocketCloseDisposition.swift).
A close frame from the peer whose code is not retryable ends the task
`disconnected`, whatever that code; the disposition tells a normal closure from
a protocol or application failure. A disposition that reconnects ends the task
`failed` instead once the reconnect budget (`maxReconnectAttempts` or
`reconnectMaxTotalDuration`) is used up. The mapping is:

| Disposition | Trigger | Next state |
|-------------|---------|------------|
| `.manual` | Caller invoked `disconnect(_:closeCode:)` | `disconnected` |
| `.handshakeTimeout` | Caller invoked `disconnect(_:closeCode:)` and the manager did not process `URLSession`'s report of the close within `closeHandshakeTimeout` | `disconnected` |
| `.peerNormal` | RFC 6455 `1000` (normal closure) | `disconnected` |
| `.peerRetryable` | `1001`, `1005`, `1006`, `1011`, `1012`, `1013`, `1014`, `1015` | `reconnecting` |
| `.peerProtocolFailure` | `1002`, `1003`, `1007`, `1008`, `1009`, `1010` (protocol/policy) | `disconnected` |
| `.peerApplicationFailure` | custom application close codes (`3000`-`4999`) | `disconnected` |
| `.handshakeServerUnavailable` | HTTP `429` or a `5xx` other than `501`, `505`, `506`, `508`, `510`, `511` on upgrade | `reconnecting` |
| `.handshakeUnauthorized` | HTTP `401` specifically | `failed` (caller should refresh auth before reconnecting manually) |
| `.handshakeForbidden` | HTTP `403` specifically | `failed` (caller should refresh authorization before reconnecting manually) |
| `.handshakeTerminalHTTP` | non-auth terminal HTTP `4xx`, a permanent `5xx` (`501`, `505`, `506`, `508`, `510`, `511`), or a `2xx`/`3xx` that does not upgrade | `failed` |
| `.handshakeTerminalNetwork` | a network error a reconnect cannot cure: untrusted server certificate, refused client certificate or credential, malformed or unsupported URL, App Transport Security block, redirect loop | `failed` |
| `.transportFailure` | NSURLError transient (timeout, DNS, network lost) | `reconnecting` |

Custom close codes (3000-4999) default to **terminal application failures**. If
your app treats one as retryable, observe ``WebSocketTask/closeDisposition`` and
drive an explicit reconnect from your own policy.

### One close frame, several callbacks

Foundation reports a peer's close frame on more than one route and does not
order them: `urlSession(_:webSocketTask:didCloseWith:reason:)` on the delegate
queue, and the failure of the `receive()` the manager keeps open. A ping that
was pending when the frame arrived usually never completes, because Foundation
drops its handler, but its pong timeout can fire before the close is handled,
and Foundation occasionally fails it. The manager ends the connection on
whichever it handles first; the others are then stale.

So an operation's failure is not taken at face value. Before the manager
classifies one as `.transportFailure`, or publishes a failed ping as an error —
a heartbeat ping as a missed pong (`.error(.pingTimeout)`), a `ping(_:)` as its
paired `.error(_:)` — it reads `URLSessionWebSocketTask.closeCode`. Foundation
records the close frame there before it fails those operations, and leaves
`.invalid` for a connection that ended without one: a reset, an end of stream,
an oversized message, a plain cancellation. A recorded code is handled as the
close it is, with the disposition and state that `didCloseWith` gives it, so a
normal closure or a policy violation never turns into a reconnect because its
callbacks arrived in the other order. While the task is `disconnecting`, it
completes the manual close. A `ping(_:)` that fails this way throws
`WebSocketError.disconnected(nil)`.

Since a pending ping may never complete, nothing waits for it once its
connection is over. The receive loop ends a pending `ping(_:)` with
`WebSocketError.disconnected(nil)` as soon as it sees the connection fail, and
refuses later ones on it, without waiting for the manager to handle that
failure: a manager callback such as `onConnected` can be awaiting the ping
while the manager's delegate events wait for that callback. Tearing a
connection's runtime down — on a close, a failure, a disconnect or a
reconnect — ends the rest the same way, and `shutdown()` ends any left with the
manager's shutdown error before it waits for anything. Once shutdown has begun,
a pending `ping(_:)` throws that shutdown error even when the session's
invalidation failed its connection and ended the ping first. None of these is
published as an `.error(_:)`: the lifecycle reports how the connection ended.

### What a disconnect waits for

`disconnect(_:closeCode:)` on an open socket moves the task to `disconnecting`
and calls `URLSessionWebSocketTask.cancel(with:reason:)`. Foundation then sends
a close frame, closes the connection and calls `didCloseWith` with the caller's
own code. It does not wait for the peer's close frame and does not report the
code in it. The task therefore ends `disconnected` with `.manual(closeCode)`,
usually within milliseconds, whatever the peer does.

`closeHandshakeTimeout` bounds only the time until the manager has processed
`didCloseWith`. When it runs out first, the manager cancels the connection and
ends the task `disconnected` with `.handshakeTimeout(closeCode)`. The callback
can be missing, or it can still be waiting behind other events of the same
manager, for example while a callback handler runs.

The close frame is best effort. Foundation closes the connection right after it
has queued the frame, without waiting for the frame to be written, and the
network stack orders that work by priority. The manager therefore calls
`cancel(with:reason:)` at user-initiated QoS, whatever the priority of the task
that called `disconnect`, so that the close does not overtake the frame. The
peer can still miss it, for example when the network is gone, or when the peer
is sending at that moment and stops at its own write error before it reads the
frame. It then sees an abnormal closure (`1006`). `.manual(closeCode)` does not
show whether the peer received the frame. If the peer must learn why the
connection ends, send the reason as an application message and wait for the
answer before you disconnect, or let the peer close the connection.

## Auto-reconnect invariants

These invariants prevent `_autoReconnectEnabled` from racing against
`disconnect(_:closeCode:)`:

1. **Manual disconnect always wins.** If the caller invokes `disconnect` while
   `reconnecting`, the manager cancels the in-flight reconnect timer and transitions
   directly to `disconnected`. No further attempts are scheduled.
2. **Disconnect during `connecting` is honored.** A manual disconnect during the
   handshake cancels the `URLSessionWebSocketTask` and transitions through
   `disconnecting → disconnected`. The handshake error, if any, is suppressed because the
   caller's intent is to terminate.
3. **`maxReconnectAttempts` is a hard cap.** The cap is checked in
   `WebSocketReconnectCoordinator.reconnectAction(_:_:)` *before* state mutation. Even if
   the count overshoots due to multiple coordinator entries, the internal coordinator
   decision stays at `.exceeded` once the cap is reached. Observers receive one
   authoritative `.error(.maxReconnectAttemptsExceeded)` or
   `.error(.reconnectWindowExceeded)` terminal event, without a preceding synthetic
   `.disconnected` event. (See `WebSocketTask` counter docs in
   [`WebSocketTask.swift`](../Sources/InnoNetworkWebSocket/WebSocketTask.swift) for why
   the internal counter may overshoot.)
   A connection that opens clears the attempt counter and the reconnect window, but
   only a connection that stays open for `WebSocketReconnectPack`'s
   `stabilityInterval` (default 10 seconds) keeps them cleared. If it drops sooner,
   the earlier count and window continue, so a server that accepts every connection
   and closes it at once runs into the cap instead of being retried forever. A
   `stabilityInterval` of `0` restores the reset-on-every-open rule.
4. **Stale callbacks cannot advance generation.** Delegate callback identifiers
   are registered with the connection generation that created the underlying
   `URLSessionWebSocketTask`. Delayed `didOpen`, close, or error callbacks
   whose generation no longer matches are reduced to `ignoreStaleCallback`;
   they do not cancel the close-timeout task, publish a state event, advance
   the current generation, or consume reconnect-attempt budget.
5. **Reconnect attempts use a fresh `URLSessionWebSocketTask`.** Each attempt rebuilds the
   request with the latest interceptors and cookies. Server-issued auth tokens or permissions
   that expired between attempts will surface as a fresh `handshakeUnauthorized` or
   `handshakeForbidden` and stop the loop.

## Terminal cleanup ownership

Terminal cleanup is reducer-driven and ordered. During manager shutdown, the
delegate event that already passed admission drains first; buffered events
that had not passed admission are rejected. For each terminal task, the owner
then performs this sequence:

1. cancel or detach runtime URL tasks, timers, and loops;
2. close event-consumer registration for the task and wait for registrations
   that are already in flight;
3. snapshot the matching manager callbacks and publish the final terminal
   event;
4. wait for that event to be enqueued, close the task event partition, and
   remove the task from the runtime registry;
5. release the task lifecycle gate; and
6. invoke the snapshotted manager callbacks.

An external ``WebSocketManager/shutdown()`` call waits for already-admitted
manager callbacks to return. Task listeners and `AsyncStream` consumers retain
their asynchronous delivery policy, so their already-enqueued terminal event
may be handled after shutdown returns. A reentrant shutdown call from a
manager callback starts teardown and returns so it does not await its own
worker; a later external shutdown call waits for the complete boundary.

The final WebSocket terminal outcome has a stronger saturation guarantee than
ordinary events. It is forced into the task partition and every consumer queue
present in the publication snapshot, including queues configured with
`.dropNewest`; when necessary, the oldest queued event is displaced. The wait
is for enqueue, not handler execution. Any earlier notification in the same
terminal burst and all nonterminal events retain the configured overflow
policy.

Stale callbacks may be ignored after generation/state checks, but they must not
partially cancel close-handshake or reconnect runtime state that is still owned
by the terminal path. Once a task is already `disconnected` or `failed`, late
close/error callbacks are also reduced to `ignoreStaleCallback` and cannot
reschedule reconnect or consume reconnect-attempt budget.

### Observing a task that already finished

Until shutdown begins, every consumer that the owning manager admits sees a
task's terminal outcome exactly once, whether it was attached before the end
or subscribes afterwards. The reducer sets the terminal state before the
terminal publication, and step 2 above lets every registration that is
already in flight join the partition before that publication. A consumer that
arrives later finds the terminal state and receives a replay instead of
joining the retiring partition:

- ``WebSocketManager/events(for:)`` returns a stream that yields the terminal
  outcome once and then finishes.
- A module-owned event listener receives the outcome once, asynchronously, and
  is never attached to the partition.

The replayed event is derived from the task's final state and error, so it
matches the live publication: `.error(error)` for `failed` and
`.disconnected(error)` for `disconnected`. Every terminal transition in the
reducer publishes exactly one such event, including the reconnect-exhausted
and manager-shutdown failures. Earlier nonterminal events, such as the
`.disconnected` that preceded a reconnect attempt, are not replayed. A replay
reaches only the consumer that asked for it, so a consumer that was attached
when the task ended never receives the outcome a second time.

This makes failures that finish a task inside
``WebSocketManager/connect(url:subprotocols:)`` observable after it returns:
a URL rejected by the admission policy, and `permessageDeflateEnabled` on the
URLSession transport. Both also reach ``WebSocketManager/setOnErrorHandler(_:)``
once, from the terminal transition. A replay never invokes the
`setOn...Handler` callbacks again.

A task owned by another manager is not replayed, and every observation call
made after ``WebSocketManager/shutdown()`` began returns a finished stream
without events, as before.

The detailed task owner/cancel table is in
[Task Ownership](TaskOwnership.md). The most important WebSocket-specific rule
is that a delayed `didOpen` received after manual `disconnect` must leave the
close-handshake timeout in place so `didClose` or the timeout finalizer can
complete `.disconnected` cleanup.

## Heartbeat and ping/pong

`WebSocketHeartbeatCoordinator` issues pings on the configured cadence. Each attempt:

1. Emits `WebSocketEvent.ping(attemptNumber:dispatchedAt:)` immediately before the send.
2. Awaits either a pong or the configured `pongTimeout`, whichever comes first.
3. On pong: attempts to publish `.pong(context)` before invoking the
   snapshotted manager handler. Read `context.roundTrip` for RTT measured
   against `dispatchedAt` using `ContinuousClock`.
4. On timeout or failure: below `maxMissedPongs` consecutive misses, publishes
   `.error(.pingTimeout)` and keeps the heartbeat going. The miss that reaches
   `maxMissedPongs` queues a heartbeat timeout delegate event instead, preserving FIFO
   ordering with Foundation open/close/error delegate callbacks; the manager then
   surfaces `WebSocketError.pingTimeout` and transitions to either `reconnecting` or
   `failed` per the reconnect policy. A ping on a connection whose close frame from
   the peer has arrived counts as no miss: it queues the same event, and the manager
   handles that close instead (see "One close frame, several callbacks").

A `pongTimeout` of `0` sets no limit: a ping waits for its pong until the pong
arrives or the connection ends. The heartbeat then never detects a peer that
stopped answering, and sends no further ping on that connection while it waits.

The `attemptNumber` is per-connection (1-indexed) and resets across reconnects so dashboards
can filter "this socket lost N consecutive pongs".

Pong publication uses the ordinary bounded overflow policy, so a listener may
not receive the event when its queue is saturated. The publication attempt
precedes manager-handler invocation, but delivery remains asynchronous; there
is no guarantee that a listener executes before or after that handler.

## Manual reconnect (escape hatch)

For debugging or auth-refresh flows, you can drive reconnect manually:

```swift
let manager = WebSocketManager(configuration: .safeDefaults())
let task = await manager.connect(url: socketURL)

// After `task` reaches a terminal state:
guard let retryResult = await manager.retry(task) else { return }
let replacement = retryResult.task

// This bounded stream was registered before the replacement transport resumed.
for await event in retryResult.events {
    print(event)
}
```

Explicit retry is one-shot for an eligible terminal source and is accepted only
by the source's owning manager. It returns `nil` for nonterminal,
already-claimed, foreign-manager, or post-shutdown tasks. If shutdown wins
after retry admission, the non-`nil` result's task can already be terminal with
the manager-shutdown connection error, which is observable on the returned
stream. The source task and its per-task
listeners remain terminal and are never retargeted; manager-level handlers
remain installed until manager shutdown.

## Related

- [`WebSocketState.swift`](../Sources/InnoNetworkWebSocket/WebSocketState.swift) — public state
  projection and package-owned transition invariant.
- [`WebSocketCloseDisposition.swift`](../Sources/InnoNetworkWebSocket/WebSocketCloseDisposition.swift) —
  close-code classification.
- [`WebSocketReconnectCoordinator.swift`](../Sources/InnoNetworkWebSocket/WebSocketReconnectCoordinator.swift) —
  backoff and attempt accounting.
- [`WebSocketLifecycleReducer.swift`](../Sources/InnoNetworkWebSocket/WebSocketLifecycleReducer.swift) —
  internal reducer state, events, effects, and transition table.
- [Task Ownership](TaskOwnership.md) — owner/cancel rules for reconnect timers,
  close-handshake timeouts, heartbeat loops, event delivery, and delegate bridges.
