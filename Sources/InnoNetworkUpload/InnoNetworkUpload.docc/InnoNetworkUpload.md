# ``InnoNetworkUpload``

File-backed foreground and background uploads with progress, restoration, and
bounded typed responses.

## Overview

Use `InnoNetworkUpload` when a request body already exists as a file and the
application needs upload progress or process-independent continuation. The
manager deliberately does not accept in-memory `Data`: callers with a small
body should use the core typed request API, while large or background payloads
should be materialized as a file first.

### Start an upload

```swift
import InnoNetwork
import InnoNetworkUpload

let manager = try UploadManager()

var request = URLRequest(url: uploadURL)
request.httpMethod = "PUT"
request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")

let operation = try await manager.upload(request, fromFile: payloadFileURL)
for await event in operation.events {
    switch event {
    case .progress(let progress):
        render(progress.fractionCompleted)
    case .completed(let receipt):
        let result = try receipt.decode(
            using: AnyResponseDecoder<UploadResult>.json(decoder: JSONDecoder())
        )
        consume(result)
    case .failed(let error):
        present(error)
    case .stateChanged:
        break
    }
}
```

The event stream is registered before the system task resumes, preventing a
fast response from racing ahead of observation. Response bodies are capped at
1 MiB by default, and the receipt intentionally omits the original
`URLRequest` so authorization headers are not retained.
Use ``UploadConfiguration/advanced(allowsCellularAccess:maximumResponseBytes:acceptableStatusCodes:eventDeliveryPolicy:eventMetricsReporter:resourcePolicy:)``
when a foreground endpoint needs a different response ceiling, accepted status
set, cellular policy, or event-delivery policy.

### Background continuation and restoration

```swift
let configuration = UploadConfiguration.background(
    sessionIdentifier: "com.example.product.upload"
)
let manager = try UploadManager(configuration: configuration)
let restored = await manager.restoreTasks()
```

Create only one live manager for a background session identifier. Call
``UploadManager/restoreTasks()`` before presenting transfer state after launch;
starting a new background upload performs this restoration automatically.
Concurrent callers share one manager-owned restoration; cancelling a caller does
not cancel it or make it report an empty session, and only `shutdown()` ends it
early.
Foundation owns the transfer bytes, while `taskDescription` carries a private
versioned descriptor containing the opaque logical task identifier and active
or user-paused intent used for reattachment. Legacy identifier-only tasks
remain restorable as active work.
An admitted restored task that is still suspended is resumed after its request
passes the same URL and sensitive-header checks. Invalid restored tasks fail
closed and are never resumed.

Forward the application delegate's background-session completion exactly once:

```swift
uploadManager.handleBackgroundEvents(completion: completionHandler)
```

The source file must remain readable and unchanged until the background task
finishes. An App Group session also requires the file itself to live in a
container available to every participating process.

### Pause, resume, and retry

```swift
await manager.pause(operation.task)
await manager.resume(operation.task)
```

Pause and resume are idempotent no-ops for foreign, terminal, or mismatched
state. A background upload persists the distinction between user-paused intent
and Foundation's ordinary suspended state. Restoration therefore keeps a
user-paused task in ``UploadState/paused`` while still resuming an active task
that Foundation happened to suspend.

### Long-lived manager resources

`maximumTrackedTasks` (default 256) bounds live work: uploads that have not
reached a terminal state, plus starts, retries and restorations still being
admitted. Completed and failed tasks do not count, so a long-lived manager keeps
accepting uploads however many have finished. At the limit a new upload or a
retry fails with `resourceLimitExceeded` and an excess restored background task
is cancelled; a background completion for an unknown task is still adopted
because it adds no live work.

`maximumRetainedTerminalTasks` alone bounds terminal history, the finished
tasks still returned by ``UploadManager/allTasks()`` and available to retry.
The default `nil` keeps every terminal task for the manager's lifetime; set a
finite value for a manager that runs many uploads. It bounds logical task
history, not the exact
system-task ID history needed to reject delayed callbacks. Consecutive retired
IDs compress into one interval; sparse IDs require one interval per isolated
ID. `maximumIdentifierRanges` (default 4,096) bounds each manager/channel history.
If a new disjoint range would exceed the limit, the manager rejects new uploads
and retries with `resourceLimitExceeded`, refuses unknown callback adoption, and
allows already registered transfers to finish. Channel history or lifecycle-queue
exhaustion fails registered transfers with `delegateBufferExceeded` because a
complete receipt can no longer be guaranteed. No tombstones are silently evicted.

Use a feature-scoped manager and call `shutdown()` when its work is finished.
Shutdown cancels active transfers; do not rotate a manager in the middle of
background work merely to reclaim history. Manager retirement history clears
on shutdown, and delegate overflow history clears when its channel finishes.

A retry is allowed only after failure. Supply the request and file again so
credentials, pre-signed URLs, and source availability are freshly validated:

```swift
var retryRequest = URLRequest(url: uploadURL)
retryRequest.httpMethod = "POST"
retryRequest.setValue(stableAttemptID, forHTTPHeaderField: "Idempotency-Key")

let retry = try await manager.retry(
    operation.task,
    with: retryRequest,
    fromFile: payloadFileURL
)
```

The destination and method must match the original attempt. The original
request must already contain the same non-empty application-owned
`Idempotency-Key`; adding or rotating a key after a possibly applied attempt
does not make replay safe. The manager reuses the logical ``UploadTask`` but
returns a new pre-registered ``UploadOperation/events`` stream for the retry.

### Server-negotiated resumable uploads

Use ``ResumableUploadEngine`` when the server exposes create, probe, chunk,
and finalize operations. Implement ``ResumableUploadAdapting`` for that exact
protocol and provide a ``ResumableUploadCheckpointStoring`` store.

One engine and its copies reject an overlapping call with the same `uploadID`
using ``ResumableUploadError/uploadAlreadyInProgress``; different IDs can run
concurrently. With ``FileResumableUploadCheckpointStore``, the ownership lease
also covers separate engines, store instances and processes using the same
directory (including directory aliases). The lease starts before snapshot or
checkpoint work and ends only after success/failure/cancellation cleanup.
The OS releases it on process exit; the next owner can reclaim an inert lock
file. Normal completion removes the empty lock file, not just its descriptor.

For a custom checkpoint store, share one engine or its copies. Independent
engines/processes using that custom store need application-owned coordination;
the store's per-method serialization alone is not an upload transaction. Do not
mutate an engine-owned checkpoint directly. A rejected duplicate does not
cancel, probe, finalize or delete the original upload's checkpoint.

The engine first copies and hashes the source into a private immutable snapshot,
then reads every chunk from that same snapshot. Replacing the caller's source
path after session creation cannot make the advertised identity differ from the
uploaded bytes. The engine probes the server on every start and advances its
checkpoint only to an offset returned by the adapter; it never infers acceptance
from bytes sent. ``FileResumableUploadCheckpointStore`` uses hashed filenames
and atomic JSON replacement. Persisted session identifiers must be non-secret;
credentials and pre-signed URLs belong in the adapter's fresh request path, not
in the checkpoint.

Cancellation or process interruption leaves the last server-confirmed offset
available for the next invocation. When the server no longer knows a stored
session, throw ``ResumableUploadError/sessionExpired`` from the adapter's
`probe`, for example on `404` or `410`: the engine removes the checkpoint and
uploads the file again in a new session within the same call. It restarts once
per call; if the new session is reported expired too, the call throws
``ResumableUploadError/sessionExpired`` and leaves no checkpoint. A changed file fails closed before the old
session is reused. Snapshot files are mode `0600` and removed on success,
failure, or cancellation. Adapter finalization must be idempotent for a session
and file identity: once the server reports success, checkpoint removal is
best-effort so local cleanup failure cannot misreport the remote outcome, and a
later invocation may repeat finalization before cleanup succeeds.

Snapshots live in an owner-only `innonetwork-resumable-v1` directory. Each holds
an exclusive file lease for its entire upload. Before creating a snapshot, a new
invocation reclaims only unlocked, regular, mode-0600, single-link snapshot files
with library UUID names. Active uploads, symlinks and foreign names are preserved.
Legacy snapshots outside this managed directory are not automatically deleted.
Cleanup after process death runs on the next invocation in the same temporary
directory; this is not a promise of power-loss durability or OS file protection.
The process-recovery fixture verifies orphan reclamation and both lost chunk
acknowledgements and lost finalization acknowledgements. See `docs/ReleaseValidation-6.0.0.md` for
commands and the separate real-device/backend acceptance matrix.

## Security contract

- Only absolute HTTPS URLs without URL credentials, fragments, or dot-path
  segments are admitted.
- Foreground redirects pass through InnoNetwork's default redirect policy and
  HTTPS admission check.
- Foundation may follow background redirects without a per-hop delegate
  decision. Background requests carrying `Authorization`, `Cookie`, or
  `Proxy-Authorization` are therefore rejected. Prefer short-lived,
  origin-bound pre-signed URLs.
- Automatic cookie and URL credential storage is disabled for upload sessions.
- Final response URLs are revalidated, although this cannot undo a redirect
  already followed by the system background daemon.
- Retry inputs are not retained after an attempt. Only the original
  idempotency key is kept privately for equality validation; callers must
  provide the refreshed request and readable source file explicitly.
- ``UploadManager/shutdown()`` cancels active work and waits for URLSession
  invalidation up to the package's bounded internal shutdown deadline. A
  missing callback is logged without leaving shutdown suspended forever.

## Topics

### Essentials

- ``UploadManager``
- ``UploadConfiguration``
- ``UploadOperation``
- ``UploadTask``
- ``UploadEvent``
- ``UploadProgress``
- ``UploadReceipt``
- ``UploadState``
- ``UploadError``
- ``ResumableUploadEngine``
- ``ResumableUploadAdapting``
- ``ResumableUploadCheckpoint``
- ``FileResumableUploadCheckpointStore``
