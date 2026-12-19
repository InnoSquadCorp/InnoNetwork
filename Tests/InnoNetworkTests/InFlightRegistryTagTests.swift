import Foundation
import Testing
import os

@testable import InnoNetwork

@Suite("Tag cancellation state of the in-flight registry")
struct InFlightRegistryTagTests {
    private final class CancelFlag: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: false)

        var isSet: Bool { state.withLock { $0 } }

        func set() { state.withLock { $0 = true } }
    }

    @Test("Cancelling tags with nothing in flight keeps no state")
    func cancellingIdleTagsKeepsNoState() {
        let registry = InFlightRegistry()

        for index in 0..<200 {
            registry.cancelAll(matching: CancellationTag("idle-\(index)"))
        }

        #expect(registry.trackedTagCount == 0)
    }

    @Test("A tagged request leaves no state once it ends or is cancelled")
    func endedTaggedRequestsLeaveNoState() {
        let registry = InFlightRegistry()
        let finished = CancellationTag("finished")
        let cancelled = CancellationTag("cancelled")
        let flag = CancelFlag()

        let finishedID = UUID()
        registry.register(
            id: finishedID,
            tag: finished,
            generation: registry.generation(for: finished),
            cancelHandler: {}
        )
        registry.register(
            id: UUID(),
            tag: cancelled,
            generation: registry.generation(for: cancelled),
            cancelHandler: { flag.set() }
        )
        #expect(registry.trackedTagCount == 2)

        registry.deregister(id: finishedID)
        registry.cancelAll(matching: cancelled)

        #expect(flag.isSet)
        #expect(registry.inFlightCount == 0)
        #expect(registry.trackedTagCount == 0)
    }

    @Test("A cancellation between the capture and the registration still cancels the request")
    func cancellationBeforeRegistrationStillCancels() {
        let registry = InFlightRegistry()
        let tag = CancellationTag("racing")
        let other = CancellationTag("other")
        let flag = CancelFlag()
        let otherFlag = CancelFlag()

        let generation = registry.generation(for: tag)
        let otherGeneration = registry.generation(for: other)
        registry.cancelAll(matching: tag)
        registry.register(id: UUID(), tag: tag, generation: generation, cancelHandler: { flag.set() })
        registry.register(id: UUID(), tag: other, generation: otherGeneration, cancelHandler: { otherFlag.set() })

        #expect(flag.isSet)
        #expect(!otherFlag.isSet)
        #expect(registry.inFlightCount == 1)
        #expect(registry.trackedTagCount == 1)
    }

    @Test("Cancelling everything drops the state of every tag")
    func cancellingEverythingDropsTagState() {
        let registry = InFlightRegistry()
        for index in 0..<10 {
            let tag = CancellationTag("bulk-\(index)")
            registry.register(id: UUID(), tag: tag, generation: registry.generation(for: tag), cancelHandler: {})
        }
        #expect(registry.trackedTagCount == 10)

        registry.cancelAll()

        #expect(registry.inFlightCount == 0)
        #expect(registry.trackedTagCount == 0)
    }
}
