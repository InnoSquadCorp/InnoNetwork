# Changelog

All notable changes to this project will be documented in this file.

The format is based on Keep a Changelog and the project follows Semantic
Versioning.

## [Unreleased]

Swift changes since 7.0.0 come first in each list. The other entries cover the
Android and Web 1.0.0 release candidates under `Platforms/`. They follow their
own version lines and are not part of a Swift release.

### Added

- Freeze the native package-root contract without moving SwiftPM sources;
  validate Android/Web metadata and consumer paths with negative controls,
  and document independent layout, tagging and publication boundaries.

- Add a real TanStack Query consumer for typed queries, cache/deduplication,
  cancellation and HTTP-error semantics, plus Android/React ecosystem guidance.

- Add Android 1.0.0 release-candidate modules over native OkHttp: bounded and
  streaming sessions, typed clients, optional kotlinx.serialization, and
  optional KSP endpoint generation intended to replace Retrofit execution
  without replacing OkHttp configuration.
- Add Web/React 1.0.0 release-candidate packaging over native Fetch with bounded
  buffering, caller-owned streaming, origin-scoped default headers, immutable
  buffered data, runtime JSON validation, and `AbortSignal` cancellation.
- Add independent Maven, npm tarball, TypeScript, React, and Chromium consumers;
  Android/Web public API baselines; KSP ABI and diagnostic gates; strict Gradle
  dependency/wrapper verification; lockfile-backed npm installs; artifact
  structure checks; CodeQL lanes; and dependency-update coverage.
- Document the transport-first, macro-first cross-platform contract while
  keeping the root Swift 6.1.1 package and its optional products aligned with
  current `main` rather than presenting Android/Web as full API mirrors.

### Fixed

- Request the WebSocket close at user-initiated priority when
  `disconnect(_:closeCode:)` or `disconnectAll(closeCode:)` runs below it.
  Foundation closes the connection without waiting for the close frame, and
  the close could overtake the frame, so the server saw an abnormal closure
  (`1006`) instead of the close code. The frame remains best effort.

- Decode Android typed responses on an injectable dispatcher, defaulting to
  `Dispatchers.Default`, rather than blocking the caller's main thread.
- Complete clean-runner Maven metadata verification from Maven Central without
  weakening strict dependency verification.
- Qualify Chromium's native no-store stream diagnostic only with independent
  controls and fully validated bodies; keep real truncation and unmatched
  failures blocking. Disable backup in the isolated Android test application.

- Settle Android callback read/close exceptions on the suspended caller, close
  buffered responses before delivery, and stop cancelled work before call creation
  or late-response buffering.
- Generate collision-safe Kotlin endpoints for default/keyword packages, preserve
  trailing slashes, diagnose inaccessible properties, and accept native body subtypes.
- Bound Fetch's decoded bytes, preserve bodyless HTTP semantics across browser
  engines, and return size failures without waiting indefinitely for cleanup.
- Preserve Web async decoder cancellation and reject late results; support Node-only
  declarations without DOM and ship complete source maps and embedded licenses.
- Verify minified Android consumers and React StrictMode/replacement behavior;
  check wrapper integrity before execution and freeze source identity in local
  Maven/npm release bundles.
- Reject literal and expanded-placeholder dot segments in generated Android
  endpoint paths so OkHttp URL normalization cannot move a generated request
  above its configured base path.

## [7.0.0] - 2026-12-26

[Published on 2026-12-26 UTC](https://github.com/InnoSquadCorp/InnoNetwork/releases/tag/7.0.0)
at 13:50:59Z. The annotated tag resolves to
`3b7418fdde13320318568f55f39c7c09133722ff`. The tagged copy of this
file shows the intended date, 2026-12-24.

### Added

- Start operation handles on the client itself:
  `start(_:replaySafety:deadline:)` on every `NetworkClient` and
  `EncodedRequestClient`, `startUpload(_:replaySafety:deadline:)` on every
  `UploadNetworkClient`, and `NetworkOperation.failureSummary()` for the
  contextual, payload-free `NetworkErrorSummary`.
- Add `NetworkError.policyRejected(_:)` and `NetworkError.authentication(_:)`
  with `NetworkPolicyRejection` and `NetworkAuthenticationFailure`, the
  `NetworkErrorCategory.policy` / `.authentication` buckets,
  `TimeoutReason.operationDeadline(_:)`, and error codes `4011`, `6001` and
  `6002`.
- Add `ReachabilityReason.cellularDataUnavailable`.
- Add `DownloadTransferPack(acceptableStatusCodes:)`,
  `DownloadError.unacceptableStatusCode(_:)` and `DownloadError.httpStatusCode`.
  The acceptable set must be a non-empty subset of `200...299`;
  `DownloadManager` throws `NetworkError.configuration(reason: .invalidRequest(_:))`
  for any other set.
- Add `WebSocketReconnectPack(stabilityInterval:)`.
- Add `WebSocketCloseDisposition.handshakeTerminalNetwork(_:)` for a handshake
  network error that a reconnect cannot cure.
- Add `ResumableUploadError.sessionExpired`. An adapter throws it from
  `probe` when the server no longer knows the session, and the engine uploads
  the file again in a new session within the same call, once.
- Make `HTTPHeaders` `Equatable`: equal values hold the same fields in the
  same order, with names spelled the same.
- Verify persistent-cache bodies against a recorded byte count and SHA-256
  digest, reported as `PersistentResponseCacheEvictionReason.bodyIntegrityMismatch`.

### Changed

The entries in this section and in Removed are breaking. See
`docs/Migration-7.0.0.md`.

- `NetworkOperation.value()` throws `NetworkError` instead of a second error
  type, and `NetworkOperationEvent.failed` carries a `NetworkErrorSummary`.
- Report a response over the body limit, an open circuit, a full rate-limit or
  admission queue and a non-HTTP response as `policyRejected`, and a session
  that cannot be renewed or a failed request credential as `authentication`,
  instead of `underlying`. `NetworkError.errorCode` returns their specific
  codes. A refresh that failed on the network, timed out or received a `408`,
  `429` or `5xx`, and a credential provider whose own transport failed
  transiently, keep that failure's own classification, and so does a transport
  failure a replay cannot cure that rejects no credential, such as an untrusted
  certificate. The proactive refresh of a request that has no token yet
  follows the same rule.
- Report `URLError.dataNotAllowed`, `.internationalRoamingOff` and
  `.callIsActive` as `reachability(.cellularDataUnavailable, …)` instead of
  `underlying`.
- Decide transience in one place for `isRetriableHint`, the built-in retry
  policy, the circuit breaker and the recovery recommendation. Policy
  rejections and authentication failures are no longer retried or counted.
  Neither is a `URLError` a replay cannot change (an App Transport Security
  block, a malformed or unsupported URL, a redirect loop, an untrusted
  certificate, a refused credential, a local file or size limit), except that
  a certificate failure still counts when the policy counts transport-security
  failures, and a device without a network path no longer counts toward any
  host's breaker. `501`, `505`, `506`, `508`, `510` and `511` are not
  transient either: they are not retried, the breaker treats them like a
  `4xx`, downloads fail at once with `unacceptableStatusCode(_:)`, and a
  refresh endpoint that answers one keeps `.statusCode`.
- `NetworkError.isUserVisible` is `false` for a request credential contract
  the integrating code got wrong.
- `waitsForNetworkChanges` defers a retry only after a connectivity failure,
  for buffered requests, streaming handshakes and downloads, which share one
  connectivity table. `URLError.cannotConnectToHost` is a connection timeout,
  not a connectivity failure.
- `NetworkConfiguration.advanced(...)` starts from the `safeDefaults`
  baseline (30-second timeout, protocol cache policy, 256-event buffers) and
  selects `.reloadIgnoringLocalCacheData` when a response cache policy or a
  session refresh policy is configured without an explicit transport cache
  policy.
- A request or stream handshake that reaches transport with a credential
  header (`Authorization`, `Proxy-Authorization`, `Cookie`, `X-API-Key`,
  `X-Auth-Token`, or a header in `CachePack(sensitiveHeaderNames:)`) never has
  its response stored in `URLSession`'s cache, and under the default
  `.useProtocolCachePolicy` does not read it either, with either preset. Only
  an explicitly cache-first policy opts out.
- A credential provider that cannot be reached no longer counts against the
  API host's circuit breaker, and a renewal that failed in transit, or was
  stopped by a local decision about the provider's transport, leaves the
  request's single renewal for a retry instead of asking to sign in.
- A transient session-refresh failure reaches the retry policy on every path,
  including the proactive refresh and streams, which retries it like any
  transient failure: only for a request that may be replayed and while retries
  remain. Its `statusCode` carries the refresh endpoint's response without the
  refresh request.
- Streaming handshakes replay once through the session refresh and take part
  in the circuit breaker, which judges a custom trust policy's rejection like
  any other transport-security failure.
- Downloads validate the HTTP status before staging the file, resume from
  resume data on automatic retry, and honor `pause(_:)` during a retry wait,
  including one restored after a relaunch or racing the failure, which keeps
  the latest failed attempt's resume data. The `206` answering a resumed range
  request is always accepted, and `resume(_:)` checks persisted resume data
  before handing it to Foundation. A transfer that followed a redirect resumes
  from the redirect target when the download redirect policy would admit that
  target unchanged; 6.x restarted every redirected transfer from byte 0. When
  the target refuses the resumed request, as an expired signed URL does, or
  the server rejects a resumed range with `416`, the transfer restarts from
  the source at once, without backoff or retry budget, instead of failing the
  task.
  `DownloadError.maxRetriesExceeded` carries the last attempt's error.
- A WebSocket connection that drops before the stability interval, measured
  on the monotonic clock, continues the earlier reconnect budget instead of
  resetting it; `.infinity` never resets it. The `maxTotalDuration` reconnect
  window is measured on the monotonic clock as well, where 6.x used the wall
  clock. `successfulReconnectCount` counts manager reconnects but never a
  first connection.
- A WebSocket handshake that cannot succeed no longer reconnects. A `2xx` or
  `3xx` without an upgrade and a permanent `5xx` end in
  `handshakeTerminalHTTP(_:)`; an untrusted certificate, a refused credential,
  a malformed or unsupported URL, an App Transport Security block or a redirect
  loop ends in `handshakeTerminalNetwork(_:)`.
- `MultipartPart.headers` and `MultipartStreamingEvent.partStarted(headers:)`
  are `HTTPHeaders` instead of `[String: String]`, so part header names are
  looked up case-insensitively and a repeated field keeps every value in wire
  order.
- The persistent cache index format is version 5; a 6.x cache directory is
  reset on first open. Opening drops an entry whose body file has the wrong
  length and removes staging files a crash left behind.

- Send `+` in a query name or value as `%2B`. Foundation left it literal, and
  servers that parse a query with form rules read it as a space, so a phone
  number, a base64 API key or a search for `c++` arrived changed. This covers
  `URLQueryEncoder` output, `EncodedRequestOptions.queryItems` and an API key
  that `RequestSecurity` places in the query. Every other character is encoded
  as before, and a query in the configured base URL is now sent byte for byte
  instead of being decoded and encoded again. `InnoNetworkClientTransport`
  still replaces that query with the generated request's query.
- Keep a trailing `/` on an endpoint path, for requests, streams and
  `InnoNetworkClientTransport`. `/users/` was sent as `/users`, which servers
  such as Django with `APPEND_SLASH` route differently. An empty or `/` path
  still resolves to the base path.
- Let an `OAuthCredentialRefreshing` renewal run until its provider returns
  when every request waiting for it is cancelled. Cancelling the provider could
  lose a rotated refresh token before the application stored it, and removing
  the renewal at once let a second renewal exchange the same token. A request
  that arrives meanwhile joins the running renewal.
- Revalidate a response stored with `Cache-Control: must-revalidate` under
  `.staleWhileRevalidate` once it is past `maxAge`, instead of returning it
  from the stale window. Only `.rfc9111Compliant(wrapping:)` honoured the
  directive before, although the default storage rules keep an
  `Authorization` response because the origin sent it. Freshness directives
  such as `max-age` still apply only through the adapter.
- Publish a download restoration failure 10 seconds after a background-mode
  `DownloadManager` restores when `urlSessionDidFinishEvents` has not arrived
  by then. Foundation sends that report only after it relaunches the app for
  session events, so after a launch by the user the failure stayed
  provisional: the task was `.failed`, but `events(for:)` and the failure
  handler never received it. A completion that arrives after the deadline no
  longer wins over the failure.

### Removed

- `OperationNetworkClient`, `NetworkClientConfiguration`, `NetworkFailure` and
  `NetworkFailureKind`. Each remains as an `unavailable` declaration that
  names its replacement.

### Fixed

- Keep independent PR Ready refreshes eligible after a sibling coordinator
  matrix failure, while still requiring each PR's successful receipt; prefilter
  unrelated receipt candidates before authoritative detail revalidation.
- Keep native Ready failed until expected-head auto-merge is armed and a
  successful immutable coordinator job records a matching post-enable proof;
  release only the exact read-only reporter rerun, with request-event identity
  checks and protective cancellation for stale or incomplete handshakes.
- Align native auto-merge with the existing explicit strict-base policy and
  optional review requests while retaining full current head/base/CI proof,
  native Ready reruns, blocking reviews, resolved threads and no-bypass checks.
- Verify omitted read-only GitHub merge settings without expanding permissions,
  prevent older Ready admissions from cancelling newer reporters, and attribute
  verified historical pre-execution cancellations without accepting stale success.
- Expose benchmark input/build/binary identity diagnostics while preserving the
  original 20% performance guard and unresolved measured failures.

- Replay the download append log only when another writer changed it. One
  thousand consecutive persistence mutations previously took 26 seconds of
  CPU on one store and now take well under a second.
- Release what download persistence autoreleases before each store operation
  returns. A task that keeps awaiting the store stays in one concurrency job,
  whose autorelease pool held the log data, URL strings, and encoded resume
  data of every operation until the job ended. A launch that sealed and pruned
  250 downloads whose system tasks were gone, beside 250 paused downloads with
  resume data, grew the memory footprint by about 93 MB; it now grows by about
  13 MB.
- Stop rewriting the download persistence checkpoint for each removal logged
  soon after a compaction. The tombstone ratio of
  `DownloadConfiguration.PersistenceCompactionPolicy` now counts once the log
  holds at least a quarter of `maxEvents` events, 250 by default. A launch
  that sealed and pruned 250 downloads whose system tasks were gone, beside
  250 paused downloads with resume data, rewrote a 1.4 MB checkpoint 119 times
  and took 7.3 seconds; it now writes it once and takes 0.3 seconds.
  Cancelling downloads one at a time and completing them in an otherwise
  empty store no longer compact at every removal either, and a compaction
  reads each URL string once while it orders the records.
- Remove the stored response that a `304` cannot be reconciled with before
  reporting the `InnoNetwork.ResponseCache` failure. A retry sent the same
  conditional request again and received the same `304`; it is now
  unconditional.
- Count reconnects made by the WebSocket manager in
  `WebSocketTask.successfulReconnectCount`. The counter stayed at zero because
  a reconnect attempt has already left the `reconnecting` state when its
  connection opens.
- Report an inactive VPN path as `NetworkUnsatisfiedReason.vpnInactive` on
  Swift 6.2 and 6.3 toolchains. The mapping was compiled only from Swift 6.4,
  so those toolchains reported `.unknown` and warned about a non-exhaustive
  switch.
- Give positive waits in the package's own tests a load-tolerant upper bound
  so `swift test --parallel` no longer fails when two thousand tests start in
  one process.
- Fail a request whose transfer Foundation reports complete before the request
  starts waiting for the response, as it does for a task cancelled at that
  moment or a session invalidated then. The request could wait forever.
- Give every access to `NetworkOperation.events` its own stream that replays
  the lifecycle so far. Consumers that shared the one stream divided its two
  events between them, so one saw only `.started` and another only the
  terminal event.
- Schedule the retry of a resumed download attempt that fails before
  `resume(_:)` has recorded it as active. The retry was dropped, and the task
  stayed `.downloading` with no transfer: `pause(_:)` had no effect, and only
  `cancel(_:)` or a relaunch ended it. A failure just after that point now
  also keeps its resume data for the retry.
- Forward cancellation to work before that work can start, in buffered
  requests and uploads, in streams with a first-response or total timeout,
  and in `NetworkOperation`. The work could start first, and a cancellation
  that arrived in between reached it only later: the work ran its next
  callback and could return a value to a caller that had already cancelled.
- Start the WebSocket receive loop when the connection opens, not when the
  task resumes. A `receive()` pending during the handshake failed just before
  the completion that carries the HTTP status, so a `401` or `403` was
  classified as a transport failure and retried until the reconnect budget ran
  out. A message the server sent right after the handshake could also be read
  before the task was connected, and was dropped.
- Count only live uploads against `UploadResourcePolicy.maximumTrackedTasks`.
  Finished uploads counted too and are never evicted under the default policy,
  so a manager refused every upload after 256 in its lifetime. A retry now
  needs a free slot, and a background completion for an unknown task is
  adopted even at the limit.
- Keep background upload restoration alive when its first caller is
  cancelled. The cancelled task listing came back empty and was recorded as
  the session's answer, so uploads from the previous launch stayed unrestored
  for the life of the manager.
- Apply the encoder's date, data and number strategies to a value wrapped in
  `AnyEncodable` and to a top-level query value. Both were encoded with the
  value's own `encode(to:)`: a `Date` became seconds since 2001, `Data` a list
  of bytes and `Decimal` its stored fields. The wrapper still counts as one
  level of a `.preservedJSON` body's `maximumDepth`.
- Measure the fixed-window `RateLimitExecutionPolicy` and the refresh failure
  cooldown on the monotonic clock. A wall clock set back stalled every
  rate-limited request, or blocked token refresh, for as long as the jump. The
  cooldown is also decided from one clock reading, so a caller that arrives as
  it ends can no longer start a refresh the coordinator does not track.
- Size a symbolic link in `MultipartFormData` by its target. The size
  estimate, the in-memory cap check and a part's `Content-Length` used the
  link's own size.
- Measure download inactivity from when URLSession reported bytes. The
  `taskInactivityTimeout` watchdog measured from when the manager processed
  them, so while one download's file was being committed every other download
  looked stalled and was cancelled. The watchdog also no longer cancels a
  download whose finished file is waiting to be committed.
- Retry and cancel a download whose finished file could not be moved to its
  destination, for example on a full volume. The task failed with
  `DownloadError.fileSystemError`, and `retry(_:)` and `cancel(_:)` did
  nothing until the next launch moved the kept file. `retry(_:)` now moves
  the kept file again without downloading it, and downloads it again only
  when the kept file can no longer be moved. `cancel(_:)`, `cancelAll()` and
  `cancelAll(matching:)` delete the kept file, so a later launch no longer
  completes a cancelled download.
- Report a download persistence write as successful once it is appended to
  the log. When the compaction that followed failed, for example on a full
  volume, the write was reported as failed although it was durable: a
  download whose file was already installed failed, and the next launch
  reported it completed. The compaction is now retried by a later write.
- Pause a download whose resumed attempt is being recorded as active. The
  pause looked for each phase it accepts in a separate write, so the resumed
  attempt could be recorded between two of them; the pause then found none
  and failed the download.
- Keep the download inactivity watchdog from counting the time the app was
  suspended. A background session keeps transferring while the app is
  suspended but reports no progress to it, so the watchdog cancelled healthy
  downloads as soon as the app ran again. The watchdog now leaves out the
  time by which a suspension delayed its checks, and its first check after a
  suspension longer than the timeout cancels nothing, so a transfer has time
  to report again and one that stays silent is still cancelled. Up to half
  the timeout of a suspension can still count: the watchdog sees a
  suspension only through the checks it delays.
- Leave a download that has not failed alone in `retry(_:)`. The call closed
  the running attempt's completion admission, so its finished file was
  refused and the task stayed `.downloading`.
- Run one `retry(_:)` of a download at a time. A second retry of the same
  failed download could close the completion admission of the attempt the
  first one had just started, so its finished file was refused and the task
  stayed `.downloading`. The second call now waits until the first restarts
  the task or gives up, and retries only a task that is still failed.
- Fence cache writes across clients whose configurations were built
  separately but share one cache instance. Each configuration had its own
  mutation fence, so an earlier GET on one client could store its response
  after an unsafe request on another client had invalidated the URI. A cache
  that is a class or actor instance now has one fence for every configuration
  that uses it.
- Replay a finished WebSocket task's outcome to an observer that subscribes
  afterwards. `events(for:)` returned an empty stream, so a failure that
  completed inside `connect(url:subprotocols:)`, such as a URL the admission
  policy rejects or `permessageDeflateEnabled` on the URLSession transport,
  could not be observed. A URL rejected by admission now also reaches the
  error handler, and a subscription still being registered when the task
  ended receives the outcome instead of an empty stream.
- Make `DefaultNetworkClient(configuration:)` declare that it keeps no
  cookies. The documentation said that the client installed cookie storage of
  its own, but the bare `HTTPCookieStorage()` it installed never kept a
  cookie, so the client neither stored `Set-Cookie` cookies nor sent stored
  ones. Its session now has no cookie store, accepts no cookies and adds none,
  so it sends the same requests as before, and a `Cookie` header that a
  request sets itself is still sent as it is. An app that needs cookies passes
  a session with a cookie store to
  `DefaultNetworkClient(configuration:session:)`.
- Key the response cache by the cookies that the client's `URLSession` adds from
  its cookie store. Those cookies reach the origin without appearing in the
  request the cache key was built from, so after a cookie-authenticated app
  switched accounts, the next account was served the previous account's cached
  response. The key now holds a SHA-256 fingerprint of the cookies that the
  store adds for the URL, never the cookies themselves, and a response is stored
  only if the store still adds those cookies when it is stored, so a response
  the origin answered for another account after a switch, a background refresh
  included, is not stored under the earlier account's key. URLSession adds the
  store's cookies to every redirect hop too, so a response to a request
  redirected to another origin or path is stored only when the store adds the
  same cookies for the final URL; a hop in between is not checked. The check
  reads the cookie store, not the cookies a request was sent with, so a switch
  to another account and back while a request is in flight, signing in and back
  out included, goes unnoticed. A request that sets its own `Cookie` header gets
  no cookies from the store and is keyed by that header alone. As a result, an
  endpoint whose cookies change on every response rarely hits the cache, and
  `PersistentResponseCache` does not store a response to a request that carries
  cookies from the store unless `storesAuthenticatedResponses` is `true`.
- Stop request coalescing from sharing a transport between cookie identities. A
  request made after the client's cookie store switched accounts could join a
  transport already sent with the previous account's cookies, receive that
  account's response, and store it under the new account's cache key. The
  coalescing key now includes a SHA-256 fingerprint of the cookies that the
  store holds when a request is keyed, so only requests keyed with the same
  cookies share a transport. A transport redirected to another origin or path
  for which the store holds other cookies answers only the request that started
  it; every request that joined it sends its own. The store is read when a
  request is keyed, not when its transport is sent: a transport that waits for
  rate limiting or admission across an account switch goes out with the new
  account's cookies, and every request that joined it, or that joins it after a
  switch back, receives that response. Listing `Cookie` in
  `RequestCoalescingPolicy.excludedHeaderNames` leaves these cookies out of the
  key as well.
- Keep `URLSession`'s own cache out of a request that carries cookies from
  the session's cookie store. `URLCache` keys entries by URL alone, and the
  credential check read only the request's headers, which do not hold these
  cookies until URLSession sends the request, so after a cookie-authenticated
  app switched accounts, the next account was served the previous account's
  response from `URLCache`. Such a request is now treated like one with a
  `Cookie` header: it never stores its response there, and under the default
  `.useProtocolCachePolicy` it does not read it either. The store is checked
  right before the request or stream handshake is sent, after any wait for
  quota or admission, and for the request's own URL, not for the target of a
  redirect.
- Keep a response out of `PersistentResponseCache` when `removeAll()`,
  `invalidate(_:)` or `invalidateTargetURI(_:)` runs while that response is
  being stored. The store wrote its body file and added its entry after the
  removal had returned, so a response of the previous account that was being
  stored at sign-out was served after `removeAll()`. The store now deletes the
  body it wrote instead.
- Keep a response out of `PersistentResponseCache` when its request was in
  flight as `removeAll()` ran. The clients' cache mutation fence did not know
  about `removeAll()`, so a response of the previous account that arrived
  after sign-out was stored and then served. `removeAll()` now retires the
  write tokens of every client configured with that cache, and it waits for a
  store that such a client already began. A request takes its token only when
  it reaches the response cache, after its interceptors, its session token
  and any refresh it waits for, so each request also reads the fence's epoch
  when it starts, before it first suspends, and a token taken for a request
  that started before a `removeAll()` is never current. Those clients
  therefore store no response to a request that was running when
  `removeAll()` was called, whether it was still being prepared, waiting for
  a refresh, being replayed after one or retried, or already sent; with
  request coalescing, such a request no longer shares a transport with a
  request that started afterwards either. An operation handle from
  `start(_:replaySafety:deadline:)` counts once its request starts executing,
  not when the handle is returned or records `.started`: a `removeAll()` that
  finishes before then does not keep that response out. A client whose cache
  wraps the `PersistentResponseCache` can still store a response afterwards,
  because the wrapper has a fence of its own.
- Let a download that finishes while the inactivity watchdog is about to
  cancel it complete. The watchdog closed the attempt's completion admission
  before it checked the attempt a last time, so a file that finished in
  between was refused and deleted, and bytes reported in between did not stop
  the cancellation. The attempt now keeps its admission until the watchdog
  commits to the cancellation, and the watchdog backs out when URLSession
  reports bytes or the finished file before then. It also backs out when a
  pause or another command takes the attempt first: a pause that was waiting
  for its resume data could otherwise end cancelled, its record removed.
- Leave a running download able to complete when `cancel(_:)`,
  `cancelAll()`, `pause(_:)` or the inactivity watchdog cannot inspect the
  completion staging folder. The command refused to act, as it must when it
  cannot rule out a finished file awaiting recovery, but it had already
  closed the attempt's completion admission, and a pause had also cancelled
  the attempt: the finished file was refused and the task stayed
  `.downloading`. The folder is now inspected before anything changes.
- End a WebSocket task at once with `.manual` when `disconnect(_:closeCode:)`
  is called while its opening handshake is in flight or while it waits to
  reconnect. Foundation answers the cancellation of a socket that never opened
  without a close callback, so the task waited for the close-handshake
  timeout, 3 seconds by default, and then reported `.handshakeTimeout`.
- Return the system's background-session completion handler from
  `DownloadManager.shutdown()` and `UploadManager.shutdown()`. An invalidated
  session never reports finished events, so a handler handed over before
  shutdown was never called, and neither was one handed over after it; the
  second is now called at once. `UploadManager` also calls the handler on the
  main thread, as UIKit requires, instead of on its own executor.
- Quote a `MultipartFormData` boundary in the `Content-Type` header when it
  contains `(`, `)`, `,`, `/`, `:`, `=` or `?`. RFC 2046 allows these in a
  boundary, but an unquoted HTTP parameter value cannot contain them, and
  InnoNetwork's own multipart parser rejected the header. The default
  boundary is unchanged.
- Count event-pipeline drops once when a partition or consumer reports again
  after more than 60 seconds of silence. The aggregate snapshot forgot the
  last cumulative count along with the activity, so the next report added
  every earlier drop to `totalDroppedEventCount` and `overflowEventCount`
  again.
- Forget a download's completion-admission record when the manager removes
  the finished or cancelled task. The admission gate kept one record per task
  for the life of the manager.
- Throw the error that ended an `UploadManager.upload(_:fromFile:)` call
  when `cancel(_:)` or `shutdown()` ends its task before it begins, instead of
  always `.managerShutdown`.
- Start a `waitsForNetworkChanges` wait from the network path at the failure.
  It started from the path that the request, or an earlier attempt, began
  on, so a path that went down while the request ran already counted as the
  change, and the retry went ahead while offline and spent its attempt. A
  retry whose path has already moved to a working one no longer waits.
- Pause a stream's idle timeout while a delivery waits for a slow consumer
  under backpressure. The consumer's time counted as server silence, so a
  stream whose consumer was slower than the idle timeout failed.
- Cap an SSE `retry:` hint at 60 seconds, or at the policy's `retryDelay` when
  that is longer. A server could stall reconnection for as long as it named,
  without end when no total timeout was set.
- Answer a `304` that arrives after its stored entry was removed or replaced
  with the response it validated, and leave the cache as it is. It failed
  with `.underlying` (domain `InnoNetwork.ResponseCache`, code `304`) although
  the origin had confirmed the representation the request held.
- Release the state that `cancelAll(matching:)` keeps for a tag once no
  request with that tag is running. Every distinct tag stayed in memory for
  the life of the client.
- Keep the query of a response URL as it was received when a request carries
  a `RequestSecurity` credential. Hiding a query credential rebuilt the whole
  query from decoded items, so a `%2B` came back as `+`, and a query without a
  credential was rewritten too. Now only the credential's value changes.
- Fail a multipart body whose file part changes size while it is encoded with
  `NetworkError.configuration(reason: .invalidRequest(_:))`. The part's
  `Content-Length` was written from the file's size before it was read, so a
  file still being written was sent with a length that did not match it.
- Clamp a non-finite WebSocket reconnect delay, delay cap or reconnect window.
  `.infinity` could not be scheduled, so the task stayed `.reconnecting` with
  nothing to end it. An infinite delay now waits as long as a timer can and
  ends with the reconnect window, and an infinite cap or window means none.
- Keep the peer's close code when the failure of a WebSocket task's pending
  `receive()`, or of a heartbeat ping on that connection, is handled before
  the close callback. Foundation reports the close frame on the `receive()`
  route too and does not order the two, and a ping's pong timeout can fire
  before the close is handled. Handled first, the failure counted as a
  transport failure: the close code and reason were lost and the task
  reconnected, also after a normal closure (`1000`) or a close that must not
  reconnect, such as `1008`. The close code that Foundation records on the
  task now decides on every route, and a failed ping below `maxMissedPongs`
  on such a connection is no longer published as `.error(.pingTimeout)`.
- End a pending WebSocket `ping(_:)` when its connection ends, with
  `WebSocketError.disconnected(nil)`, and when `shutdown()` is called, with
  the manager's shutdown error. Foundation does not complete a ping that a
  close frame from the peer overtook, not even when the session is
  invalidated, so the call waited for `pongTimeout`, without end when that was
  `0`, and `shutdown()` waited with it. The receive loop ends such a ping as
  soon as it sees the connection fail, so a ping that a manager callback such
  as `onConnected` awaits ends too, although the manager's delegate events
  wait for that callback. A `ping(_:)` that fails on a connection the peer
  closed throws `WebSocketError.disconnected(nil)` and no longer publishes an
  `.error(_:)`.
- End a `WebSocketEventRecorder` wait, such as
  `waitForEvent(timeout:matching:)`, at once when its task is cancelled just
  as the wait registers. That cancellation was missed, so the wait ran to its
  full timeout before it threw `CancellationError`.
- Keep no completion-admission record for a download that has left the
  manager. A `retry(_:)` of a failed download that was cancelled, a
  `pause(_:)` or `resume(_:)` that outlived the cancellation or completion of
  its download, and an attempt created just as its download was cancelled
  each recorded the download again, for the life of the manager.
- Time event-pipeline state metrics by when the hub reported them, not by
  when the metrics queue was read. With a lagging queue, a partition or
  consumer state reported before a one-second emission window was emitted
  inside it, and the state reported in that window was withheld as a
  duplicate.

## [6.1.1] - 2026-10-07

[Published on 2026-10-07 UTC](https://github.com/InnoSquadCorp/InnoNetwork/releases/tag/6.1.1)
at 21:55:40Z. The annotated tag resolves to
`44e4ca28c50c03f817231a077c0f3bdfdbc859c8`; the original Ready validation
record remains in the release notes as historical evidence.

### Added

- Add the library-owned InnoNetwork agent skill for stable 6.1.x, independent
  exact-6.1.0 consumer examples, validation helper, and documented support scope.

### Fixed

- Correct DocC publishing eligibility and reconcile the published 6.1.0
  documentation and observability exporter guidance with verified evidence.
- Unify GitHub Sponsors and Patreon links.

No runtime implementation, public API, root manifest, or dependency-lock change
is included in the 6.1.1 patch.

## [6.1.0] - 2026-10-07

[Published on 2026-10-07 UTC](https://github.com/InnoSquadCorp/InnoNetwork/releases/tag/6.1.0)
at 00:15:19Z. The annotated tag was created on 2026-10-06 UTC; its original
Ready snapshot retains that intended date. This heading records actual publication.

### Added — encoded requests

- Add the Stable buffered `EncodedRequest` / `EncodedRequestClient` boundary
  for custom codecs without GeneratedClientSupport SPI or Codable requirements.
- Share operation deadlines/cancellation with binary-only clients, memoize body
  bytes per invocation, and tighten response budgets before collection. The
  Provisionally Stable `OperationNetworkClient` now has a `Base: Sendable` type
  bound; existing generic JSON extensions/wrappers must explicitly constrain
  `Base: NetworkClient` (see the compile-checked migration example).
- Add payload-free `EncodedPayloadFailure` and configuration reason `invalidPayload`;
  exhaustive switches over configuration reasons must handle the new case.
- Separate explicit HTTP no-content decoding from empty codec messages.
- Add named `EncodedAPIDefinition` endpoints and query appending for macro-first
  companions; JSON clients and macros keep their existing contracts.
- Export compiler-host-only `InnoNetworkMacroSupport` with a separate, minor-bound
  twelve-declaration inventory and current-main SwiftSyntax 604.0.x dependency.

### Fixed

- Metadata-only CI verifies the authoritative main ref before and after exact
  head/base evidence reuse, rejecting cached PR bases after main advances.
- Release ruleset audits distinguish the retained fifteen logical checks from
  the two native aggregates. The current non-strict manual profile is explicit;
  autonomous bot merging retains its strict base-protection and no-bypass gates.
- Add no-content status/body and encoded 401-refresh replay regression cases
  without changing the public codec or authentication runtime contracts.
- Reject unsupported named credentials on encoded endpoints before factory or
  transport execution instead of silently discarding the declared policy.
- Settle upload terminal delivery and runtime retirement before admitting an
  explicit retry; cancelling a queued retry does not start a replacement task.
- Response interceptors receive the response's signed/refreshed request envelope
  instead of the pre-attempt envelope; synthetic responses without provenance
  continue using the prepared request. Credential redaction remains in force.
- Preserve bounded error-snapshot metadata when snapshots are wrapped again.
- Preserve cancellation through JSON, encoded and streaming codecs without
  changing direct custom-decoder error contracts.
- Do not start refresh-failure cooldowns for provider cancellation.
- Keep extreme finite scheduling budgets pending across cancellation-safe timer
  slices instead of overflowing timers or dispatching early. Reject unsupported
  non-finite retry inputs at the existing configuration boundary.
- Keep retry jitter finite and circuit backoff cap-safe without narrow integer
  millisecond conversion; preserve normal jitter/base caps and circuit probes.
- Cover companion macro analysis directly and add strict Periphery to both
  local preflight modes using the same native index layout and 3.8.0 version as CI.
- Correct current adoption guidance for the published 6.0.0 release and guard
  against stale publication advice with offline positive/negative fixtures.
- Bound persistent-cache telemetry by aggregating totals per reason between
  drains, saturating counters instead of retaining unlimited event batches.
  Document single-owner directory usage, including App Group extensions.
- Preserve Stable JSON macro conditional helpers and policy witnesses. Warn on
  conditional payload declarations without changing 6.0 inference; use a whole
  endpoint conditional or unconditional manual payload pair for varying input.
  New encoded companion macros reject conditional members to prevent omitted
  payloads or policies in their generated factories.
- Preserve escaped Swift identifiers and qualify generated path property access.
- Partition request coalescing by effective response collection limit.
- Preserve trailing and encoded slash boundaries in non-S3 AWS canonical paths.
- Reject negative or overflowing persistent-cache costs before any accounting,
  and rebuild admitted costs from body size and headers.
- Recover invalid download sequence numbers through valid-prefix quarantine;
  checkpoint and rebase an exhausted sequence range before further writes.
- Synchronize the invalid-payload error example and enum compatibility ledger.

See [encoded-request migration notes](docs/Migration-EncodedRequests.md) for
the 6.1.0 source-compatibility changes.

### Changed

- Dependency ranges move from SwiftSyntax 603.0.x to 604.0.x and
  Swift Crypto 4.x to 5.x. Swift tools 6.2 and deployment floors are unchanged;
  consumers must align incompatible dependency constraints, even with macros
  disabled. The 6.1 migration guide records this graph-level boundary.
- Lightweight JSON schema validation prepares ordered required-property names
  once per schema evaluation instead of sorting them again for every array
  element and matching alternative. Exact Unicode identity and validation work
  limits remain enforced.

## [6.0.0] - 2026-09-28

Contents approved on 2026-09-28; published on 2026-09-29 UTC with the matching
tag and GitHub Release. The heading retains the approved contents date used by
the historical Ready-state validation contract.
The previously planned 6.1 candidates are included in this 6.0 release scope.

### Fixed — final hardening

- Lightweight JSON schemas compare required and declared property names by
  exact Unicode code points, matching the compiled validator instead of Swift's
  canonical-equivalence dictionary matching.
- Multipart Content-Type parsing honors quoted strings and quoted pairs in
  both decoders. Duplicate boundaries and malformed parameter syntax fail
  closed; explicit boundary overrides retain their existing behavior.
- Recursive URL traversal admission reduces nested escapes in linear work,
  without rewriting admitted request URLs. Escaped hex digits cannot hide a
  recursively encoded dot segment. Macro checks avoid repeated scans and reject
  backslash traversal and malformed-prefix bypasses consistently.
- Endpoint literal percent escapes are validated as ASCII scalars. Combining
  marks after valid escapes are encoded safely; malformed escapes fail before
  transport instead of reaching Foundation's trapping path setter.
- Resumable uploads reject overlapping same-ID calls without overwriting or
  removing the active checkpoint. Engine copies share ownership; the file store
  also coordinates separate engines/processes and recovers after process exit.
- Multipart header and boundary-padding searches retain incremental progress,
  avoiding quadratic rescans for tiny chunks while preserving framing and caps.
- Cancellation tests observe installed handlers and close callback-entry waits
  even when decoding fails before delivering an event.
- Public-key pinning canonicalizes Unicode/IDNA DNS and equivalent IPv6 aliases,
  and rejects invalid
  host configuration instead of silently using the unpinned-host fallback.
- Multipart response parsers share framing across buffered and streaming paths:
  arbitrary chunk splits preserve bytes, body bytes do not count toward the
  header cap, and empty headers plus SP/HTAB delimiter padding are supported.
- Local schema references percent-decode URI fragments exactly once before
  JSON Pointer unescaping and match definition names by exact code points.

### Added — final hardening

- Awaited multipart event delivery provides lossless backpressure without a
  producer task or event queue. The existing unbounded stream stays compatible.
- Release validation retains raw runtime/JSON benchmark samples on failure as
  well as success, indexed by SHA and run attempt; regression limits are unchanged.

### Added — approved follow-up scope

- A separate same-runner preserved-JSON benchmark lane guards parsing, mixed
  Codable decode/encode, all-branch validation and budget exhaustion without
  replacing the historical runtime baseline. JSON reports are retained as
  separate PR/trend/release evidence.
- Provisionally Stable origin-bound request credential providers: header API
  keys, explicitly enabled query/cookie keys, opaque bearer, atomic AND and
  explicit OR selection. Identity is frozen across retries; credentials are
  acquired after admission and before signers. The path bypasses sharing,
  cookie jars and automatic redirects, and rejects conflicting auth contracts.
  VCR dynamically redacts declared credential slots and forwards request context.
- Preview OpenAPI output connects API-key and multiple-auth requirements to
  that provider contract, retaining root inheritance, overrides and anonymous
  alternatives, including scoped OAuth bearer.
- Provisionally Stable exact-byte preserved JSON, document-aware Codable and
  bounded schema validation retain arbitrary numeric tokens and unknown fields.
  Preview named local-reference `anyOf` models expose every matching branch and
  throwing typed views, including nested models and authenticated request bodies.
  Unsupported constraints and zero-progress recursive graphs fail before output is written.
- Preserved JSON encoding now rejects aggregate retained buffers early, accounts
  for overwritten/reused containers, and matches Foundation's absent superclass
  null behavior for both keyed `superDecoder` overloads.
- Provisionally Stable `JSONSchemaPlan` compiles exact enum/numeric/size
  constraints for Preview preserved component models. JSON-compatible YAML
  retains original number tokens; unsupported YAML constructs fail explicitly.
- Compiled schema patterns use an explicit Unicode-mode ECMA-262 subset with
  bounded non-backtracking execution. Unsupported regex syntax fails generation;
  compiled `format` remains annotation-only.
- Productive local recursive schemas compile to immutable identity graphs and
  preserved wrappers; zero-progress cycles fail before generation. Validation
  remains bounded and independent across concurrent callers.
- Explicit 2020-12 / OpenAPI 3.1 subset admission adds boolean schemas, type/null,
  reference siblings, root definitions, const and schema allOf/oneOf. Foreign
  dialects, unsupported vocabularies and unsupported 3.1 operation roles fail.
  The generator remains Preview; typed normalization now rejects excessive depth
  before overflowing a worker stack. This is not complete OpenAPI 3.1 support.
- `RequestEncodingPolicy.preservedJSON(limits:)` is an explicit 6.0 encoding
  choice; exhaustive switches over the Stable enum must handle the added case.
- Scoped OAuth validates exact grants and expiry, supports one identity-bound
  renewal per logical request, and isolates bounded in-flight renewal by
  configuration, scheme, scopes and principal. GET/HEAD may replay one explicit
  invalid-token rejection; insufficient scopes never escalate automatically.
- Opt-in `ResponseCachePolicy.requestFreshness(wrapping:)` applies request
  `no-cache`, `max-age` and `min-fresh` across cache hits, cache-only requests,
  background refresh and stale-error recovery.
- The preview OpenAPI generator binds declared scalar path parameters, maps
  explicit HTTP bearer security, flattens object `allOf`, generates named
  discriminated `oneOf` models, and preserves required nullable keys. Unsupported
  security/composition contracts fail generation.
- `UploadResourcePolicy.maximumIdentifierRanges` bounds callback history while
  refusing late task re-adoption. Resumable snapshots use cross-process leases
  and reclaim only managed orphan files on the next invocation.
- Sustained streaming/reconnect tests account for bounded span queues, dropped
  spans, ordered backpressure and cancellation without retaining every payload.

### Fixed — release candidate review

- URL admission avoids repeated scheme/delimiter sets and unnecessary path
  decoding while preserving origin, Unicode whitespace and traversal checks.
- The preview generator preserves security requirements in a bounded non-secret
  IR and rejects distinct bearer alternatives on the legacy session path rather
  than erasing the identity choice. Extended requirements now use the separate
  provider path, including scoped OAuth and isolated renewal.
- Custom response transports classify unexpected decoding errors with response
  context while retaining explicit network errors and cancellation.
- VCR recording, replay identity, and mismatch diagnostics remove URL
  user-info and fragments. Legacy cassette URLs normalize in memory while
  preserving sequential replay; fixture files require an explicit resave.
- The RFC cache matrix now documents implemented Age synthesis, with a
  documentation-contract guard against the obsolete unsupported claim.
- Finished upload delegate channels release overflow-ID history. Long-run
  tests cover contiguous/sparse IDs, late callback suppression, and shutdown.
- A deterministic fresh-process fixture checks resumable recovery after lost
  chunk and finalize acknowledgements; CI and local/release gates run it.
- Pinning canonicalizes a trailing DNS root dot and rejects leading-dot host
  rules, preventing equivalent host spellings from bypassing configured pins.
- Unsafe response invalidation occurs before local response handling, and GET
  coalescing is partitioned by cache mutation generation. Persistent cache
  lookup retains Vary selection headers, and reused responses report current Age.
- Upload restoration does not re-adopt completed snapshot tasks and applies
  terminal retention to rejected restores. Pending delegate-event overflow
  drops lossy progress first and fails closed if required events cannot fit.
- AWS SigV4 preserves S3 path segments and canonicalizes reserved characters
  without normalizing object-key identity. Mutable VCR redaction names are
  normalized before recording.
- OpenAPI generation rejects namespace collisions, reserves generated-client
  names, sanitizes type identifiers, and keeps multiline metadata inside
  comments. CI and release gates compile the generated output.

### Added — advanced capabilities

- Bounded request admission now provides global/origin concurrency, finite
  pending queues, cancellation-safe queue deadlines, and separate long-lived
  streaming slots at the physical transport boundary.
- `AdvancedRateLimitPolicy` adds monotonic token-bucket and exact sliding-window
  algorithms, reservations/refunds, bounded scopes/queues, `Retry-After`, and
  an explicitly versioned IETF RateLimit draft-11 adapter.
- `CachedResponse.rfc9111InitialAge` and its initializer input are public so
  custom persistent caches can preserve upstream age and transport delay
  across serialization without relying on package-only state.
- Streaming adds independent first-response, first-event, idle-byte, and total
  budgets. `StreamingDecodedFrame` preserves output-free SSE `id:` resets and
  `retry:` hints, while `StreamingResumePolicy.serverSentEvents` can reconnect
  after clean EOF within a fixed attempt and total-time budget.
- `NetworkSpanObserver` exports separate logical request and physical attempt
  spans through a bounded asynchronous vendor-neutral buffer. Attempt spans
  begin only at physical dispatch, so cache hits, coalesced followers, and
  pre-dispatch failures do not create synthetic transport attempts.
- `ResumableUploadEngine` probes server state and checkpoints only confirmed
  offsets. Hashing and chunk reads share one private immutable snapshot, while
  checkpoints use an atomic credential-free store.
- Upload delegate events and manager task/terminal state now have explicit
  resource ceilings; progress is coalesced while terminal events remain lossless.

- `StreamingResumePolicy.cursor(header:maxAttempts:retryDelay:)` supports
  caller-owned NDJSON and other line-stream cursors, with validated header
  names, a 4 KiB cursor ceiling, no automatic redirects, and transient-only
  resume. Invalid cursors disable the entire attempt; empty cursors remove
  seeded headers. Lossy output buffers remain incompatible with resume.
- `StreamingAPIDefinition.makeDecoder()` creates response-scoped decoder
  state, including reconnects and concurrent calls. `ServerSentEventDecoder`
  adds an explicit reset and opt-in aggregate UTF-8 byte limit. Migrate
  stateful definitions to the factory; stateless `decode(line:)` stays source
  compatible. SSE fixes preserve empty data and significant newlines, inherit
  IDs, ignore metadata-only blocks, and recognize CR/LF/CRLF. Rejected
  handshakes and terminating decoders cancel the underlying response task.
- `NetworkOperationDeadline` gives each operation-first buffered request one
  monotonic latency budget across request preparation, authentication, cache
  lookup, policy admission, connectivity waits, retry delay, transport, and
  decoding. Deadline failures expose only a coarse
  `NetworkOperationDeadlineStage`, preserve replay-safe recovery guidance, and
  keep coalesced callers' budgets independent.
- `UploadManager.pause(_:)` and `resume(_:)` add idempotent interactive upload
  controls. Background restoration distinguishes durable user-paused intent
  from an ordinary Foundation suspension. `retry(_:with:fromFile:)` reuses the
  logical task only for failed attempts, requires explicit refreshed inputs,
  and verifies that the original application-owned `Idempotency-Key` is
  unchanged.
- `ResponseCachePolicy.staleIfError(wrapping:)` recovers eligible `500`,
  `502`, `503`, `504`, timeout, and reachability failures from an origin-
  authorized stale response only after the retry policy reaches a terminal
  decision. `requestOnlyIfCached(wrapping:)` honors request
  `Cache-Control: only-if-cached` without transport or background
  revalidation. Both controls are opt-in; cancellation, trust,
  configuration, decoding, and body-limit failures remain non-recoverable.

### Fixed — execution and lifecycle

- WebSocket reconnect sleeps are capped by the remaining cumulative budget.
  Timer wake-up and lifecycle admission both reject expired reconnects,
  publish the terminal window error, and clean up the pending worker.
- Cache mutation generations live only while requests, background refreshes,
  or deferred recovery own a token. Invalidations no longer leave permanent
  per-URL tombstones, and disabled/network-only policies allocate no tokens.
- Custom execution policies that rebuild `Response` preserve transport age.
  Unknown response provenance uses a conservative physical-attempt interval,
  rather than treating an upstream response as newly synthesized.
- A 304 with a supplied ETag absent from the stored response, or an unmatched
  Last-Modified without a matching ETag, cannot relabel the cached body.
- Stale-if-error recovery rechecks the selected representation and mutation
  generation after retries, so concurrent invalidation cannot revive old data.
- Background stale-while-revalidate requests now run the custom execution
  policy chain, preserving policy-transformed bodies and per-attempt events.
- Request `Cache-Control: no-store` prevents cache writes even when the origin
  permits storage; an already reusable entry remains available as specified
  by RFC 9111.
- Cache mutations are serialized per target URI and shared by clients built
  from the same configuration value, so an older in-flight GET cannot
  repopulate a representation after a successful unsafe request or a
  storage-prohibiting response invalidates it. A new `Vary: *` response also
  removes any previously stored representation for the request key and cannot
  leave a stale-if-error fallback behind.
- Conditional cache validation now applies strong and weak ETag matching when
  deciding whether a `304` identifies the stored response. A changed `Vary`
  still invalidates the old selection snapshot, while the current caller
  observes the merged validation metadata. RFC `no-cache` is enforced from
  restored headers even when a custom cache did not persist
  `requiresRevalidation`.
- RFC response age uses the physical transport dispatch and completion times,
  excluding local custom-policy, admission, and quota waits while preserving
  actual origin response delay. Multi-dispatch custom policies retain timing
  for the exact transport response they return.
- RFC 9111 cache handling clamps oversized `max-age` and
  `stale-if-error` delta-seconds before `Duration` conversion, invalidates a
  stored representation when a `304` revises `Vary`, and cannot retain that
  representation when the validation response adds `no-store`.
- `stale-if-error` no longer bypasses mandatory `no-cache` validation and
  rechecks the origin-authorized stale window after retries and transport
  delay before returning a fallback.
- Request and stream admission queues compare an absolute monotonic deadline
  immediately before granting capacity, so a delayed timeout task cannot
  admit expired work.
- IETF draft-11 rate-limit feedback now gives a valid `Retry-After` header
  precedence over a shorter `RateLimit` effective window. Structured policy
  lists use the first member and RFC 9651 parsing boundaries for ASCII,
  integers, byte sequences, extension item types, whitespace, and duplicate
  parameters; a malformed or semantically incomplete member causes the
  complete field to be ignored.
- In-memory cache LRU links no longer retain the cache graph after the cache is
  released. RFC 9111 freshness now includes valid upstream `Age`, apparent age
  from `Date`, and request/response delay; malformed or overflowing `Age`
  values fail closed, and an entry is stale at the exact freshness boundary.
  Corrected initial age survives `304` revalidation and current persistent
  records, while legacy records remain decodable with conservative age
  reconstruction.
- Decoded streaming frames are admitted atomically against the active watchdog
  deadline before cursor/retry state or output is updated. Frames decoded at
  or after expiry are discarded and cannot provide a reconnect cursor.
- Cancelling a `NetworkOperation` or the task awaiting `value()` now resolves
  promptly as `.cancelled`, including operations without a deadline, without
  waiting for cancellation-noncooperative application work to return.
- Buffered request, authentication, signing, response, and pre-decode callback
  chains stop before invoking another callback after caller cancellation is
  observed. Session-level and endpoint-level ordering remains unchanged.
- Streaming phase and total budgets compare operation completion against one
  absolute monotonic deadline, so a delayed timer cannot allow a response that
  arrived after expiry. Metadata-only frames and EOF also recheck the total
  deadline, and late successful transport values are discarded through their
  resource cleanup path.
- First-event and idle watchdogs update activity under the same timeout latch.
  Timely activity defeats stale timer snapshots, while activity observed at or
  after expiry cannot revive or extend an expired deadline.
- Invalid streaming cursors now override cursorless reconnect permission for
  both transient transport failures and clean EOF. Unobserved cursors retain
  the existing EventSource reconnect behavior, while invalid values fail closed
  for the remainder of their attempt.
- Streaming attempt spans retain the HTTP status observed at headers and close
  at body completion before reconnect waiting. Reconnect delay remains part of
  the logical request span, while the internal physical-completion signal is
  filtered from ordinary observers so it cannot emit a duplicate public
  `responseReceived` event.
- Half-open circuit-breaker probes bypass request coalescing so every granted
  probe performs its own physical transport instead of joining an older
  in-flight request.
- Buffered requests recheck cancellation after every decoding interceptor,
  including caller, cancellation-tag, and operation-handle cancellation.
- Operation deadlines capture one absolute monotonic instant before the
  operation task is dispatched. A zero budget prevents the wrapped request
  from starting, and a success that arrives after the instant cannot escape
  as a successful operation. Deadline stages now advance at the actual policy
  admission and physical transport boundaries.
- Streaming total deadlines return promptly even when application response
  interceptors do not cooperate with cancellation. Late transport, quota, and
  stream-admission results are cancelled, refunded, or released. Session and
  endpoint request interceptors, token application, and request signers also
  stop their callback chains as soon as cancellation is observed.
- First-event and idle-byte watchdog expirations participate in configured
  transient stream resume, while first-response and total deadlines remain
  terminal even when the general retry policy is enabled. Reconnect attempts
  stay within the existing attempt and total-time bounds.
- Physical attempt spans use their own monotonically increasing index, so
  authentication refresh replays and other repeated dispatches inside one
  retry decision are exported as distinct child attempts. Buffered attempts
  end when response collection completes, before decoding and policy
  post-processing; they retain their HTTP status and successful transport
  outcome even when later decoding fails. Streaming attempts remain open past
  response headers until the stream itself terminates.
- Managed-upload retries compare the supplied HTTP method with the original
  case-sensitive token exactly and reject case-only substitutions before
  starting a replacement task.
- Upload retries leave terminal-retention accounting before becoming active,
  remain addressable by manager controls while running, and honor caller
  cancellation before creating or resuming another system upload task.
- Buffered requests publish one authoritative terminal lifecycle outcome only
  after decoding completes. Retried attempts no longer terminate logical spans,
  and final non-cancellation failures retain guaranteed event admission under
  partition saturation.
- Circuit-breaker idle cleanup retains open and half-open safety state, so a
  long-running probe or delayed follow-up cannot silently reopen unrestricted
  traffic after the five-minute closed-state reclamation interval.
- Advanced rate-limit scope reclamation now treats committed transports as
  active leases until a response or terminal transport error arrives, ensuring
  late `Retry-After` and RateLimit feedback cannot be discarded after origin
  churn.
- Zero-duration operation deadlines establish their initial request-preparation
  stage before racing request and timer tasks, eliminating schedule-dependent
  `.unknown` deadline diagnostics under coverage instrumentation.
- Origin-scoped admission, quota, redirect, and circuit-breaker keys now
  canonicalize scheme and host casing, implicit default ports, and IPv6
  authority formatting before comparing or allocating state.
- Request admission enforces the origin registry bound on immediate grants and
  lets an origin with free capacity bypass waiters blocked only by another
  origin's per-scope cap.
- Advanced rate limiting rejects non-finite, zero-refill, and impossible-cost
  configurations without trapping or waiting forever. Reservations are
  rechecked when transport actually dispatches, and fully replenished inactive
  scopes can be reclaimed without increasing quota. Scopes with suspended
  reserve calls remain retained until every waiter exits.
- Half-open circuit-breaker probes are attempt-owned. Stale outcomes and local
  pre-transport failures cannot consume or strand another request's probe.
- Streaming total deadlines include request authentication/interceptors,
  rate-limit and stream-slot waits, response interceptors, reconnect delays,
  monitor snapshot/change waits, and backpressured output delivery. A stream
  slot is acquired before opening the URLSession byte transport.
- Concurrent upload starts reserve tracked-task capacity before actor
  suspension; new uploads, background restoration, and completion adoption
  share the same bounded accounting.
- Span-buffer policy values remain positive after public mutation, preventing
  zero-sized drain batches, and request terminal events are guaranteed through
  saturated partition and observer queues so span state cannot be stranded.
- Resumable uploads stop before server work when already cancelled, preserve
  hash-to-byte identity if the caller replaces the source path, remove private
  snapshots on every terminal path, and do not report a completed remote
  finalize as failed solely because local checkpoint cleanup failed.

### Added — core and companion contracts

- `NetworkSnapshot` now reports Low Data Mode, expensive-path, DNS, IPv4,
  IPv6, and typed unsatisfied-reason state. `NetworkMonitoring.snapshots()`
  provides a latest-state stream that replays the current snapshot when one is
  available.
- `WebSocketMessageCodec`, `JSONWebSocketMessageCodec`, and the lazy
  `WebSocketDecodedMessages` sequence add typed application-message send and
  receive paths without introducing another relay task or message buffer.
- The new `InnoNetworkUpload` product adds file-backed foreground and
  background uploads with pre-registered progress streams, system-task
  restoration, bounded response capture, and `AnyResponseDecoder` integration.
  Background requests reject redirect-sensitive authorization and cookie
  headers because Foundation cannot expose every background redirect hop.
- `RefreshTokenPolicy` can now resolve an `AuthenticationRealm` per request.
  Refresh single-flight state, generations, and failure cooldowns are isolated
  by realm while the original single-token initializer keeps its behavior.
- `SemanticNetworkEventAdapter` maps lifecycle events to vendor-neutral HTTP
  semantic attributes without adding an exporter SDK dependency.
- Experimental `RateLimitExecutionPolicy` adds cancellation-aware fixed-window
  request pacing around each transport attempt, including retries.
- The root `InnoNetwork` product now owns the operation-first client,
  value-only failure taxonomy, secure configuration façade, bounded companion
  transfer, retry execution, and URL-validation contracts.

### Fixed

- Conditional cache revalidation now validates and emits `If-Modified-Since`
  for `Last-Modified` entries, including persistent-cache reopen and dual
  validator paths. Malformed dates are never replayed as request headers.
- Restored background uploads that are still suspended now resume only after
  URL and sensitive-header admission succeeds. Upload shutdown also stops
  waiting after a bounded internal invalidation deadline if Foundation does
  not deliver its session-invalidated callback; repeated shutdown remains
  idempotent.

### Changed

- `@APIDefinition(method:path:auth:)`, the default-enabled `Macros` package
  trait, and the `traits: []` opt-out are promoted to Stable. Existing accepted
  endpoint declarations and their generated method, path, authentication,
  conformance, and payload-witness meaning are protected throughout 6.x;
  diagnostic prose and generated-source formatting remain non-contractual.
- The `InnoNetworkNext` preview product was removed after its declarations
  were promoted into the root module. Existing type names remain unchanged.
- The HLS products (`InnoNetworkHLS`, `InnoNetworkHLSLive`,
  `InnoNetworkHLSAVFoundation`, and `InnoNetworkHLSAudio`) moved to the
  independently versioned InnoStream package without changing their product
  or module names.

## [5.1.0] - 2026-09-03

### Fixed

- Xcode 26 once again builds and tests the package by compiling the
  `InnoNetworkHLSAudio` product as an empty compatibility module;
  the actual decoded-audio and full-mix declarations remain validated with
  Xcode 27 and Swift 6.4 in required CI, release, and DocC lanes.
- The local release preflight now isolates Swift-package `xcodebuild` actions
  from co-located Xcode projects and workspaces so unrelated generated files
  cannot shadow the `InnoNetwork-Package` scheme.
- `HLSFairPlaySession` now compiles at the package's watchOS 9 floor by
  excluding its stored-asset overload together with the storage and offline
  readiness types that are intentionally unavailable on watchOS. Remote HTTPS
  FairPlay asset attachment remains available there.

### Added

- `HLSPlaybackHealthAnalyzer.ingest(_:)` accepts sequenced metric deliveries
  and reports their cumulative bounded-buffer loss through
  `HLSPlaybackHealthSnapshot.droppedMetricEventCount` without treating
  diagnostic backpressure as playback impairment.
- `HLSPlaybackMetrics.sequencedEvents()` wraps the existing URL-free playback
  metrics in a zero-based delivery sequence, allowing bounded-stream consumers
  to measure initial and subsequent event loss without an unbounded side
  channel.
- `HLSPlaybackMetrics.rateChangeEvents()` preserves finite previous/current
  rates, URL-free selected-variant bitrates, and typed rate-change, stall, seek
  start, or seek-completion reasons without expanding the existing general
  metric event shape.
- `HLSPlaybackMetrics.readinessEvents()` exposes bounded, URL-free selected
  variant bitrates and loaded-buffer snapshots for both initial and subsequent
  likely-to-keep-up events, without expanding the existing general metric
  event shape.
- `HLSPlaybackMetrics.variantSwitchEvents()` adds URL-free source and
  destination bitrate metrics for HLS variant switches. Version 26 systems
  also expose bounded, grammar-validated `STABLE-RENDITION-ID` values for the
  selected video, audio, and subtitle renditions without exposing their
  playlist URLs. Detailed startup and switch metrics also retain a shared,
  URL-free buffer snapshot with exact reported counts and at most 256 valid
  loaded time ranges; startup metrics include the selected variant bitrate.
  The existing general metric stream remains unchanged.
- `HLSPlaybackMetrics.startupEvents()` exposes the URL-free playlist,
  media-segment, and content-key request events that AVFoundation correlates
  with initial likely-to-keep-up. Counts remain exact when chronological
  request details exceed the caller-controlled bounded retention limit, and
  the existing general metric stream remains behaviorally unchanged.
- iOS 27 streaming-only `HLSFairPlaySession` instances can opt into FairPlay
  advisory keys and create a policy-matched `HLSFairPlayStreamingKeyWorkflow`.
  Cached advisory-key hits bypass license transport and response submission
  with a typed `fulfilledByAdvisoryKey` event; existing sessions remain
  non-advisory by default, and unsupported environments fail before delegate
  installation.
- `HLSFairPlaySession` can assign an opaque `HLSFairPlayAssetID` while it
  creates online or stored assets, then classify version 26 content-key
  requests as having no recipient, attached to a known asset, or initiated by
  an unrecognized recipient. The mapping exposes neither native recipients
  nor asset URLs and fails typed when an active identifier is reused.
- `HLSAssetDownloadEvent.variantSelection` exposes AVFoundation's chosen
  download variants before transfer progress. The replayable snapshot retains
  at most 64 URL-free bitrate and media-kind summaries plus the pre-truncation
  count; native variants and their media-playlist URLs remain private.
- FairPlay streaming and persistent-key acquisitions can opt into version 26
  anonymized device-ID randomization through
  `HLSFairPlayDeviceIdentifierPolicy`. The default preserves AVFoundation's
  existing behavior; unsupported systems and non-16-byte app-generated seeds
  fail with typed, localized errors before SPC generation.
- `HLSAssetDownloadSummary` exposes AVFoundation's version 26 offline HLS
  download summary through the existing bounded task event stream. Counts,
  downloaded bytes, finite duration, error presence, and at most 64 selected
  variant summaries cross the public boundary; URLs, task metrics, native
  objects, and underlying errors remain private. Earlier systems retain the
  existing event sequence without emitting a summary.
- `InnoNetworkHLSAVFoundation` adds a bounded streaming FairPlay key workflow
  for both initial and renewing requests, with typed response-submitted,
  response-accepted, retry, and value-redacted failure events. Downloaded
  `.movpkg` references can now be attached to a recreated FairPlay session for
  offline playback. An isolated, opt-in physical-iOS acceptance package
  requires SPC v3, actual KSM responses, AVFoundation success callbacks, and a
  protected download/reopen/playback cycle whose reopened store is paired with
  a rejecting transport. Certificates, credentials, authorization, KSM
  policy, and production key storage remain application-owned.
- `HLSOfflineAssetInspector` distinguishes missing, invalid, unrecognized,
  incomplete, and offline-playable AVFoundation `.movpkg` references. Its
  bounded `Sendable` snapshot includes the media choices and safe language
  tags that `AVAssetCache` reports as cached, plus typed Custom Media Selection
  coverage on version 26 systems. Inspection preserves task cancellation,
  opens only the stored file URL, and leaves package bytes and FairPlay key
  validity application-owned.
- `HLSIntegratedTimelineMonitor` adds a read-only bridge for AVFoundation's
  primary and interstitial playback timeline on macOS 15, iOS and tvOS 18,
  watchOS 11, and visionOS 2. Bounded `Sendable` snapshots preserve source and
  integrated ranges, loaded ranges, current-segment identity, and typed change
  reasons without exposing player items, assets, URLs, attributes, or response
  bodies. Each subscriber receives sampled playhead changes plus native
  schedule invalidations through an independently cancellable newest-value
  buffer.
- `HLSTimedMetadataMonitor` adds an allowlist-first
  `AVPlayerItemMetadataOutput` bridge. Identifier-only safe defaults load no
  values; explicit text, number, and date fields map into bounded `Sendable`
  events with sequence-flush and callback-overflow signals. Raw data, URL
  objects, underlying load errors, non-finite numbers, unsafe identifiers, and
  oversized text or language values do not cross the public boundary.
- `InnoNetworkHLSAudio` adds a version 27-only, optional decoded-PCM
  companion around `AVPlayerItemSampleBufferOutput`. It validates linear PCM
  requests, offers a concise Float32 configuration, preserves marker and
  sequence-restart metadata in typed `Sendable` samples, allows only one
  demand-driven read, and offers an optional non-prefetching sequence that
  paces read admission against the player-item clock with a bounded lead.
  On macOS, iOS, tvOS, and visionOS it also offers an exclusive, preferred-
  format full-mix processing tap with explicit real-time callbacks and safe,
  terminal detachment that preserves an application replacement audio mix.
  Player ownership, audio conversion, processing, storage, UI, and protected-
  content policy remain with the application; FairPlay audio is unavailable
  to the system processing tap.
- `HLSPlaybackAssetConfigurator` enables AVFoundation-managed CMCD request
  headers on caller-owned URL assets and reports unsupported operating systems
  (including watchOS, which has no asset resource-loader API) without exposing
  or generating transport header values itself.
- Apple interstitial metadata now types `X-CONTENT-MAY-VARY`, preserving its
  coordinated-playback guarantee while treating missing or future values as
  content that may vary, as required by the current HLS draft.
- HLS Media Characteristic tags now expose an extensible value type plus
  generated and translated conveniences. An opt-in subtitle provenance policy
  composes exclusion and preference with existing language, name, and default
  selection. Offline packages apply the same policy and preserve the exact
  typed characteristics after manifest reopening.
- Content Steering now applies an app-tunable, session-scoped pathway health
  policy to VOD, offline-package, and live resolution. Consecutive failures
  temporarily penalize a pathway, compatible alternatives remain reusable,
  and cooldown expiry permits deterministic re-entry. Value-redacted health
  snapshots expose attempts, success rate, availability, and typed selection-
  reason counts without copying request URLs, headers, or query values.
- `HLSPlaybackConfigurator` applies an immutable, value-typed command to a
  caller-owned `AVPlayerItem`. It configures variant and expensive-network
  limits, live-edge offset, server interstitial handling, and validated media
  commands without taking over player lifecycle. Version 26 systems use
  native Custom Media Selection Schemes; earlier systems deterministically
  match BCP 47 language and authored media characteristics.
- `HLSInterstitialPlaybackMonitor` exposes the caller-owned player's
  interstitial schedule, current event, asset-list status, system skip state,
  and terminal lifecycle as bounded, cancellation-safe `Sendable` events. The
  read-only bridge redacts asset URLs, response bodies, custom attributes, and
  underlying errors while AVFoundation retains schedule and skip-control
  ownership.
- `InnoNetworkHLSLive` adds an optional live-presentation reload companion.
  It accepts direct media or multivariant entry URLs, performs deterministic
  variant and Content Steering selection, preserves parent variable imports,
  and exposes selected variant, pathway, and rendition metadata on each
  snapshot. Compatible stable-variant pathways recover failed reloads, using
  rendition reports for bounded LL-HLS tune-in. It negotiates blocking reload
  and delta updates from typed server-control metadata, reconstructs skipped
  segments and Date Ranges by media sequence, falls back once to a query-clean
  full reload when history is unavailable, disables HTTP caching for every
  reload, and closes its bounded-memory snapshot stream at `EXT-X-ENDLIST`.
  Valid HTTP `Date`, `Age`, and `Last-Modified` metadata now becomes typed,
  value-only freshness evidence on each snapshot. The pure health analyzer
  reports tunable stale-response degradation and risk without exposing raw
  header strings or changing reload policy.
  Reload requests retain the shared typed request-policy, URL-admission,
  redirect, body-boundary, and value-redacted pathway-observation behavior.
- LL-HLS initial tune-in now follows the HLS 2nd Edition CDN algorithm when a
  cache supplies `Age`: it estimates a newer `_HLS_msn`/`_HLS_part` from
  `TARGETDURATION` and `PART-TARGET`, includes the subsecond safety margin,
  removes stale `_HLS_*` directives from the full entry request while
  retaining other query items, and validates each response before replacing
  the latest snapshot. A
  dedicated pack bounds or disables the best-effort additional requests.
- Media `EXT-X-KEY` state is now isolated by `KEYFORMAT`. Identity-format
  AES-128 remains downloadable when FairPlay or another packaged-key
  alternative appears before or after it, while resources that had only an
  unsupported format remain typed failures and `METHOD=NONE` clears every
  active alternative.
- LL-HLS `PART`, `MAP`, and resource-preload contexts now use the same
  `KEYFORMAT`-isolated key state as complete media resources. Identity AES-128
  selection is declaration-order independent, while every context freezes the
  active key at its own playlist boundary.
- VOD and offline-package transfers can opt into bounded identity AES-128
  `EXT-X-SESSION-KEY` preloading through `HLSTransferPack`. Up to four keys
  overlap media-playlist resolution, only selected-media keys are awaited and
  reused, unused work is cancelled, and failed single-attempt speculation
  falls back to the configured demand retry path. `prepare()` remains key-I/O
  free.
- `HLSLiveDVRRecorder` captures complete live TS or fMP4 segments into a
  bounded, URL-free local VOD package. It supports record-from-now and
  current-window starts, exact byte-range validation, progress events,
  in-process plus cross-process destination exclusion, and atomic commit.
  An opt-in bounded preload pack speculatively fetches clear `PART` and `MAP`
  hints, reuses bytes only after exact range and presentation-context
  confirmation, and otherwise falls back to the ordinary DVR transfer path.
  Progress and committed receipts expose separate, value-redacted preload
  request, completion, confirmation, reuse, miss, failure, cancellation,
  discard, and byte counters for partial segments and initialization maps.
  Fragmented MP4 DVR now preserves initialization-map rotation across primary
  and external rendition tracks, deduplicates repeated maps, emits local map
  boundaries per segment, and resumes both legacy single-map and new multi-map
  checkpoints.
  Complete `EXT-X-GAP` entries now retain primary and external-rendition
  timelines without requesting or synthesizing unavailable media. Primary
  progress and receipts expose a gap count, recovery checkpoints preserve gap
  state, and retroactive availability changes fail explicitly.
  `HLSLiveDVRRetentionPolicy` now offers opt-in rolling-window retention with
  complete-prefix eviction across primary media, external renditions, gaps,
  and rotated fMP4 maps. Durable checkpoints publish the replacement suffix
  before old files are reclaimed, recovery preserves cumulative typed eviction
  statistics, and the existing stop-at-limit behavior remains the default.
  Controllable recordings can now capture the next coherent complete-segment
  boundary as an independent, atomically published local VOD package without
  stopping ingestion. Snapshot publication stays isolated from rolling
  eviction and the final destination, outstanding requests are bounded to eight,
  and caller cancellation or snapshot-only storage failure does not cancel the
  recording.
  Encrypted
  media, external timeline resources, missing or retroactively changed
  initialization maps, and lost live-window history still fail without
  exposing a partial package.
- `HLSExternalResourceResolver` resolves inline or bounded remote
  `EXT-X-SESSION-DATA` plus Apple interstitial `ASSETS` JSON. Typed request
  purposes let authentication distinguish Session Data from asset lists;
  finite byte, asset-count, and timeout boundaries precede JSON validation,
  while direct interstitial assets require no network request.
- Apple `_hls.localized-rendition-names` Session Data now resolves into a
  bounded typed catalog. Primary-language translations match ordered locale
  preferences and fall back to the authored `EXT-X-MEDIA` name, while name
  decoration remains application- or AVKit-owned.
- Apple `com.apple.hls.chapters` Session Data now resolves into bounded typed
  chapters, localized titles, admitted image references, and recursive
  metadata values. Omitted durations follow source order, image references use
  the final redirected JSON URL, and explicit chapter/entry/depth limits reject
  malformed or excessive documents before they reach application code. The
  catalog also exposes authored title languages, preferred-language title and
  image-category selection, and overlap-aware active chapters for player UI.
- Date Range preload resources and `com.apple.hls.daterange-schedule` JSON are
  typed and opt-in. Matching preloaded bytes avoid a duplicate schedule
  request; nested schedules preserve server order while enforcing parent
  bounds, cue semantics, playlist-wide identifier uniqueness, live-join
  offsets, and finite byte, entry-count, and depth limits.
- `EXT-X-PRELOAD-HINT:TYPE=KEY` now exposes method, key-format, format-version,
  range, and estimated first-use metadata. The live companion accepts an
  opt-in application key preloader and spreads one callback across the
  projected first-use window without requesting or storing key bytes itself.
- `_hls.media-presentation-settings` Session Data now resolves into a bounded
  Custom Media Selection Scheme. Typed selectors, localized setting names,
  language decorations, and deterministic language/selector-priority matching
  let applications build custom rendition controls without parsing JSON or
  raw `EXT-X-MEDIA` attributes.
- HLS release validation now pins embedded media fixtures by SHA-256 and
  container structure, runs deterministic parser mutations, rejects
  quadratic large-playlist scaling, and repeats live-stream plus
  AVFoundation event-delivery races. The bounded release shard inventory now
  includes all four HLS test products. A checked-in audio fragmented-MP4
  fixture and ephemeral loopback server now prove real `AVPlayer` playback and
  decoded PCM delivery on supported hosts. A fail-closed full-release gate
  validates the pinned MPEG-TS, video fragmented-MP4, and audio fragmented-MP4
  fixtures with Apple's separately installed Media Stream Validator and HLS
  Report, rejects validator errors and report `Must Fix` findings, and retains
  diagnostic artifacts.

- `InnoNetworkHLSAVFoundation` adds an optional native companion for
  system-managed HLS persistence. It owns a reconnectable
  `AVAssetDownloadURLSession`, restores tasks by a caller-stable background
  identifier, exposes bounded event streams plus pause/resume/cancel controls,
  and hands background completion back to the host application. A synchronous
  main-actor configuration closure covers media selection without crossing a
  non-`Sendable` AVFoundation boundary. A bounded, versioned Codable library
  groups validated `.movpkg` references without taking metadata-persistence
  ownership. `HLSFairPlaySession` retains the application key delegate,
  validates and attaches assets before loading, and exposes explicit detach
  and expiration while SPC/CKC transport and persistent-key storage remain
  application-owned. HTTPS admission, optional app-group storage, artwork
  bounds, duplicate-session rejection, and invalidation-safe lifecycle gates
  make the platform limitations explicit. The companion also bridges
  `AVPlayerItem.allMetrics()` into bounded, independently cancellable playback
  streams whose typed events remove URLs, headers, session identifiers, task
  metrics, arbitrary error values, and non-finite measurements.
  `HLSPlaybackHealthAnalyzer` deterministically reduces those delivered events
  into bounded rolling counters, stable diagnostic issues, and
  healthy/degraded/critical snapshots without taking observation, UI, or
  alerting ownership.
  `HLSFairPlayPersistentKeyWorkflow` adds a bounded stored-key-first
  restore-or-create path with app-injected license transport and secure
  storage, typed value-redacted failures, cancellation preservation, updated
  key forwarding, and no library-owned credentials, Keychain schema, or key
  files.

- `InnoNetworkHLS` adds an optional companion product with bounded playlist
  resolution, explicit quality/bandwidth variant policies, browser-free VOD
  segment download, ordered TS or fragmented-MP4 assembly events, caller-
  injected transport policy, per-resource and whole-download byte budgets,
  required/best-effort/disabled destination-capacity policy, observable core
  retry-policy backoff, explicit indeterminate progress, bounded parallel
  prefetch, stable error codes with preserved underlying transport context,
  event-stream and one-shot download surfaces, and exclusive destination
  commits. Single-file capability validation rejects discontinuities, gaps,
  I-frame-only playlists, and multiple initialization sections before media
  transfer. Byte-range and CMAF resources use exact partial-response validation
  and bounded contiguous-range coalescing. Destination-scoped checkpoints
  resume interrupted VODs at durable resource boundaries, while shared
  write-time capacity reservations prevent parallel staging and assembly from
  overcommitting the configured free-space floor. Real MPEG-TS and
  fragmented-MP4 fixtures verify AVFoundation readability. Bundle the matching
  disk-space Required Reason API privacy manifest. Multivariant parsing now
  exposes typed audio/subtitle renditions and codec, frame-rate, subtitle-group,
  and video-range metadata; deterministic rendition selection and an opaque
  playback-capabilities pack support language- and device-aware planning.
  Advisory preparation snapshots expose the selected media plan without
  creating files, while committed receipts report the output size, container,
  selected variant, and resumed transfer count. A multi-rendition offline
  package path now preserves the selected primary stream plus explicit
  external audio and subtitle renditions as separate local playlists and
  resources. It rewrites byte ranges to complete local files, generates a
  local multivariant entry playlist and URL-free manifest, enforces one shared
  media-byte budget, bounds external rendition fan-out per kind, and atomically
  commits or removes the complete directory. Both download paths now combine
  their in-process destination registry with a crash-safe OS advisory lock so
  app, extension, and helper processes sharing a container fail fast with
  `destinationInUse` instead of writing the same destination concurrently.
  Identity-format `METHOD=AES-128` VOD resources now use exact 16-byte key
  responses plus explicit or media-sequence-derived IVs for streaming
  AES-CBC/PKCS#7 decryption before assembly. Keys remain memory-only, key
  fingerprints invalidate stale resume boundaries, encrypted byte ranges keep
  independent IV boundaries, and localized offline playlists remove source
  key declarations. SAMPLE-AES and FairPlay key formats remain typed
  unsupported cases.
- HLS transport customization now has a purpose-aware
  `HLSRequestPolicy`. Entry and media playlists, media resources, AES-128 keys,
  and Content Steering manifests receive typed request contexts without URL
  suffix inference. Optional HLS request observers receive only request IDs,
  purpose, resource/retry indexes, HTTP status, and stable failure
  classifications; URLs, headers, query values, bodies, and arbitrary error
  messages are absent by construction. Existing untyped request adapters
  remain source-compatible.
- `InnoNetworkHLS` offline packages now use manifest schema 3 with exact file
  membership, byte counts, and streaming SHA-256 integrity records.
  `HLSOfflinePackageStore` reopens committed packages as receipts and rejects
  traversal, symbolic links, missing or unreferenced files, malformed local
  playlists, checksum mismatches, and unknown schemas. Schema 1/2 packages
  remain readable with structural validation; checksums detect corruption but
  are not an authenticity signature.
- Offline package downloads now default to destination-scoped automatic resume.
  Each completed resource receives a constant-size durable checkpoint, retained
  files are checksum-validated before reuse, and any source, playlist identity,
  rendition, resource, HTTP validator, or AES-key-plan change restarts cleanly.
  `HLSOfflinePackageStoragePack` accepts `.disabled`, receipts report the reused
  transfer count, and only the complete package directory remains public.
- `InnoNetworkHLS` now exposes HLS 2nd Edition selection metadata including
  playlist protocol version and independent-segment signaling, video and
  closed-caption renditions, stable rendition/variant IDs, associated
  languages, accessibility characteristics, audio channel/bit-depth/sample-
  rate hints, author scores, supplemental codecs, and pathway IDs. Attribute
  lists reject duplicate or malformed fields. Offline package manifests
  preserve applicable rendition and variant metadata without retaining source
  URLs.
- HLS 2nd Edition draft-22 inspection now exposes media target duration,
  media/discontinuity sequences, `EVENT`/`VOD` mutability, applied
  `EXT-X-BITRATE` values, and typed variant HDCP, allowed content-protection,
  and required video-layout metadata. Content Steering clones and offline
  package manifests preserve the new variant constraints. Apple authoring
  inspection additionally checks TLS, frame rate, mixed-range declarations,
  score consistency, caption language, steered identity, and LL-HLS
  program-date-time/partial hold-back guidance.
- HLS playlist resolution now supports bounded HLS 2nd Edition
  `EXT-X-DEFINE` substitution across URI, quoted-string, and hexadecimal
  values. Explicit media-playlist imports receive only variables declared by
  their multivariant parent, `QUERYPARAM` reads the final redirected playlist
  URL, protocol compatibility is enforced, and offline packages remove
  definitions and signed values from persisted playlists.
- HLS multivariant resolution now executes bounded Content Steering manifests,
  including TTL and reload caching, initial-pathway fallback, ordered pathway
  failover, data URLs, and VERSION 1 pathway cloning with host, query, stable-
  variant, and stable-rendition URI replacement. Both single-file and offline
  planners share the same steering catalog; offline steering additionally
  rejects pathway sets that cannot prove stable variant and rendition identity.
- Single-file HLS downloads can now recover from a transient media-resource
  failure by lazily activating a lower-priority Content Steering pathway after
  normal retries are exhausted. Recovery requires stable variant identity and
  an equivalent resource plan, shares concurrent pathway activation, can be
  disabled independently, and emits value-redacted typed decision events.
- `InnoNetworkHLSAVFoundation` now provides validated, Codable `.movpkg`
  references and an actor-isolated storage lifecycle surface for availability,
  automatic-purge policy, and idempotent removal. Policy calls fail safely in
  unidentified host processes and removal rejects symbolic-link packages.
- Playlist resolution and inspection now expose typed Low-Latency HLS server
  control, partial segments, preload hints, rendition reports, and delta
  updates. Cross-field timing/range/version rules are validated, while
  resource-bearing LL-HLS tags explicitly block persistence paths that do not
  retain them.
- Playlist inspection now accepts an opt-in
  `HLSPlaylistInspectionPack.appleAuthoring` profile. It emits line-addressable
  advisory findings for target duration, independent segments, variant
  ordering, codecs, average bandwidth, resolution, and protocol versions while
  keeping runtime capability decisions separate.
- Multivariant parsing now exposes typed `EXT-X-SESSION-DATA` and
  `EXT-X-SESSION-KEY` metadata with language-aware identity, resolved resource
  URLs, key formats, versions, and IVs. Playlist inspection never fetches key
  bytes, and diagnostics remain value-redacted.
- Low-Latency HLS relationship checks now follow feature-specific
  compatibility versions, require valid skip/hold-back bounds, enforce partial
  duration exceptions and VOD preload constraints, and accept advisory or
  inherited rendition-report forms without over-rejecting valid playlists.
- HLS multivariant parsing now exposes `EXT-X-I-FRAME-STREAM-INF` entries as a
  separate trick-play variant collection. Content Steering clones and fails
  over those variants with the regular pathway catalog. Offline rendition
  packs can opt into external VIDEO renditions and I-frame-only playlists,
  including alternative I-frame video groups; generated package indexes,
  durable resume plans, schema 3 manifests, reopen validation, preparation,
  and receipts preserve the selected layout. Raw single-file assembly still
  rejects I-frame-only media.
- HLS playlist inspection now returns value-redacted structured diagnostics
  with stable codes, severity, operation scope, and optional one-based source
  lines. Callers can distinguish document validity from raw single-file and
  offline-package capability without copying source URLs, attributes, or signed
  query values into diagnostic payloads.
- HLS terminal failures now match the core client's diagnostic ergonomics:
  English and Korean descriptions, actionable recovery suggestions,
  conservative retry hints, and user-visibility guidance are available from
  `HLSDownloadError` and its `NSError` bridge. AVFoundation session admission
  and lifecycle failures provide the same localized recovery guidance and a
  narrow retry hint for transient task-creation failure.

## [5.0.0] - 2026-07-21

### Breaking

- `DefaultNetworkClient.stream(_:)` and `stream(_:bufferingPolicy:)` now return
  `StreamingOutputSequence`, whose iterator uses typed
  `throws(NetworkError)`, instead of exposing the standard library's
  `AsyncThrowingStream<Output, Error>` failure erasure.
- `WebSocketManager.send(_:message:)`, `send(_:string:)`, and `ping(_:)` use
  typed throws: `async throws(WebSocketError)`. Transport failures that
  previously escaped `send` as raw `URLError` values are now funnelled
  through the shared error mapper, and lifecycle-gate cancellation surfaces
  as `WebSocketError.cancelled` instead of `CancellationError`, matching the
  core client's `throws(NetworkError)` contract.
- `NetworkClient` is request-only. Multipart execution moves to the independent
  `UploadNetworkClient` capability; `DefaultNetworkClient` and
  `StubNetworkClient` conform to both. Existentials that invoke `upload` must
  depend on `any UploadNetworkClient`, or on the composition only when they
  genuinely consume both capabilities.
- `ConcurrencyTokenBucket` is package-owned. Configure bounded transport
  concurrency with `ConcurrencyLimitExecutionPolicy(maxConcurrent:)`; reuse
  the same policy value across configurations when clients should share one
  cap. This removes the unsafe public acquire/release pairing surface while
  preserving FIFO admission and cancellation behavior.
- `NetworkConfiguration.recommendedForProduction(baseURL:)` is removed. Start
  with `safeDefaults(baseURL:)` and add only server-approved policies through
  the named `advanced(...)` packs.
- Configuration-pack stored properties are no longer public mutable surface;
  construct immutable packs through their named initializers. The package-only
  `NoOpNetworkLogger`, redirect sensitive-header set, and diagnostic URL helper
  also leave the public contract. Generated-client SPI executables inherit
  logger and empty-interceptor defaults when those witnesses are omitted.
- HMAC, JWT bearer, correlation-ID, and W3C trace interceptors now expose only
  their construction and protocol behavior; constructor-captured fields are
  implementation state rather than duplicate read-only API. WebSocket close
  handshake and automatic-reconnect flags are likewise manager-owned runtime
  state; observe `WebSocketTask.state`, errors, close disposition, and reconnect
  counters instead.
- Download and WebSocket advanced configuration now use immutable thematic
  packs, matching Core. Their mutable `AdvancedBuilder` types are package-only;
  configuration values remain public read-only properties on the final
  configuration structs.
- The nested `Packages/InnoNetworkCodegen` package and `#endpoint` expression
  macro are removed. `@APIDefinition(method:path:auth:)` now comes from
  `import InnoNetwork`, requires an explicit `.anonymous` / `.optional` /
  `.required` `SessionAuthentication` choice, and requires
  `typealias APIResponse` on the annotated struct.
- Every buffered, multipart, streaming, OpenAPI, and macro-assisted endpoint
  now carries explicit `SessionAuthentication`. `.required` fails before
  transport if no refresh policy or usable token is available; manual endpoint
  definitions and generated execution adapters no longer inherit anonymous
  authentication implicitly.
- Public optional overloads of
  `EndpointPathEncoding.percentEncodedSegment(_:)` are removed. Unwrap optional
  path values and define their nil behavior before encoding.
- The raw-string `NetworkClient.request(_:method:tag:)` convenience is removed.
  Use a named macro-assisted or manual `APIDefinition` for catalog requests, or
  an `EndpointBuilder` with an explicit authentication choice for one-off and
  runtime-composed requests.
- `NetworkConfiguration.responseBodyLimit` is removed. Configure collection
  mode and its optional byte ceiling together with
  `ResponseBodyBufferingPolicy.streaming(maxBytes:)` or
  `.buffered(maxBytes:)`.
- The no-op
  `WebSocketManager.handleBackgroundSessionCompletion(_:completion:)` method
  is removed. WebSockets do not use Foundation background sessions; route
  download callbacks to `DownloadManager` and complete unrelated identifiers
  at the application boundary.
- `WebSocketConfiguration.sessionIdentifier` and the matching advanced
  builder field are removed. The value was never applied to the default
  foreground `URLSession` used by WebSockets and provided no isolation or
  restoration semantics.
- `DownloadConfiguration.default` and `WebSocketConfiguration.default` are
  removed because they duplicate `safeDefaults()`. Use the named factory when
  passing a configuration explicitly; `DownloadManager()` and
  `WebSocketManager()` keep their zero-argument defaults.
- `DownloadManager.make(configuration:)` is removed because it exactly
  forwards to the public throwing initializer. Use
  `DownloadManager(configuration:)` as the single construction path.
- `PersistentResponseCacheStatistics` construction is package-owned. Obtain
  authoritative snapshots from `await cache.statistics()`; the public
  properties remain readable for dashboards and back-pressure decisions.
- `CircuitBreakerOpenError` construction is package-owned because the built-in
  breaker alone produces it. Its public `errorDomain` and read-only fields stay
  available for diagnostics.
- The direct 21-parameter `WebSocketConfiguration` initializer is
  package-owned. Use `safeDefaults()` for the secure preset or the named packs
  accepted by `advanced(...)` for explicit tuning.
- `WebSocketTask` construction is package-owned. Obtain handles from
  `WebSocketManager.connect(url:subprotocols:)` or an accepted explicit retry
  so every task is registered with its owning manager.
- `HTTPMethod` is now an extensible, `RawRepresentable` value type. Standard
  methods remain static constants; custom methods use the failable
  `init(rawValue:)`, which accepts only nonempty RFC 9110 tokens. Code that
  exhaustively switched over the former enum must use semantic helpers or a
  default branch. Retry, redirect, cache, coalescing, and curl diagnostics
  preserve exact method-token case. URLSession-backed entry points fail before
  transport when Foundation would silently rewrite the requested spelling.
- `RequestExecutionNext.execute(_:)` is replaced by
  `RequestExecutionNext.execute()`. Request mutation belongs in a
  `RequestInterceptor`; execution policies can observe, short-circuit, or
  replay only the executor-owned request.
- The seven deprecated `NetworkConfiguration.with(...)` modifiers are removed.
  Compose `ResiliencePack`, `AuthPack`, `ObservabilityPack`, `CachePack`, and
  `TransportPack` through `NetworkConfiguration.advanced(...)`.
- The process-wide mutable `ResponseCacheHeaderPolicy` registry is removed.
  Pass proprietary identity headers through
  `CachePack(sensitiveHeaderNames:)` or
  `ResponseCacheKey(..., sensitiveHeaderNames:)`; built-in credential headers
  remain protected automatically.
- The unused public streaming resume-strategy protocol is removed. It had one
  conformer and no client injection point, so `StreamingResumePolicy` now keeps
  buffering compatibility as a package-owned validation detail without changing
  reconnect behavior.
- `URLSessionProtocol` is package-owned. Production clients inject a concrete
  Foundation `URLSession`; consumer tests import `InnoNetworkTestSupport` and
  keep passing `MockURLSession` or `VCRURLSession` through focused overloads.
- `StateReducer` and `StateReduction` are package implementation vocabulary,
  not public API. Adopters should own reducer types at their feature boundary.
- Redirect defaults deny HTTPS downgrade and every cross-origin proposal that
  retains an unsafe method. Other cross-origin hops strip every caller-prepared
  original header plus built-in and configured sensitive session headers.
  Signed requests reject every automatic redirect.
- Core, OpenAPI, download, and WebSocket entry points reject malformed,
  origin-changing, traversal-bearing, or insecure absolute URLs by default.
  Plain HTTP and WebSocket connections require their explicit configuration
  opt-ins.
- Body-dependent authentication uses `RequestSigner` and `RequestBody` after
  interceptors and refresh-token application. Signed requests bypass response
  caches, request coalescing, and URLSession cache storage.
- `WebSocketHandshakeRequestAdapter.adapt(_:)` is `async throws`; connection
  setup awaits adapter completion and revalidates the resulting request before
  opening a transport.
- `WebSocketManager.retry(_:)` returns an optional `WebSocketRetryResult` with
  a fresh task and bounded event stream. The stream is registered before the
  replacement transport resumes, the source task stays terminal, and automatic
  reconnect still preserves its task ID.
- Download presets now use secure foreground sessions. Process-independent
  continuation is the explicit `backgroundTransfersEnabled()` opt-in, and
  `DownloadTask` construction is manager-owned rather than publicly
  fabricatable. The direct 22-parameter `DownloadConfiguration` initializer is
  package-owned; use `safeDefaults(sessionIdentifier:)` or
  `advanced(sessionIdentifier:_:)`.

See [`docs/Migration-5.0.0.md`](docs/Migration-5.0.0.md) for before/after
examples and [`docs/releases/5.0.0.md`](docs/releases/5.0.0.md) for the
release summary.

### Added

- An independent `OpenAPIAdopterSmoke` package now executes an
  `OpenAPIRestOperation` through the public `InnoNetworkOpenAPI`, core, and
  test-support products in CI, release validation, and local preflight.
- `DownloadManager.cancelAll(matching:)` cancels only the downloads whose
  `download(url:to:tag:)` / `download(url:toDirectory:fileName:tag:)` start
  carried the given `CancellationTag`, mirroring the core client's grouped
  cancellation for per-screen teardown. Tags are runtime-scoped and not
  persisted; tasks restored from a background session carry no tag.
- `stream(_:)` and `stream(_:bufferingPolicy:)` now document a concrete
  failure-type contract: every failure the returned stream finishes with is a
  `NetworkError`, so `catch let error as NetworkError` is exhaustive. The
  channel stays declared as `any Error` only because the standard library
  constrains `AsyncThrowingStream` construction to that failure type.
- `DefaultNetworkClient(baseURL:)` creates the ordinary safe-default client
  without exposing configuration policy to small integrations.
- Typed one-off requests can start directly from
  `EndpointBuilder<Response>.get/post/put/patch/delete`; the existing
  `EndpointBuilder<EmptyResponse>.decoding(_:)` composition remains available.
- The root package's default `Macros` trait enables macro-assisted explicit
  endpoint structs. GET/HEAD `query` and POST/PUT/PATCH/DELETE `body` stored
  properties derive payload witnesses, while a complete manual `Parameter` +
  `parameters` pair remains authoritative. Fail-closed diagnostics reject
  incomplete, unsafe, traversal-bearing, or ambiguous declarations, and reject
  custom-method simple payload inference.
- Passing an unannotated endpoint struct to either `NetworkClient.request`
  overload now produces an actionable error requesting `@APIDefinition` or a
  manual conformance instead of a generic protocol-conformance diagnostic.
- Macro method and authentication arguments accept contextual, type-qualified,
  and module-qualified standard members. Recognized members are canonicalized
  before generation so aliases and caller-owned lookalike types cannot change
  the inferred payload or authentication contract. The macro implementation is
  split into argument, declaration, payload, and path components, and an
  independent consumer harness measures Core-only and 0/10/50/200-endpoint
  clean and incremental builds with both SwiftPM and Xcode.
- The public macro declaration's DocC now states those same accepted method and
  authentication spellings, and the docs contract fails if it regresses to the
  former contextual-only wording.
- Five-repeat SwiftPM and Xcode consumer-build baselines now cover Core-only
  and macro-enabled 0/10/50/200-endpoint profiles. Raw samples, provenance,
  medians, and phase completeness are committed and validated in CI, release,
  and local preflight without treating machine-specific absolute time as a
  portable failure threshold.
- Macro expansion is covered by an end-to-end test that executes the generated
  endpoint through `DefaultNetworkClient`, including path substitution, query
  encoding, explicit authentication, and response decoding.
- `RequestSigner` and `RequestBody` provide late, body-aware authentication
  after request encoding, interceptors, and refresh-token application. The
  HMAC, request-minted JWT, and AWS SigV4 reference implementations support
  stable data and file payloads through this contract.
- Release provenance validation now requires annotated unprefixed SemVer tags
  on `origin/main`, deterministic default-trait and core-only CycloneDX 1.5
  SBOMs, and signed benchmark/SBOM release artifacts.
- CI builds DocC for all eight public products and fails closed when core or
  macro coverage artifacts are missing, empty, or contain absolute
  source paths.
- `docs/public-docc-products.txt` now owns the ordered DocC product contract.
  Local preflight, release validation, and Pages publication require exactly
  one archive for every SwiftPM library product; fixture tests reject missing,
  duplicate, or package-divergent product declarations.
- `Scripts/run_local_release_preflight.sh` provides one pre-tag entry point for
  deterministic contracts, every consumer example, the OpenAPI generator, and
  bounded tests. Its `--full` mode also generates coverage and both SBOM
  profiles, enforces the 20% benchmark guards, verifies all eight public DocC
  archives, and builds macOS, iOS, tvOS, watchOS, and visionOS locally.
- `Scripts/build_consumer_examples.sh` is now the shared CI, release, and local
  builder for every independent `Examples/*/Package.swift`. New examples are
  discovered automatically after their deployment floors pass validation,
  instead of requiring duplicated workflow step updates.
- `Benchmarks/guarded-benchmarks.txt` is the reviewed source of truth for the
  protected performance set. A shared runner injects that ordered set into CI,
  scheduled/manual benchmarks, release validation, contributor docs, and the
  local preflight, eliminating five repeated CLI declarations. The contract
  fails closed when a consumer bypasses the runner or a guard is absent from
  the default baseline.
- CI and release validation now cross-compile every public library product for
  the declared tvOS, watchOS, and visionOS device SDKs at the package's
  deployment floors as required gates. Every independent example manifest is
  checked against the same floors, its consumer smoke target builds on the
  host, generalized macro compile-failure fixtures run, and dependency review
  failures remain fail-closed in the workflow.
- `Scripts/check_apple_platform_build_contract.py` derives all five deployment
  floors from `Package.swift` and rejects CI, release, local-preflight, or
  cross-build-helper destinations and target triples that drift from them.
- The root `Package.resolved` is tracked as the repository's reproducible
  dependency input. CI rejects lock drift and deletion/untracked recreation;
  independent example and tool lock files remain ignored. Main and PR
  dependency submission now share a strict `Package.resolved` converter, and
  every `main` SHA receives a baseline snapshot while release CycloneDX
  generation remains independent. A privileged
  `workflow_run` follow-up checks out only trusted main code, reads the exact PR
  head lockfile as bounded data, and never executes PR code; this also covers
  Dependabot without granting the ordinary PR workflow write access. The
  read-only `Dependency Review` job requires a present, empty snapshot-warning
  header before review, so a missing Swift snapshot can no longer pass as an
  empty false green. Same-version revision substitutions are rejected before
  submission instead of disappearing from the version-based dependency diff.

### Fixed

- Persistent-cache best-effort maintenance failures now emit privacy-redacted
  OSLog diagnostics with a stable operation label. Cache hits and invalidation
  remain non-throwing, and no new public observability surface is introduced.
- Explicit shutdown now finishes accepted event-metrics input, drains pending
  reports, and stops periodic snapshot work for `DefaultNetworkClient`,
  `DownloadManager`, and `WebSocketManager`, even when callers retain the
  owning object after shutdown returns.
- An empty streaming event ID now performs the documented cursor reset and
  permits the next resume attempt without a `Last-Event-ID` header. Invalid
  cursor values still disable resume for the current attempt.
- Bounded file-upload responses now collect through the same chunk-granular
  transport bridge as inline requests, replacing byte-wise
  `URLSession.AsyncBytes` iteration on the upload path. The file body still
  streams from disk without loading into memory, and framing validation,
  redirect, and trust behavior are unchanged.
- The default `.streaming` response buffering policy now collects bodies
  through a chunk-granular, delegate-driven transport bridge instead of
  iterating `URLSession.AsyncBytes` one byte per call. Byte-wise iteration
  crossed Foundation's resilience boundary once per byte and measured well
  under 1 MiB/s; the chunked bridge collects the same bounded body at
  transport speed (measured ~2.5 GiB/s end to end) while enforcing the byte
  ceiling incrementally inside the transport, so buffered memory stays
  bounded regardless of consumer pacing. Package-owned test transport
  implementations keep the byte-wise fallback. A
  `client/streaming-collect-1mib` benchmark pins the collection path.
- `InnoNetworkClientTransportError` now conforms to `Sendable` and
  `LocalizedError`, matching every other public error type in the package.
  Transport failures can cross isolation boundaries under Swift 6 strict
  checking, and `localizedDescription` carries the transport diagnostic
  instead of the generic Foundation fallback.
- `@APIDefinition` path placeholders whose property typealiases resolve to
  Optional now fail with targeted unwrap-and-define-nil-behavior guidance
  instead of exposing the generated path encoder's generic constraint error.
- Core URLSession transports now suppress every
  `URLSessionConfiguration.httpAdditionalHeaders` value on cross-origin
  redirects. Foundation otherwise re-injected session defaults after the
  redirect policy removed them; same-origin redirects continue to receive the
  configured values.
- `InnoNetworkClientTransport` now applies the default redirect policy and URL
  admission to every generated-client redirect hop, strips caller-prepared
  headers and clears session-configured header values across origins, rejects
  unsafe cross-origin replay and HTTPS downgrade, and refuses background
  URLSession instances whose redirects Foundation does not expose to the task
  delegate.
- Persistent-cache index reads are capped at 16 MiB before JSON decoding;
  oversized indexes now cold-reset only cache-owned state instead of allowing
  unbounded initialization memory growth.
- Download persistence now anchors its owned root and session with directory
  file descriptors and performs lock, checkpoint, append-log, temporary, and
  quarantine operations through `openat`-family calls with no-follow and inode
  checks. Pre-existing managed-file symlinks, hard links, and FIFOs are rejected,
  while replacing the visible session parent cannot redirect metadata I/O outside
  the retained directory descriptor. The boundary assumes one cooperating owner;
  a caller-provided base path remains the explicitly trusted, canonicalized anchor.
- Download persistence now distinguishes malformed bytes from storage-access
  failures. Data Protection, permission, lock, and transient I/O errors fail
  initialization without quarantining valid state, while corrupt append-log
  recovery durably commits the valid prefix before moving or resetting the
  authoritative log.
- Persistent response-cache initialization now treats only a missing index as
  empty and resets only successfully read malformed or unsupported index data.
  Index symlinks, directories, FIFOs, and other non-regular entries are rejected
  without following or blocking on them.
  Protected-data, permission, and transient I/O failures preserve index/body
  files and fail initialization; transient live body reads return a miss while
  retaining the entry for a later retry.
- The API stability contract now classifies core `HTTPMethod` and
  `SessionAuthentication` as Stable only, and keeps Stable and Provisionally
  Stable code spans disjoint so symbols cannot silently receive contradictory
  5.x compatibility promises.
- `NetworkMonitor` now keeps `NWPathMonitor` actor-isolated instead of relying
  on its newer OS-only `Sendable` conformance, preserving clean compilation at
  the declared iOS 16, tvOS 16, and watchOS 9 deployment floors.
- Inline response collection through `safeDefaults` and the `advanced` preset
  is bounded to 5 MiB by default. Explicit
  `.streaming(maxBytes: nil)` or `.buffered(maxBytes: nil)` remains the
  deliberate unbounded opt-out, and byte-count arithmetic fails closed on
  overflow.
- `InnoNetworkTestSupport`'s `MockURLSession` and VCR replay mode remain
  compatible with the bounded `safeDefaults` profile. Their already-buffered
  fixtures are rejected at the transport boundary before response events,
  execution-policy response handling, auth refresh, cache, or interceptors.
  VCR record mode and arbitrary custom sessions without streaming support fail
  closed under bounded streaming policies.
- OpenAPI transport treats HEAD responses, successful CONNECT `2xx`,
  informational `1xx`, and statuses `204`, `205`, and `304` as bodyless, while
  preserving base paths and query ordering when adapting requests.
- WebSocket handshake redirects now pass through per-hop URL admission. Secure
  handshakes cannot downgrade to plain WS, traversal targets fail terminally
  without reconnect, and cross-origin redirects strip every caller-prepared
  header plus built-in credential fields while preserving CFNetwork's required
  handshake and subprotocol negotiation fields. The credential boundary stays
  fixed to the original handshake origin across multi-hop redirects.
- Curl export and observability redact query values, request bodies, URL
  credentials, fragments, sensitive path tokens, and error payload details by
  default. Controlled debugging can opt into query values or bodies explicitly.
- Persistent cache and download-owned state apply backup exclusion on Darwin
  after directory creation, atomic replacement, and reopen. On iOS, tvOS,
  watchOS, and visionOS they also apply
  `.completeUntilFirstUserAuthentication` Data Protection. Caller-owned final
  download files are not relabeled.
- Download persistence and completion staging no longer use a path-like,
  uppercase, oversized, empty, or non-ASCII `sessionIdentifier` as a raw path
  component. Those identifiers map to one deterministic SHA-256 component,
  preventing case-insensitive filesystem aliases, while conventional lowercase
  reverse-DNS identifiers keep their existing layout and Foundation still
  receives the original value.
- Download completion staging, pause/resume transactions, temporary-file
  cleanup, and shutdown behavior are bounded and cancellation-safe.
- WebSocket disconnect and shutdown teardown are bounded. The final terminal
  outcome is forced into every snapshotted consumer queue even under
  `.dropNewest` saturation, then the partition and registry close before
  snapshotted manager callbacks run.
- WebSocket reconnect-budget exhaustion emits one authoritative public error,
  and pong publication is attempted before its snapshotted manager handler;
  ordinary overflow and asynchronous listener delivery still apply.
- Refresh generations, shared cache lookups, and circuit-breaker half-open
  hysteresis preserve their state under cancellation and concurrent replay.
- Request event partitions preserve terminal events already queued behind a
  slow observer. Finish waits for partition-to-observer handoff without making
  request completion depend on observer handler latency.

### Changed

- `DefaultNetworkClient.stream(_:)` now applies one-output producer
  backpressure instead of accumulating an unbounded decoded-output queue.
  Explicit `.unbounded`, `.bufferingNewest`, and `.bufferingOldest` policies
  keep their existing opt-in semantics.
- `DownloadManager` and `WebSocketManager` keep their existing actor-owned
  lifecycle guarantees while their transfer commands, shutdown coordination,
  messaging, observation, and destination resolution are split into focused
  implementation units. This is an internal responsibility-boundary change;
  the public manager APIs and event ordering remain unchanged.
- `InnoNetworkOpenAPI` declares its direct `swift-http-types` dependency with a
  compatible 1.x range from 1.6.0 instead of relying on
  `swift-openapi-runtime` to expose it transitively. The floor matches OpenAPI
  Runtime 1.12's use of the `FoundationURL` trait. HTTPTypes remains confined
  to the optional `InnoNetworkOpenAPI` boundary; the core `InnoNetwork` public
  request, header, and response models do not expose it.
- Response-cache keys preserve query-item ordering, and persistent cache format
  version 4 HMAC-protects the complete raw query while retaining that ordering
  in the digest input. Version-3-or-older indexes cold-reset so legacy raw query
  material is not retained.
- `APISingleRequestExecutable` snapshots its transport policy once so request
  encoding and decoding observe one policy value.
- Scheduler-sensitive cancellation, refresh, and WebSocket tests use explicit
  gates; CI runs the complete root suite in serial coverage mode and across
  four bounded target shards.
- External WebSocket shutdown waits for already-admitted manager callbacks;
  reentrant shutdown from one of those callbacks initiates teardown and returns
  so a later external call can await the full boundary.
- Guarded benchmarks build in release mode, and the 5.0 release establishes an
  explicit API, migration, macro-trait, and release-integrity contract.
- Hosted benchmark baselines are recalibrated from a complete release-mode
  artifact after the systematic shift was confirmed across three successful
  runs, so debug-build overhead no longer distorts regression deltas.
- CI installs checksum-pinned Periphery and Codecov CLI releases, isolates
  Codecov OIDC to artifact-only upload jobs, bounds concurrent tests to four
  serial target shards, and skips only hosted platform components that the
  pinned runner does not install.
- Periphery now analyzes test-target references instead of baselining package
  test seams. Fourteen unused internal helpers are removed, 40 stale baseline
  entries are pruned, and seven protocol-shape or synthesized-`Equatable`
  analyzer false positives are added explicitly.

## [4.0.0] - 2026-05-02

InnoNetwork's first public release. The detailed 4.0.0 changelog has
been archived to [`docs/releases/4.0.0.md`](docs/releases/4.0.0.md) —
that document carries the curated release notes (originally a
one-pager) together with the full per-line CHANGELOG section that
previously lived here, plus the 49-item hardening coverage table and
release-quality matrix. The migration guide at
[`docs/Migration-4.0.0.md`](docs/Migration-4.0.0.md) remains the entry
point for upgrade work.

This `CHANGELOG.md` retains only the `Unreleased` window and the
archive pointers below; older releases (when they exist) follow the
same pattern.

### Older releases

Per-version detail is captured under [`docs/releases/`](docs/releases/).
The current archive is [`4.0.0.md`](docs/releases/4.0.0.md).
