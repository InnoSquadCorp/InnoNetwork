# Background downloads

Opt ``DownloadManager`` into process-independent transfers when downloads must
continue after the app is suspended or terminated by the system. A user-initiated
force quit cancels background transfers and prevents automatic relaunch.

## Overview

``DownloadConfiguration/safeDefaults(sessionIdentifier:)`` and
``DownloadConfiguration/advanced(sessionIdentifier:transfer:retry:observability:persistence:)``
use the secure
foreground session mode by default. Foreground mode lets InnoNetwork inspect
each redirect before Foundation follows it.

Call ``DownloadConfiguration/backgroundTransfersEnabled()`` explicitly when
the transfer must continue outside the app process. Background mode uses
`URLSessionConfiguration.background(withIdentifier:)`; the system parks the
connection in `nsurlsessiond`, schedules transfer based on radio and power
state, and wakes the app when the transfer completes. The library adds task
persistence so a completion delivered while the app was absent remains
observable after launch.

> Important: Background continuation has a redirect-security trade-off.
> Foundation automatically follows redirects for background sessions without
> calling the redirect delegate, so InnoNetwork cannot enforce
> `DefaultRedirectPolicy` or URL-admission preflight on every hop. The initial
> source and final URL are still validated where Foundation exposes them, but
> final validation cannot prevent contact with an intermediate redirect
> target. Keep the default foreground mode when per-hop admission is required.

## Configuration

```swift
let configuration = DownloadConfiguration.advanced(
    sessionIdentifier: "com.example.app.downloads",
    transfer: DownloadTransferPack(
        maxConnectionsPerHost: 4,
        allowsCellularAccess: true
    ),
    persistence: DownloadPersistencePack(
        compactionPolicy: .init(
            maxEvents: 1_000,
            maxLogBytes: 1_048_576,
            tombstoneRatio: 0.25
        )
    )
).backgroundTransfersEnabled()
```

- **Background transfer opt-in.** `backgroundTransfersEnabled()` is the only
  public switch for process-independent continuation. Omit it to retain the
  secure foreground default and per-hop redirect admission.
- **Session identifier.** Must be globally unique within the app process and
  also scopes the persistence log. In background mode it is additionally the
  Foundation background-session identifier. Reusing it across managers is
  rejected by ``DownloadManager``.
- **Shared container.** `sharedContainerIdentifier` is applied only to a
  background session. Set it when an App Group owns the transfer state. It does
  not authorize simultaneous managers in the app and extension: exactly one
  process may own a given session identifier at a time. Proactive live handoff
  is not supported; a later process may use OS-driven reattachment only after
  the previous process is gone.
- **Destination ownership.** Give each active logical task an exclusive final
  destination path. A shared container does not serialize different session
  identifiers or different processes that write the same caller-owned file.
- **Cellular access.** Set `allowsCellularAccess` per feature when downloads may be large
  or expensive for the user.
- **Persistence compaction.** Long-running apps can tune the append-log snapshot budget
  without replacing the persistence store.

## Info.plist

`URLSession` background downloads do not require `UIBackgroundModes` by themselves. Declare
background modes only for the wake-up mechanism your app owns outside the transfer:

```xml
<key>UIBackgroundModes</key>
<array>
    <string>remote-notification</string>
</array>
```

Add `remote-notification` only when a push notification is expected to trigger the download.

## Wiring the system completion handler

When the system finishes a background download while the app was suspended,
it relaunches the app and delivers a completion handler. Wire it through to the
manager that owns the matching session identifier so the OS can release the
wake-lock promptly. Foreground managers do not receive this callback:

```swift
// In your AppDelegate / scene entry point. Route the completion to the
// DownloadManager that owns this session identifier — construct it with
// `DownloadManager(configuration:)` and store it on the owning feature module.
func application(
    _ application: UIApplication,
    handleEventsForBackgroundURLSession identifier: String,
    completionHandler: @escaping () -> Void
) {
    mediaDownloads.handleBackgroundSessionCompletion(
        identifier,
        completion: completionHandler
    )
}
```

The manager invokes the completion handler once the session emits
`urlSessionDidFinishEvents(forBackgroundURLSession:)`, signalling that all queued events
have been delivered. App-facing callbacks are dispatched on a separate
per-task ordered lane, so a slow progress, completed, or failed callback does
not delay this system completion. ``DownloadManager/shutdown()`` still drains
callbacks accepted before its final boundary.

The public entry point registers the UIKit handler synchronously. A
`urlSessionDidFinishEvents` observed while no handler is registered is not
carried into a later background batch; that later handler waits for its own
finish event.

## Restoration on launch

On app launch, the manager rehydrates known tasks from persistence and reconciles them
with the system's `allDownloadTasks()`:

- Tasks that exist in both stores are reattached and continue receiving events.
- In foreground mode, tasks that are persisted but missing from the system are
  marked failed after the in-process delegate snapshot drains.
- In background mode, a missing-system failure remains provisional until
  `urlSessionDidFinishEvents(forBackgroundURLSession:)` confirms that Foundation
  delivered every message queued before session reattachment. A valid download
  completion arriving after the task inventory snapshot can therefore still win.
  Foundation sends that report only after it relaunches the app for session
  events, so when the user opens the app instead the failure is published 10
  seconds after restoration. A completion arriving after that point is treated
  as lost, and its task stays failed.
- Tasks that exist in the system but are not persisted are cancelled (they are foreign).
- Paused tasks with durable resume data can be restored from persistence even when
  `URLSession` no longer reports a live task.

Every public manager entry point waits for restoration internally before it
starts or mutates download work, so callers can issue new downloads immediately
after constructing the owning manager.

Successful background completions move Foundation's temporary file into a
deterministic journal before the delegate returns. A durable commit records the
source URL, final URL, destination, byte count, and payload SHA-256. On restart,
the manager validates the installed destination before deleting journal evidence.
Both live and recovered finished receipts remain durable until the terminal
event and any snapshotted app callbacks are accepted. Only an exact
metadata-and-outcome acknowledgment can then remove the receipt, so an old
completion cannot erase a newer generation. If destination integrity validation
fails, the task reports `DownloadError.fileSystemError` and preserves the
receipt and staged recovery evidence instead of silently reinstalling over a
caller-owned file.

A commit that fails before its receipt is durable — the volume is full, or the
destination folder is gone — also reports `DownloadError.fileSystemError` and
keeps the journal. `retry(_:)` installs the journal again without downloading
the file; only a journal that can no longer be installed, such as one whose
file the system purged, is discarded and the file downloaded again.
`cancel(_:)`, `cancelAll()`, and `cancelAll(matching:)` delete the journal, and
when neither happens the next launch replays the commit.

```swift
// Optional: explicitly await restoration (every public entry point already
// awaits it internally, so this is only needed when callers want to gate
// UI on restore completion).
let didRestore = await mediaDownloads.waitForRestoration()

let task = await mediaDownloads.download(url: remoteURL, to: destinationURL)
```

## Pause and resume

`pause(_:)` calls `cancelByProducingResumeData()` on the underlying URL task, captures the
resume data in persistence, and transitions the task to `.paused`. `resume(_:)` rehydrates
the task with the saved resume data and clears the stored resume payload once the new
system task is created. A resumed attempt that fails at once, even before `resume(_:)`
returns, is handled like any other failed attempt.

InnoNetwork 5.x treats resume data as best-effort durable state. Process termination
after `pause(_:)` completes can resume from persisted `resumeData` on the next launch.
Server-side invalidation, OS resume-data incompatibility, or cache/range-policy changes
can still force a fresh download from byte 0.

If the resume data has been invalidated by the server (cache TTL, range support change),
the resumed task falls back to a fresh download from byte 0. When the server answers the
range request with the whole resource, Foundation does this within the same attempt. When
the server rejects the range, the manager restarts the task from the source, which
publishes `.waiting` and `.downloading` again. Either way the transfer starts over from
byte 0, and so does its progress.

A transfer that followed a redirect resumes from the redirect target Foundation restores
from the resume data. The manager accepts that target only when the download redirect
policy would have followed it from the source without removing anything, so an
HTTPS-to-HTTP downgrade or a cross-origin target still carrying a credential header
restarts from the source URL instead. A target can also stop answering while the transfer
waits — a signed URL expires, a mirror rotates. When the target refuses the resumed
request with a status other than `408`, `429`, or a `5xx` that is retried (see "HTTP
status validation" below), the task does not fail: it restarts from the source URL at
once, which redirects to a fresh target. A busy target is retried like any busy server.

An automatic retry uses resume data the same way. When a failed attempt produced resume
data, the retry continues the transfer from that point instead of restarting from byte 0,
and restarts from the source URL when the server rejects the range with `416`.

A stale resume point — a rejected range or a refusing redirect target — says nothing
about the server, so the restart from the source waits for no backoff and spends no
retry. It recovers even when the retry budget is spent or retries are disabled, and the
restarted attempt sends no range, so it cannot be stale in turn.

`pause(_:)` also takes effect while a retry is waiting for its backoff delay or for a
network change. The task ends `.paused`, keeps the resume data of the failed attempt when
there is any, and does not restart until `resume(_:)` is called. A pause issued at any
point during the wait persists the resume data of the attempt that failed last, never an
earlier attempt's.

A retry waits for a network change only after a connectivity failure. Downloads use the
same `URLError` table as the core module: `notConnectedToInternet`, `dnsLookupFailed`,
`cannotFindHost`, `networkConnectionLost`, `dataNotAllowed`, `internationalRoamingOff`,
and `callIsActive`. Any other retryable failure, including `cannotConnectToHost`, waits
only for the backoff delay.

## HTTP status validation

A finished attempt is admitted only when its HTTP status is in
`DownloadTransferPack(acceptableStatusCodes:)` (default `200..<300`). The response body of
any other status is never staged or moved to the destination. `408`, `416`, `429`, and
`5xx` are retried under ``DownloadRetryPack`` — except `501`, `505`, `506`, `508`, `510`,
and `511`, which answer every attempt the same way — and end as
``DownloadError/maxRetriesExceeded(lastError:)`` when the budget runs out; every other
unacceptable status fails at once with ``DownloadError/unacceptableStatusCode(_:)``. A
resumed attempt refused for its stale resume point restarts from the source instead, as
described under "Pause and resume" above.
Responses that are not HTTP are not validated. The set must be a non-empty subset of
`200...299`; ``DownloadManager`` rejects any other set when it is created.

## Cellular and roaming

The default `safeDefaults` configuration disables cellular access. For apps that
explicitly allow background downloads over cellular, opt in:

```swift
let configuration = DownloadConfiguration.advanced(
    sessionIdentifier: "com.example.app.downloads",
    transfer: DownloadTransferPack(allowsCellularAccess: true)
).backgroundTransfersEnabled()
```

When the only path is cellular and it cannot carry data — cellular data is not allowed for
the connection, international data roaming is off, or a voice call blocks data on an EDGE
or GPRS network — an attempt fails with `URLError.dataNotAllowed`,
`.internationalRoamingOff`, or `.callIsActive`. These are connectivity failures, so with
`DownloadRetryPack(waitsForNetworkChanges: true)` (the default) the retry waits for a path
change, such as joining Wi-Fi, up to `networkChangeTimeout`.

## Related

- ``DownloadManager``
- ``DownloadConfiguration``
- <doc:Persistence>
