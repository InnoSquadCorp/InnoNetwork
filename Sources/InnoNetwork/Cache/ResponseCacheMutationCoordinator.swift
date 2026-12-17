import Foundation
import os

/// Serializes cache mutations per target URI and invalidates write tokens
/// captured before an unsafe response or a storage-prohibiting response.
///
/// `ResponseCache` is intentionally open to external implementations, so the
/// executor cannot assume that `set` and `invalidate` share one actor. Holding
/// this coordinator's per-target lease across each cache mutation prevents an
/// older GET from being stored after a newer mutation has invalidated it.
///
/// The fence holds only among clients that use the same coordinator, so
/// `ResponseCacheMutationRegistry` gives every configuration whose cache is
/// the same class or actor instance one shared coordinator. A cache that
/// removes every entry on the app's behalf finds that coordinator there and
/// holds all targets while it does, so that a response requested before is
/// not stored after.
///
/// A request takes its write token only once it is prepared, and a request
/// that was still in its interceptors or waiting for its session token when
/// every target was held would take a current token after the hold. So a
/// request also reads ``currentEpoch`` when it starts, and passes it to
/// ``writeToken(for:startedIn:)`` each time it takes a token.
package actor ResponseCacheMutationCoordinator {
    /// The holds on every target that had been granted when a request
    /// started.
    ///
    /// A request reads it with ``currentEpoch`` before its first suspension,
    /// so it orders the request's start against every hold, including one
    /// granted while the request waits to reach the cache.
    package struct Epoch: Sendable, Equatable {
        fileprivate let grantedHolds: UInt64
    }

    package final class WriteToken: Sendable {
        let targetURI: String
        let generation: UUID
        private let owner: ResponseCacheMutationCoordinator

        fileprivate init(targetURI: String, owner: ResponseCacheMutationCoordinator) {
            self.targetURI = targetURI
            self.generation = UUID()
            self.owner = owner
        }

        deinit {
            let owner = owner
            let targetURI = targetURI
            let generation = generation
            Task { await owner.discardReleasedToken(targetURI: targetURI, generation: generation) }
        }
    }

    private struct Generation {
        weak var token: WriteToken?
        let id: UUID
    }

    private var generations: [String: Generation] = [:]
    private var activeTargets: Set<String> = []
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    /// Whether a caller of ``acquireAllTargets()`` holds every target.
    private var holdsAllTargets = false
    /// Callers of ``acquireAllTargets()`` waiting for leased targets.
    private var allTargetsWaiters: [CheckedContinuation<Void, Never>] = []
    /// Callers of ``acquire(targetURI:)`` kept out while every target is
    /// held or about to be.
    private var heldOutWaiters: [CheckedContinuation<Void, Never>] = []
    /// Holds on every target granted so far. Only this actor changes it; the
    /// lock lets a request read it without waiting for the actor.
    private nonisolated let grantedHolds = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    /// The registry entry that hands out this coordinator, if any; it is
    /// removed when the coordinator is released.
    private let registration: ResponseCacheMutationRegistry.Registration?

    /// Creates a coordinator that no other configuration can find.
    init() {
        registration = nil
    }

    fileprivate init(registration: ResponseCacheMutationRegistry.Registration) {
        self.registration = registration
    }

    deinit {
        if let registration {
            registration.registry.unregister(key: registration.key, coordinator: ObjectIdentifier(self))
        }
    }

    /// The epoch that a request starting now records, and passes to
    /// ``writeToken(for:startedIn:)``.
    package nonisolated var currentEpoch: Epoch {
        Epoch(grantedHolds: grantedHolds.withLock { $0 })
    }

    /// Returns the token that a request to `targetURI`, which read `epoch`
    /// when it started, stores its response with.
    ///
    /// Requests to one target in one generation share a token. A request
    /// that started before the latest hold on every target gets a token of
    /// its own that is never current: it stores no response, recovers no
    /// stale one, and shares no transport, because the generation that its
    /// token adds to a coalescing key is nobody else's.
    package func writeToken(for targetURI: String, startedIn epoch: Epoch) -> WriteToken {
        guard epoch == currentEpoch else {
            return WriteToken(targetURI: targetURI, owner: self)
        }
        if let token = generations[targetURI]?.token { return token }
        let token = WriteToken(targetURI: targetURI, owner: self)
        generations[targetURI] = Generation(token: token, id: token.generation)
        return token
    }

    fileprivate func discardReleasedToken(targetURI: String, generation: UUID) {
        // An older token's deferred cleanup must not erase a newer generation.
        if generations[targetURI]?.id == generation {
            generations.removeValue(forKey: targetURI)
        }
    }

    /// Also sweeps expired weak slots when observing coordinator state; normal
    /// request completion removes them asynchronously through token deinit.
    package var trackedTargetCount: Int {
        generations = generations.filter { $0.value.token != nil }
        return generations.count
    }

    package func acquire(targetURI: String) async {
        // A caller waiting to hold every target goes first, so leases on
        // other targets cannot keep postponing it.
        while holdsAllTargets || !allTargetsWaiters.isEmpty {
            await withCheckedContinuation { continuation in
                heldOutWaiters.append(continuation)
            }
        }
        if activeTargets.insert(targetURI).inserted {
            return
        }
        await withCheckedContinuation { continuation in
            waiters[targetURI, default: []].append(continuation)
        }
    }

    /// Waits until no target is leased, then holds every target until
    /// ``releaseAllTargets()``: no ``acquire(targetURI:)`` returns in
    /// between.
    ///
    /// Every write token issued before the hold is granted stops being
    /// current, and so does every token that a request which started before
    /// then takes later, so a client does not store a response it requested
    /// before, even one whose request was still being prepared. A request
    /// that starts once the hold is granted keeps a current token; its store
    /// waits for ``releaseAllTargets()``. A store already under a lease
    /// finishes first. A cache that removes all of its entries holds every
    /// target while it does.
    package func acquireAllTargets() async {
        if !holdsAllTargets, allTargetsWaiters.isEmpty, activeTargets.isEmpty {
            grantAllTargets()
        } else {
            // `grantAllTargetsIfIdle()` holds every target for this caller
            // before it resumes it.
            await withCheckedContinuation { continuation in
                allTargetsWaiters.append(continuation)
            }
        }
    }

    /// Ends the hold that ``acquireAllTargets()`` took.
    package func releaseAllTargets() {
        holdsAllTargets = false
        guard !grantAllTargetsIfIdle() else { return }
        let heldOut = heldOutWaiters
        heldOutWaiters.removeAll()
        for waiter in heldOut {
            waiter.resume()
        }
    }

    /// Callers waiting in ``acquireAllTargets()``, as tests observe them.
    var allTargetsWaiterCount: Int {
        allTargetsWaiters.count
    }

    /// Callers of ``acquire(targetURI:)`` that a hold on every target keeps
    /// out, as tests observe them.
    var heldOutWaiterCount: Int {
        heldOutWaiters.count
    }

    /// Holds every target for the next caller of ``acquireAllTargets()``
    /// once no target is leased, and returns whether it did.
    @discardableResult
    private func grantAllTargetsIfIdle() -> Bool {
        guard !holdsAllTargets, activeTargets.isEmpty, !allTargetsWaiters.isEmpty else {
            return false
        }
        grantAllTargets()
        allTargetsWaiters.removeFirst().resume()
        return true
    }

    /// Holds every target for a caller of ``acquireAllTargets()``.
    ///
    /// The step that grants the hold also retires the tokens issued so far
    /// and advances the epoch. A token that a request which started before
    /// takes later is therefore not current either, while a request that
    /// starts after this step, even before a waiting caller resumes, reads
    /// the new epoch. No tombstones are necessary: old live tokens fail the
    /// identity check, as after ``advanceGeneration(for:)``.
    private func grantAllTargets() {
        holdsAllTargets = true
        grantedHolds.withLock { $0 += 1 }
        generations.removeAll()
    }

    package func isCurrent(_ token: WriteToken) -> Bool {
        generations[token.targetURI]?.token === token
    }

    package func advanceGeneration(for targetURI: String) {
        // No tombstone is necessary: old live tokens fail the identity check
        // and any later reader obtains a newly allocated token.
        generations.removeValue(forKey: targetURI)
    }

    package func release(targetURI: String) {
        guard var queued = waiters[targetURI], !queued.isEmpty else {
            activeTargets.remove(targetURI)
            waiters.removeValue(forKey: targetURI)
            grantAllTargetsIfIdle()
            return
        }
        let next = queued.removeFirst()
        if queued.isEmpty {
            waiters.removeValue(forKey: targetURI)
        } else {
            waiters[targetURI] = queued
        }
        next.resume()
    }
}

/// Process-wide map from a response cache instance to the
/// ``ResponseCacheMutationCoordinator`` every configuration using it shares.
///
/// Clients built from separate configurations can share one cache, as the
/// persistent cache asks of every client in a process, and the mutation fence
/// must then cover all of them. Entries are keyed by the identity of a cache
/// that is a class or an actor, and hold both the cache and its coordinator
/// weakly, so the registry keeps neither alive. Configurations, and the
/// clients and requests built from them, retain the coordinator; an entry is
/// removed when its coordinator is released. An entry whose cache has been
/// released is never handed to another cache, even one allocated at the same
/// address.
///
/// A cache that is a value type has no identity to share, so each
/// configuration holding one keeps a coordinator of its own, as does a
/// configuration without a cache.
package final class ResponseCacheMutationRegistry: Sendable {
    /// The registry every `NetworkConfiguration` uses.
    package static let shared = ResponseCacheMutationRegistry()

    /// What a registered coordinator needs to remove its entry.
    fileprivate struct Registration: Sendable {
        let registry: ResponseCacheMutationRegistry
        let key: ObjectIdentifier
    }

    private struct Entry: Sendable {
        weak var cache: (any ResponseCache & AnyObject)?
        weak var coordinator: ResponseCacheMutationCoordinator?
        /// Still identifies the coordinator after its weak reference clears.
        let coordinatorID: ObjectIdentifier
    }

    // Under this lock an entry's references are loaded only to compare the
    // cache with one the caller holds, or to return the coordinator, so no
    // last reference is ever released here. A coordinator's deinit takes the
    // lock; releasing the last reference to one under it would deadlock.
    private let entries = OSAllocatedUnfairLock<[ObjectIdentifier: Entry]>(initialState: [:])

    init() {}

    /// Number of entries. Each lasts until its coordinator is released.
    var entryCount: Int {
        entries.withLock { $0.count }
    }

    /// Returns the coordinator shared by every configuration that uses
    /// `cache`, or a new unshared one when `cache` is absent or a value type.
    func coordinator(for cache: (any ResponseCache)?) -> ResponseCacheMutationCoordinator {
        guard let cache, let instance = Self.sharedInstance(of: cache) else {
            return ResponseCacheMutationCoordinator()
        }
        return coordinator(for: instance, key: ObjectIdentifier(instance))
    }

    /// Returns the coordinator registered for `instance` under `key`, which
    /// is `ObjectIdentifier(instance)` except in tests that reproduce a new
    /// cache allocated at a released cache's address.
    func coordinator(
        for instance: any ResponseCache & AnyObject,
        key: ObjectIdentifier
    ) -> ResponseCacheMutationCoordinator {
        entries.withLock { entries in
            // The caller holds `instance`, so loading the cache reference
            // releases nothing. A cleared reference means the entry belongs
            // to a released cache that once had this address.
            if let entry = entries[key], entry.cache === instance, let coordinator = entry.coordinator {
                return coordinator
            }
            let coordinator = ResponseCacheMutationCoordinator(
                registration: Registration(registry: self, key: key)
            )
            entries[key] = Entry(
                cache: instance,
                coordinator: coordinator,
                coordinatorID: ObjectIdentifier(coordinator)
            )
            return coordinator
        }
    }

    /// Returns the coordinator that the configurations using `cache` share,
    /// or `nil` when no configuration uses it. Unlike
    /// ``coordinator(for:)``, it never registers one.
    package func registeredCoordinator(
        for cache: any ResponseCache & AnyObject
    ) -> ResponseCacheMutationCoordinator? {
        entries.withLock { entries in
            // The caller holds `cache`, so loading the cache reference
            // releases nothing, and the coordinator is returned, not
            // released.
            guard let entry = entries[ObjectIdentifier(cache)], entry.cache === cache else {
                return nil
            }
            return entry.coordinator
        }
    }

    /// Removes the entry for `key` unless a newer coordinator has replaced it.
    fileprivate func unregister(key: ObjectIdentifier, coordinator: ObjectIdentifier) {
        entries.withLock { entries in
            if entries[key]?.coordinatorID == coordinator {
                entries.removeValue(forKey: key)
            }
        }
    }

    /// Returns `cache` as an object when its dynamic type is a class or an
    /// actor, and `nil` when it is a value type.
    ///
    /// `cache as AnyObject` cannot make this distinction: the cast also
    /// succeeds for a struct, by boxing it in a new object every time, so the
    /// box would have no identity a second configuration could find.
    static func sharedInstance(of cache: any ResponseCache) -> (any ResponseCache & AnyObject)? {
        guard type(of: cache) is AnyObject.Type else { return nil }
        return cache as? any ResponseCache & AnyObject
    }
}
