# RFC: Download Append-Log Snapshot and Compaction

Status: implemented defaults in 4.0.0, policy details subject to operational
feedback.

## Goals

Long-running apps can create thousands of download persistence events. The
append-log store must keep startup restore fast without losing enough history
to debug recovery failures.

4.0.0 introduces `DownloadConfiguration.PersistenceCompactionPolicy` with the
current defaults:

- `maxEvents = 1000`
- `maxLogBytes = 1_048_576`
- `tombstoneRatio = 0.25`

The defaults preserve existing behavior for typical apps while giving high
volume download clients a public configuration point.

## Snapshot Model

The store keeps two files:

- `checkpoint.json`: compact snapshot of live records.
- `events.log`: newline-delimited append log of events since the checkpoint.

On startup the store loads the checkpoint first, then replays any remaining
event-log suffix in order. If replay exceeds policy thresholds, the store
writes a new checkpoint and truncates the event log.

## Recovery Rules

- **Disk full while appending**: surface the write error to the caller and do
  not mutate in-memory persistence state for that event.
- **Disk full while compacting**: keep a recoverable checkpoint/log pair and
  retry compaction on a later write. Compaction runs only after the write
  that triggers it is appended, so that write succeeds whatever the
  compaction does; see [Compaction failure (7.0)](#compaction-failure-70).
- **Malformed event suffix**: keep the events replayed before the corrupt
  suffix, durably write a fresh checkpoint, then quarantine the source log and
  create an empty active log. A checkpoint write failure leaves the source log
  untouched.
- **Malformed checkpoint**: start from an empty snapshot and replay the event
  log. If both are corrupt, restoration produces no persisted records but the
  manager remains usable.
- **File-access or lock failure**: fail initialization without quarantining or
  deleting either state file. Data Protection, permission, and transient I/O
  errors are not evidence of semantic corruption.
- **Unknown future checkpoint version**: ignore the checkpoint, replay the
  current-version event log when possible, and rewrite a current checkpoint on
  the next compaction.
- **App update**: checkpoint schema additions must be optional with defaults
  for at least one major line. `resumeData` and `orderedRecordIDs` follow this
  rule in 4.0.0: older rows decode as `resumeData == nil`. Checkpoints that
  include `orderedRecordIDs` restore same-URL task-id order from that field
  first, then append unseen records in sorted-ID order. Legacy checkpoints
  without `orderedRecordIDs` use only that sorted-ID append order as a
  deterministic best-effort fallback until the next checkpoint rewrite.

## Checksum Policy

4.0.0 does not add a checksum field because the current store is a local
best-effort recovery log rather than a tamper-evident audit log. If field
corruption appears in real app telemetry, add a checkpoint checksum first:

1. write `checkpoint.json.tmp`
2. fsync according to `PersistenceFsyncPolicy`
3. atomically replace `checkpoint.json`
4. store checksum metadata inside the checkpoint envelope

Event-log checksums are deferred until there is evidence that per-row
validation is worth the extra write overhead.

## Open Questions

- Whether high-volume apps need time-based compaction in addition to event and
  byte thresholds.
- Whether app-group storage should expose a stricter data-protection default.
- Whether tombstone ratio should count cancelled/completed rows separately from
  failed rows once product telemetry exists.

## Mutation fast path (7.0)

Until 7.0 every mutation took the directory lock and then replayed the
checkpoint and the whole event log before applying its change, so that a write
made by another store instance or another process sharing the session
directory was always observed. The replay costs time proportional to the
number of logged events, which made a run of N mutations quadratic: 1,000
upserts on one store took 26 seconds of CPU.

The store now keeps a fingerprint of the checkpoint and the log — device,
inode, file type, size, modification time and status-change time of each —
taken under the lock whenever it finishes reading or writing them. A mutation
compares the current fingerprint with the stored one while it holds the lock:

- **Unchanged**: nobody wrote since, so the in-memory state is exactly what a
  replay would produce and the replay is skipped.
- **Changed, or not inspectable**: the files are replayed as before.

Every cooperating writer changes the fingerprint: an append grows the log, a
compaction replaces the checkpoint with a new inode and truncates the log.
A failed mutation leaves the previous fingerprint in place, so a partially
applied write is replayed, not trusted. A compaction that fails after a
successful append clears the fingerprint for the same reason.

One guarantee is narrower than before. Corruption that changes file contents
without changing size or timestamps is detected when the store is next opened
or after another writer changes the files, not at the very next mutation.

## Compaction failure (7.0)

Compaction runs after the triggering mutation has appended its events. Until
7.0 a failed compaction made that mutation throw although its events were
already durable. A download whose file was installed and whose finished
receipt was logged was then reported as failed, and reported again as
completed on the next launch.

A mutation now succeeds once its append succeeds. A failed compaction is
logged and the in-memory state keeps the mutation. The fingerprint is cleared,
so the next mutation replays the files before it trusts any state, and the log
counters still exceed the policy, so that mutation compacts again. Each
failure point leaves files that replay to the records the mutation produced:

| Compaction fails | `checkpoint.json` | `events.log` | A replay reads |
| --- | --- | --- | --- |
| Before the checkpoint is renamed into place | previous | every event | previous checkpoint, then every event |
| After that rename (identity check, directory fsync) | new | every event | new checkpoint, then every event again |
| Before the empty log is renamed into place | new | every event | new checkpoint, then every event again |
| After that rename (identity check) | new | empty | new checkpoint |

Replaying an event onto a checkpoint that already holds its effect changes
nothing: an upsert carries the whole record and a removal removes it, so the
last event for each id decides that record either way, and records no event
names keep their checkpoint value. A failure before or during the append is
still reported to the caller, as the recovery rules above require.

## Tombstone ratio minimum (7.0)

Until 7.0 the tombstone ratio applied to a log of any length. A compaction
empties the log, so the next removal made up half of a two-event log and
compacted it again. Every compaction rewrites the checkpoint, which holds every
live record and its resume data. Several paths log a removal soon after a
compaction:

- Launch restoration seals and prunes each download whose system task is gone
  with an upsert and a removal. Once the log had compacted, every such pair
  rewrote the checkpoint.
- Cancelling downloads one at a time logs a start and a removal for each.
- A download that completes in an otherwise empty store logs four events, one
  of them a removal: exactly 25%.

The ratio now counts once the log holds at least a quarter of `maxEvents`
events, and at least one: 250 under the default policy. The tombstone trigger
therefore compacts at most four times as often as the event count would, which
stays within the trade-off that `maxEvents` expresses. A log that is mostly
removals still compacts once it reaches that length, and `maxEvents` and
`maxLogBytes` apply as before. When the log compacts never changes what a
replay produces.

Measured on an Intel i9-9880H with macOS 15.8.3 in a release build, together
with reading each URL string once when a checkpoint orders its records:

| Workload | Before | After |
| --- | --- | --- |
| Restoration: 250 missing system tasks beside 250 paused downloads with 4 KiB of resume data | 119 checkpoint writes, 167 MiB, 7.29 s | 1 write, 1.4 MiB, 0.27 s |
| Restoration: 1,000 missing system tasks beside the same paused downloads | 994 writes, 1.5 GiB, 61.4 s | 8 writes, 12 MiB, 1.27 s |
| 250 downloads started and cancelled one at a time beside 250 paused downloads | 171 writes, 238 MiB, 9.50 s | 2 writes, 2.8 MiB, 0.22 s |
| 250 downloads completed one at a time in an otherwise empty store | 250 writes, 0.56 s | 3 writes, 0.26 s |

How many pairs compacted before the change depended on the log the previous
process left: the more other events it held, the more removals it took to
reach the ratio the first time.
