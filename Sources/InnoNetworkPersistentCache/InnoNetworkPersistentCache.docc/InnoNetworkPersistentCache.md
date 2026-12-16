# ``InnoNetworkPersistentCache``

Persist HTTP response cache entries to disk with conservative privacy defaults.

## Overview

`InnoNetworkPersistentCache` provides ``PersistentResponseCache``, an on-disk
`InnoNetwork.ResponseCache` implementation for apps that want cached
responses to survive process restarts.

By default the cache rejects responses tied to credential-like request headers
or to cookies from the client's cookie store, `Set-Cookie`, and
`Cache-Control: private`. It also applies
``PersistentResponseCacheConfiguration/DataProtectionClass/completeUntilFirstUserAuthentication``
file protection on iOS, tvOS, watchOS, and visionOS, keeping background reads
available after the first device unlock while protecting data across restarts.

Reproducible cache-owned artifacts are excluded from backup on Darwin: the
`bodies/` directory, `index.json`, file-backed HMAC key, and individual body
files. The caller-supplied directory root is not marked as excluded because it
may also contain app-owned files. Protection and backup-exclusion metadata are
reapplied after atomic replacement and when an existing cache is reopened.

The complete raw query and sensitive request-header values that participate in
disk cache keys are stored as managed HMAC-SHA256 values instead of raw text or
unsalted fingerprints. Query order, duplicate keys, empty items, and raw
percent-encoding remain distinct through the HMAC input without appearing in
the index.
Entries that cannot satisfy the active privacy policy or storage budget are
treated as misses and scrubbed from the cache's own files. Corrupt or
unknown-version on-disk indexes are recovered automatically by resetting the
cache's own subtree (never the user-supplied directory root).

A missing index opens as an empty cache. A directory, symbolic link, FIFO, or
other non-regular entry at the index path is deterministic structural corruption
and cold-resets only cache-owned state. Index reads are capped at 16 MiB before
JSON decoding; an oversized index follows the same cache-owned cold-reset path.
Protected-data, permission, and transient storage errors while reading an
existing index or inspecting body files instead fail initialization without
deleting cache state; FIFO body entries are rejected without waiting for a
peer. If an existing
cache instance encounters the same kind of transient body-read error,
``PersistentResponseCache/get(_:)`` returns a miss but preserves the entry for
a later retry. Only verified missing, invalid, symbolic-link, non-regular,
oversized, or integrity-mismatched body state is scrubbed.

Each index entry records the exact byte count and SHA-256 digest of its body.
``PersistentResponseCache/get(_:)`` verifies the bytes it read against both
before returning them; a body that changed on disk (bit rot, a torn write, or a
replaced file) is reported as a miss and scrubbed with
``PersistentResponseCacheEvictionReason/bodyIntegrityMismatch``. The digest is
an unkeyed corruption check, not tamper protection against a writer that can
also replace the index. Indexes written before digests were recorded (format
version 4 and older) cannot be verified and are cold-reset on first open.

Use ``PersistentResponseCache/statistics()`` for storage-pressure snapshots and
``PersistentResponseCache/telemetrySnapshot()`` or
``PersistentResponseCache/drainTelemetryEvents()`` to inspect scrub and
eviction totals during rollout. Matching reasons are aggregated between drains,
with at most one retained event per reason (currently six), even without a
consumer. Counts and bytes saturate at `Int.max`. A drain clears the aggregates,
not lifetime statistics; event chronology and individual batch boundaries are
not retained.

## Directory ownership

One owner may actively use a cache directory. Share a single cache actor among
in-process network clients. Before reopening, finish outstanding operations and
stop using the previous owner. Independent instances do not coordinate indexes
or staged files; concurrent access to the same directory is unsupported and can
lose entries. There is no interprocess ownership lock.

The App Group directory helper supplies a URL, not multi-process coordination.
An app and its extensions should append distinct owner-specific subdirectories.
Application code must serialize ownership if it deliberately hands off a
directory. This contract does not provide a shared writable cache database.

## Topics

### Cache

- ``PersistentResponseCache``
- ``PersistentResponseCacheConfiguration``
- ``PersistentResponseCacheEvictionReason``
- ``PersistentResponseCacheStatistics``
- ``PersistentResponseCacheTelemetryEvent``
