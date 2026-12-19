import Foundation
import os

/// Tracks the cancel handlers for requests currently dispatched through a
/// ``DefaultNetworkClient``.
///
/// Each entry is a `@Sendable () -> Void` closure that calls `cancel()` on the
/// inner work `Task`, so a single `cancelAll()` or terminal shutdown can
/// interrupt every request in flight without the client having to expose its
/// `Task`s. The registry is package-scoped because external consumers should
/// drive cancellation through ``DefaultNetworkClient/cancelAll()`` rather than
/// poke at this storage directly.
package final class InFlightRegistry: Sendable {
    private struct Entry: Sendable {
        let tag: CancellationTag?
        let cancelHandler: @Sendable () -> Void
    }

    package struct Generation: Sendable, Equatable {
        fileprivate let global: UInt64
        fileprivate let tag: UInt64
        /// The tag whose cancellation count this capture keeps alive until
        /// it is registered.
        fileprivate let heldTag: CancellationTag?
    }

    /// A tag's cancellation count. Only a captured generation or a registered
    /// entry for the tag can observe it, so it is kept while one of them
    /// exists and dropped with the last, instead of growing with every
    /// distinct tag ever cancelled.
    private struct TagState: Sendable {
        var generation: UInt64 = 0
        /// Captured generations not yet registered plus registered entries.
        var holds = 0
    }

    private struct State: Sendable {
        var entries: [UUID: Entry] = [:]
        var globalGeneration: UInt64 = 0
        var tags: [CancellationTag: TagState] = [:]
        var isTerminal = false
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    package init() {}

    /// Captures the cancellation state a later ``register(id:tag:generation:cancelHandler:)``
    /// is judged against. A capture for a tag must be registered.
    package func generation(for tag: CancellationTag? = nil) -> Generation {
        state.withLock { state in
            guard let tag else {
                return Generation(global: state.globalGeneration, tag: 0, heldTag: nil)
            }
            state.tags[tag, default: TagState()].holds += 1
            return Generation(
                global: state.globalGeneration,
                tag: state.tags[tag]?.generation ?? 0,
                heldTag: tag
            )
        }
    }

    package func register(
        id: UUID,
        tag: CancellationTag? = nil,
        generation: Generation? = nil,
        cancelHandler: @escaping @Sendable () -> Void
    ) {
        let shouldCancel = state.withLock { state in
            let heldTag = generation?.heldTag
            var isCancelled = state.isTerminal
            if !isCancelled, let generation {
                if generation.global != state.globalGeneration {
                    isCancelled = true
                } else if let tag, generation.tag != (state.tags[tag]?.generation ?? 0) {
                    isCancelled = true
                }
            }
            if isCancelled {
                if let heldTag { Self.release(heldTag, in: &state) }
                return true
            }
            // The capture's hold passes to the entry.
            if let tag, tag != heldTag {
                state.tags[tag, default: TagState()].holds += 1
            }
            if let heldTag, heldTag != tag {
                Self.release(heldTag, in: &state)
            }
            let entry = Entry(tag: tag, cancelHandler: cancelHandler)
            if let replaced = state.entries.updateValue(entry, forKey: id), let replacedTag = replaced.tag {
                Self.release(replacedTag, in: &state)
            }
            return false
        }
        if shouldCancel {
            cancelHandler()
        }
    }

    package func deregister(id: UUID) {
        state.withLock { state in
            if let removed = state.entries.removeValue(forKey: id), let tag = removed.tag {
                Self.release(tag, in: &state)
            }
        }
    }

    package func cancelAll() {
        let handlers = state.withLock { state -> [@Sendable () -> Void] in
            state.globalGeneration &+= 1
            return Self.removeAllEntries(in: &state)
        }
        for handler in handlers {
            handler()
        }
    }

    package func shutdownAll() {
        let handlers = state.withLock { state -> [@Sendable () -> Void] in
            guard !state.isTerminal else { return [] }
            state.isTerminal = true
            state.globalGeneration &+= 1
            return Self.removeAllEntries(in: &state)
        }
        for handler in handlers {
            handler()
        }
    }

    /// Cancel only the in-flight requests registered with the supplied tag.
    /// Requests registered without a tag, and requests with a different tag,
    /// are left alone. Matching entries are removed from the registry.
    package func cancelAll(matching tag: CancellationTag) {
        let handlers = state.withLock { state -> [@Sendable () -> Void] in
            // With no capture or entry holding the tag, nothing can observe
            // the count, so it is not kept.
            state.tags[tag]?.generation &+= 1
            var handlers: [@Sendable () -> Void] = []
            handlers.reserveCapacity(state.entries.count)
            var retained: [UUID: Entry] = [:]
            retained.reserveCapacity(state.entries.count)
            for (id, entry) in state.entries {
                if entry.tag == tag {
                    handlers.append(entry.cancelHandler)
                } else {
                    retained[id] = entry
                }
            }
            state.entries = retained
            for _ in handlers {
                Self.release(tag, in: &state)
            }
            return handlers
        }
        for handler in handlers {
            handler()
        }
    }

    package var inFlightCount: Int {
        state.withLock { $0.entries.count }
    }

    /// The tags whose cancellation counts are kept. Test-visible.
    package var trackedTagCount: Int {
        state.withLock { $0.tags.count }
    }

    private static func removeAllEntries(in state: inout State) -> [@Sendable () -> Void] {
        let removed = Array(state.entries.values)
        state.entries.removeAll()
        var handlers: [@Sendable () -> Void] = []
        handlers.reserveCapacity(removed.count)
        for entry in removed {
            handlers.append(entry.cancelHandler)
            if let tag = entry.tag {
                release(tag, in: &state)
            }
        }
        return handlers
    }

    private static func release(_ tag: CancellationTag, in state: inout State) {
        guard var tagState = state.tags[tag] else { return }
        tagState.holds -= 1
        state.tags[tag] = tagState.holds > 0 ? tagState : nil
    }
}


package final class InFlightTaskHandle: Sendable {
    private struct State {
        var task: Task<Void, Never>?
        var isCancelled = false
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    package init() {}

    package func attach(_ task: Task<Void, Never>) {
        let shouldCancel = state.withLock { state in
            state.task = task
            return state.isCancelled
        }
        if shouldCancel {
            task.cancel()
        }
    }

    package func cancel() {
        let task = state.withLock { state -> Task<Void, Never>? in
            state.isCancelled = true
            return state.task
        }
        task?.cancel()
    }
}


package final class TaskStartGate: Sendable {
    private struct State {
        var isOpen = false
        var continuations: [UUID: CheckedContinuation<Bool, Never>] = [:]
        var cancelledWaiters: Set<UUID> = []
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    package init() {}

    package func wait() async -> Bool {
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediateResult = state.withLock { state -> Bool? in
                    if state.cancelledWaiters.remove(waiterID) != nil || Task.isCancelled {
                        return false
                    }
                    if state.isOpen {
                        return true
                    }
                    state.continuations[waiterID] = continuation
                    return nil
                }
                if let immediateResult {
                    continuation.resume(returning: immediateResult)
                }
            }
        } onCancel: {
            let continuation = state.withLock { state -> CheckedContinuation<Bool, Never>? in
                if let continuation = state.continuations.removeValue(forKey: waiterID) {
                    return continuation
                }
                if !state.isOpen {
                    state.cancelledWaiters.insert(waiterID)
                }
                return nil
            }
            continuation?.resume(returning: false)
        }
    }

    package func open() {
        let continuations: [CheckedContinuation<Bool, Never>] = state.withLock { state in
            guard !state.isOpen else { return [] }
            state.isOpen = true
            let continuations = Array(state.continuations.values)
            state.continuations.removeAll()
            return continuations
        }
        for continuation in continuations {
            continuation.resume(returning: true)
        }
    }
}
