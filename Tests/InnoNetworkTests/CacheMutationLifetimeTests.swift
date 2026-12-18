import Foundation
import Testing

@testable import InnoNetwork

private final class WeakReference<Object: AnyObject> {
    weak var value: Object?

    init(_ value: Object?) {
        self.value = value
    }
}

/// A cache that is a value type: copies share storage but have no identity.
private struct ValueResponseCache: ResponseCache {
    let storage: InMemoryResponseCache

    func get(_ key: ResponseCacheKey) async -> CachedResponse? { await storage.get(key) }
    func set(_ key: ResponseCacheKey, _ value: CachedResponse) async { await storage.set(key, value) }
    func invalidate(_ key: ResponseCacheKey) async { await storage.invalidate(key) }
    func invalidateTargetURI(_ targetURI: String) async { await storage.invalidateTargetURI(targetURI) }
}

/// A cache that is a plain class rather than an actor.
private final class ClassResponseCache: ResponseCache {
    func get(_ key: ResponseCacheKey) async -> CachedResponse? { nil }
    func set(_ key: ResponseCacheKey, _ value: CachedResponse) async {}
    func invalidate(_ key: ResponseCacheKey) async {}
}

@Suite("Cache mutation token lifetimes", .timeLimit(.minutes(1)))
struct CacheMutationLifetimeTests {
    @Test("Tokens share a live generation and invalidation fences old writers")
    func generationIdentity() async {
        let coordinator = ResponseCacheMutationCoordinator()
        let first = await coordinator.writeToken(for: "https://example.com/a", startedIn: coordinator.currentEpoch)
        let same = await coordinator.writeToken(for: "https://example.com/a", startedIn: coordinator.currentEpoch)
        #expect(first === same)
        await coordinator.advanceGeneration(for: first.targetURI)
        #expect(await coordinator.isCurrent(first) == false)
        let replacement = await coordinator.writeToken(for: first.targetURI, startedIn: coordinator.currentEpoch)
        #expect(first !== replacement)
        #expect(await coordinator.isCurrent(replacement))
        #expect(await coordinator.trackedTargetCount == 1)
    }

    @Test("Completed unique requests and invalidation-only targets do not accumulate")
    func uniqueTargetsAreReleased() async {
        let coordinator = ResponseCacheMutationCoordinator()
        for index in 0..<1_000 {
            let token = await coordinator.writeToken(
                for: "https://example.com/\(index)", startedIn: coordinator.currentEpoch)
            #expect(await coordinator.isCurrent(token))
            await coordinator.advanceGeneration(for: "https://example.com/put-\(index)")
        }
        #expect(await coordinator.trackedTargetCount == 0)
    }

    @Test("Holding every target waits for a leased target, retires older tokens and keeps later leases out")
    func holdingAllTargets() async {
        let coordinator = ResponseCacheMutationCoordinator()
        let token = await coordinator.writeToken(for: "https://example.com/a", startedIn: coordinator.currentEpoch)
        await coordinator.acquire(targetURI: token.targetURI)

        let hold = Task { await coordinator.acquireAllTargets() }
        while await coordinator.allTargetsWaiterCount == 0 { await Task.yield() }
        // A store that holds a lease is still current while the hold waits.
        #expect(await coordinator.isCurrent(token))
        let laterLease = Task { await coordinator.acquire(targetURI: "https://example.com/b") }
        while await coordinator.heldOutWaiterCount == 0 { await Task.yield() }

        await coordinator.release(targetURI: token.targetURI)
        await hold.value
        #expect(await coordinator.isCurrent(token) == false)
        #expect(await coordinator.heldOutWaiterCount == 1)

        await coordinator.releaseAllTargets()
        await laterLease.value
        let replacement = await coordinator.writeToken(for: token.targetURI, startedIn: coordinator.currentEpoch)
        #expect(await coordinator.isCurrent(replacement))
        await coordinator.release(targetURI: "https://example.com/b")
    }

    @Test("A request that started before a hold on every target never takes a current token afterwards")
    func requestStartedBeforeHoldTakesNoCurrentToken() async {
        let coordinator = ResponseCacheMutationCoordinator()
        let targetURI = "https://example.com/a"
        let leased = await coordinator.writeToken(for: targetURI, startedIn: coordinator.currentEpoch)
        await coordinator.acquire(targetURI: targetURI)

        let startedBefore = coordinator.currentEpoch
        let hold = Task { await coordinator.acquireAllTargets() }
        while await coordinator.allTargetsWaiterCount == 0 { await Task.yield() }
        // The epoch moves when the hold is granted, so a request that starts
        // while the hold waits for a leased target starts before it too.
        let startedWhileWaiting = coordinator.currentEpoch
        #expect(startedWhileWaiting == startedBefore)
        await coordinator.release(targetURI: targetURI)
        await hold.value
        await coordinator.releaseAllTargets()
        let startedAfter = coordinator.currentEpoch
        #expect(startedAfter != startedBefore)

        // Taken after the hold ended, as by a request that was still being
        // prepared, such a token is never current and shares its generation,
        // which a coalescing key carries, with no other request.
        let late = await coordinator.writeToken(for: targetURI, startedIn: startedBefore)
        let lateWhileWaiting = await coordinator.writeToken(for: targetURI, startedIn: startedWhileWaiting)
        #expect(await coordinator.isCurrent(late) == false)
        #expect(await coordinator.isCurrent(lateWhileWaiting) == false)
        #expect(late.generation != lateWhileWaiting.generation)

        let current = await coordinator.writeToken(for: targetURI, startedIn: startedAfter)
        #expect(await coordinator.isCurrent(current))
        #expect(current.generation != late.generation)
        #expect(await coordinator.isCurrent(leased) == false)
        #expect(await coordinator.trackedTargetCount == 1)
    }

    @Test("A request that starts once a hold on every target is granted takes a current token")
    func requestStartedAfterGrantTakesCurrentToken() async {
        let coordinator = ResponseCacheMutationCoordinator()
        let targetURI = "https://example.com/a"
        await coordinator.acquire(targetURI: targetURI)
        let startedBefore = coordinator.currentEpoch
        let hold = Task { await coordinator.acquireAllTargets() }
        while await coordinator.allTargetsWaiterCount == 0 { await Task.yield() }

        // Releasing the lease grants the hold. A request that starts in the
        // same actor step, before the holder resumes, starts after the grant.
        let startedAfterGrant = await Self.releaseLeaseAndStartRequest(on: coordinator, targetURI: targetURI)
        await hold.value
        #expect(startedAfterGrant != startedBefore)
        let token = await coordinator.writeToken(for: "https://example.com/b", startedIn: startedAfterGrant)
        #expect(await coordinator.isCurrent(token))
        await coordinator.releaseAllTargets()
        #expect(await coordinator.isCurrent(token))
    }

    /// Releases the lease on `targetURI` and returns the epoch that a request
    /// starting in the same actor step reads.
    private static func releaseLeaseAndStartRequest(
        on coordinator: isolated ResponseCacheMutationCoordinator,
        targetURI: String
    ) -> ResponseCacheMutationCoordinator.Epoch {
        coordinator.release(targetURI: targetURI)
        return coordinator.currentEpoch
    }

    @Test("A second hold on every target goes before a lease that waited behind the first")
    func consecutiveHolds() async {
        let coordinator = ResponseCacheMutationCoordinator()
        await coordinator.acquireAllTargets()
        let second = Task { await coordinator.acquireAllTargets() }
        while await coordinator.allTargetsWaiterCount == 0 { await Task.yield() }
        let lease = Task { await coordinator.acquire(targetURI: "https://example.com/a") }
        while await coordinator.heldOutWaiterCount == 0 { await Task.yield() }

        await coordinator.releaseAllTargets()
        await second.value
        #expect(await coordinator.heldOutWaiterCount == 1)

        await coordinator.releaseAllTargets()
        await lease.value
        #expect(await coordinator.heldOutWaiterCount == 0)
        await coordinator.release(targetURI: "https://example.com/a")
    }

    @Test("Released old generations cannot invalidate a newer writer")
    func oldTokenCleanupPreservesNewGeneration() async {
        let coordinator = ResponseCacheMutationCoordinator()
        var old: ResponseCacheMutationCoordinator.WriteToken? = await coordinator.writeToken(
            for: "https://example.com/a", startedIn: coordinator.currentEpoch)
        let released = WeakReference(old)
        await coordinator.advanceGeneration(for: "https://example.com/a")
        let current = await coordinator.writeToken(for: "https://example.com/a", startedIn: coordinator.currentEpoch)
        old = nil
        #expect(released.value == nil)
        #expect(await coordinator.trackedTargetCount == 1)
        #expect(await coordinator.isCurrent(current))
    }

    @Test("Configurations built separately around one cache instance share its coordinator")
    func configurationsSharingACacheShareItsCoordinator() {
        let cache = InMemoryResponseCache()
        let reader = makeTestNetworkConfiguration(
            baseURL: "https://api.example.com",
            responseCachePolicy: .cacheFirst(maxAge: .seconds(60)),
            responseCache: cache
        )
        let writer = NetworkConfiguration.advanced(
            baseURL: URL(string: "https://api.example.com/v2")!,
            auth: AuthPack(refreshToken: RefreshTokenPolicy(currentToken: { "token" }, refreshToken: { "token" })),
            cache: CachePack(responseCachePolicy: .cacheFirst(maxAge: .seconds(60)), responseCache: cache)
        )
        let copy = reader

        #expect(reader.responseCacheMutations === writer.responseCacheMutations)
        #expect(copy.responseCacheMutations === reader.responseCacheMutations)
    }

    @Test("Different cache instances, value-type caches and absent caches keep separate coordinators")
    func unsharedCachesKeepSeparateCoordinators() {
        let firstInstance = makeTestNetworkConfiguration(
            baseURL: "https://api.example.com", responseCache: InMemoryResponseCache())
        let secondInstance = makeTestNetworkConfiguration(
            baseURL: "https://api.example.com", responseCache: InMemoryResponseCache())
        #expect(firstInstance.responseCacheMutations !== secondInstance.responseCacheMutations)

        // Two copies of one value-type cache share storage, but neither has
        // an identity a configuration could find again.
        let valueCache = ValueResponseCache(storage: InMemoryResponseCache())
        let firstValue = makeTestNetworkConfiguration(baseURL: "https://api.example.com", responseCache: valueCache)
        let secondValue = makeTestNetworkConfiguration(baseURL: "https://api.example.com", responseCache: valueCache)
        #expect(firstValue.responseCacheMutations !== secondValue.responseCacheMutations)

        let firstWithoutCache = makeTestNetworkConfiguration(baseURL: "https://api.example.com")
        let secondWithoutCache = makeTestNetworkConfiguration(baseURL: "https://api.example.com")
        #expect(firstWithoutCache.responseCacheMutations !== secondWithoutCache.responseCacheMutations)
    }

    @Test("Sharing a coordinator keeps neither the cache nor the coordinator alive")
    func sharedCoordinatorDoesNotOutliveItsConfigurations() {
        let cacheReference: WeakReference<InMemoryResponseCache>
        let coordinatorReference: WeakReference<ResponseCacheMutationCoordinator>
        do {
            let cache = InMemoryResponseCache()
            let first = makeTestNetworkConfiguration(baseURL: "https://api.example.com", responseCache: cache)
            let second = makeTestNetworkConfiguration(baseURL: "https://api.example.com/v2", responseCache: cache)
            #expect(first.responseCacheMutations === second.responseCacheMutations)
            cacheReference = WeakReference(cache)
            coordinatorReference = WeakReference(first.responseCacheMutations)
        }
        #expect(cacheReference.value == nil)
        #expect(coordinatorReference.value == nil)
    }

    @Test("Only an actor or class cache is shared by identity; a struct is never boxed into one")
    func referenceTypeCheck() throws {
        let actorCache = InMemoryResponseCache()
        let classCache = ClassResponseCache()
        let valueCache = ValueResponseCache(storage: actorCache)

        // The check hands back the instance itself, not a copy or a box.
        let actorInstance = try #require(ResponseCacheMutationRegistry.sharedInstance(of: actorCache))
        let classInstance = try #require(ResponseCacheMutationRegistry.sharedInstance(of: classCache))
        #expect(ObjectIdentifier(actorInstance) == ObjectIdentifier(actorCache))
        #expect(ObjectIdentifier(classInstance) == ObjectIdentifier(classCache))
        #expect(ResponseCacheMutationRegistry.sharedInstance(of: valueCache) == nil)

        // Why the check cannot be `as AnyObject`: that cast succeeds for the
        // struct too, boxing it in a new object each time.
        let existential: any ResponseCache = valueCache
        let firstBox = existential as AnyObject
        let secondBox = existential as AnyObject
        #expect(ObjectIdentifier(firstBox) != ObjectIdentifier(secondBox))
    }

    @Test("Releasing a cache releases its registry entry once nothing holds its coordinator")
    func releasingTheCacheReleasesTheEntry() {
        let registry = ResponseCacheMutationRegistry()
        let cacheReference: WeakReference<InMemoryResponseCache>
        let coordinatorReference: WeakReference<ResponseCacheMutationCoordinator>
        do {
            let cache = InMemoryResponseCache()
            let coordinator = registry.coordinator(for: cache)
            #expect(registry.coordinator(for: cache) === coordinator)
            #expect(registry.entryCount == 1)
            cacheReference = WeakReference(cache)
            coordinatorReference = WeakReference(coordinator)
        }
        #expect(cacheReference.value == nil)
        #expect(coordinatorReference.value == nil)
        #expect(registry.entryCount == 0)
    }

    @Test("A cache at a released cache's address never inherits that cache's coordinator")
    func releasedCacheAddressIsNotInherited() {
        let registry = ResponseCacheMutationRegistry()
        // Every cache in this test is registered under one key, as a new
        // cache allocated at a released cache's address would be.
        let address = ObjectIdentifier(InMemoryResponseCache.self)
        let survivor: ResponseCacheMutationCoordinator
        let releasedReference: WeakReference<InMemoryResponseCache>
        do {
            let released = InMemoryResponseCache()
            survivor = registry.coordinator(for: released, key: address)
            #expect(registry.coordinator(for: released, key: address) === survivor)
            releasedReference = WeakReference(released)
        }
        // The cache is gone while something, such as an in-flight request,
        // still holds its coordinator.
        #expect(releasedReference.value == nil)

        let replacement = InMemoryResponseCache()
        let coordinator = registry.coordinator(for: replacement, key: address)
        #expect(coordinator !== survivor)
        #expect(registry.coordinator(for: replacement, key: address) === coordinator)
        #expect(registry.entryCount == 1)
    }
}
