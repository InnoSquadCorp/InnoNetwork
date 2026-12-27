# Operation lifetime, auth and retry

Call `client.start(_:)` when the caller needs a handle before completion, bounded
lifecycle events, cancellation, or an end-to-end deadline. Every `NetworkClient`
and `EncodedRequestClient` has it, for JSON and encoded endpoints;
`startUpload(_:)` returns the same handle for multipart uploads. Await
`operation.value()`, which throws the same `NetworkError` as `request(_:)`.

Forwarding helpers extend the client protocol they need: `NetworkClient` for JSON
endpoints, `EncodedRequestClient` for binary-only code. Do not impose Codable on
an encoded output just to fit a JSON helper.

- `operation.cancel()` cancels the operation. Cancelling a task currently
  awaiting `value()` forwards cancellation too. Merely dropping the handle is
  not the explicit lifecycle contract.
- `NetworkOperationDeadline(after:)` is one monotonic budget across preparation,
  auth, cache, admission, retries, transport and decoding. Nonpositive duration
  expires immediately. This differs from a per-attempt URLSession timeout.
- `error.summary` is a `NetworkErrorSummary`: `category`, `code`, `statusCode`,
  `recovery`, and `deadlineStage`, without bodies, headers, or URLs. It never
  recommends a replay, because it does not know the request.
  `await operation.failureSummary()` knows the method, authentication, and replay
  safety, so it can recommend `.retry`, `.waitForConnectivity`, or
  `.reauthenticate`. The recovery value is advice for bounded application policy,
  not permission for an endless retry loop or automatic reauthentication replay.
- Each access to `operation.events` returns its own stream and replays the start
  and terminal events. Read the result from `value()`, not from events.
- `client.cancelAll(matching:)` scopes cancellation by tag. `shutdown()` ends
  that client permanently; later requests fail with cancellation. Injected real
  URLSessions remain caller-owned. Keep client/operation ownership explicit.

## Authentication and replay

Every endpoint declares `.anonymous`, `.optional`, or `.required`.
Required auth must be configured through the intended auth/refresh policy;
do not repair auth failures by weakening the endpoint or hardcoding tokens.
Use exact-version auth documentation when configuring realm and refresh scope.
A `.required` request without a refresh policy fails as `.configuration` before
transport. A refresh that shows the session cannot be renewed throws
`.authentication(.refreshFailed)`; a transient refresh failure, such as a timeout,
keeps its own case.

The built-in retry policy defaults to GET/HEAD/OPTIONS/TRACE. Local policy
rejections (`.policyRejected`), authentication failures, and permanent server
statuses such as `501` are not retried. Other methods
need the supported idempotency-key contract. Keep both attempt and total retry
budgets finite. A stable application-owned key across **manual operation
restarts** is distinct from a key generated for one operation; declaring
`.stableIdempotencyKey` only changes recovery advice and does not manufacture
that key or override the retry engine.

Do not log authorization/cookies, full URLs containing identifiers, bodies,
tokens, or arbitrary underlying errors. Use the released redacted event and
error surfaces. External auth, live TLS/pinning, streaming reconnection and
device background lifecycles need separate integration tests.

Sources:
[starting operations](https://github.com/InnoSquadCorp/InnoNetwork/blob/3b7418fdde13320318568f55f39c7c09133722ff/Sources/InnoNetwork/Operation/NetworkClient%2BOperation.swift),
[operation handle](https://github.com/InnoSquadCorp/InnoNetwork/blob/3b7418fdde13320318568f55f39c7c09133722ff/Sources/InnoNetwork/Operation/NetworkOperation.swift),
[error summary and replay policy](https://github.com/InnoSquadCorp/InnoNetwork/blob/3b7418fdde13320318568f55f39c7c09133722ff/Sources/InnoNetwork/Operation/NetworkErrorSummary.swift),
[auth guide](https://github.com/InnoSquadCorp/InnoNetwork/blob/3b7418fdde13320318568f55f39c7c09133722ff/Sources/InnoNetwork/InnoNetwork.docc/Articles/AuthRefresh.md).
