import Foundation
import Testing

@testable import InnoNetworkUpload

@Suite("Upload restoration survives a cancelled caller", .serialized, .timeLimit(.minutes(1)))
struct UploadRestorationCancellationTests {
    enum FirstCaller: String, CaseIterable, Sendable {
        case restoreTasks
        case upload
    }

    @Test(
        "A caller cancelled while the session lists tasks does not leave restoration empty",
        arguments: FirstCaller.allCases
    )
    func cancelledFirstCallerKeepsRestorationAlive(firstCaller: FirstCaller) async throws {
        let gate = UploadListingGate()
        var mutableRequest = URLRequest(url: URL(string: "https://upload.example.test/files")!)
        mutableRequest.httpMethod = "POST"
        let request = mutableRequest
        let physical = StubUploadURLTask(
            taskIdentifier: 7,
            request: request,
            taskDescription: UploadTaskDescription.active(id: "restored"),
            state: .suspended
        )
        let (manager, _, _) = makeUploadHarness(
            configuration: .background(sessionIdentifier: "test.restore.cancel.\(firstCaller.rawValue)"),
            tasks: [physical],
            beforeListingTasks: { await gate.hold() },
            listsNothingWhenCancelled: true
        )
        let file = try makeTemporaryUploadFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

        let first = Task { () async throws -> [String] in
            switch firstCaller {
            case .restoreTasks:
                return await manager.restoreTasks().map(\.id)
            case .upload:
                _ = try await manager.upload(request, fromFile: file)
                return []
            }
        }
        await gate.waitUntilEntered()

        // Park a second caller behind the in-flight listing before the first
        // caller is cancelled. The waiter count is the barrier, not a delay.
        let parkedBefore = await manager.restorationWaiterCount
        let waiter = Task { await manager.restoreTasks().map(\.id) }
        while await manager.restorationWaiterCount < parkedBefore + 1 {
            await Task.yield()
        }

        first.cancel()
        await gate.open()

        #expect(await waiter.value == ["restored"])
        switch firstCaller {
        case .restoreTasks:
            #expect(try await first.value == ["restored"])
        case .upload:
            await #expect(throws: UploadError.cancelled) { _ = try await first.value }
        }
        #expect(await manager.restoreTasks().map(\.id) == ["restored"])
        #expect(await manager.task(withId: "restored")?.state == .uploading)
        #expect(physical.resumeCount == 1)
        #expect(physical.cancelCount == 0)
        await manager.shutdown()
    }

    @Test("Shutdown still ends an in-flight restoration with an empty result")
    func shutdownDuringListingReturnsEmpty() async {
        let gate = UploadListingGate()
        var request = URLRequest(url: URL(string: "https://upload.example.test/files")!)
        request.httpMethod = "POST"
        let physical = StubUploadURLTask(taskIdentifier: 8, request: request, taskDescription: "restored")
        let (manager, _, _) = makeUploadHarness(
            configuration: .background(sessionIdentifier: "test.restore.cancel.shutdown"),
            tasks: [physical],
            beforeListingTasks: { await gate.hold() },
            listsNothingWhenCancelled: true
        )
        let restoration = Task { await manager.restoreTasks() }
        await gate.waitUntilEntered()
        let parkedBefore = await manager.restorationWaiterCount
        let waiter = Task { await manager.restoreTasks() }
        while await manager.restorationWaiterCount < parkedBefore + 1 {
            await Task.yield()
        }

        await manager.shutdown()
        #expect(await waiter.value.isEmpty)
        await gate.open()
        #expect(await restoration.value.isEmpty)
        #expect(await manager.restoreTasks().isEmpty)
        #expect(await manager.allTasks().isEmpty)
        #expect(physical.resumeCount == 0)
    }
}

/// A one-shot barrier: `hold()` reports entry and parks until `open()`.
actor UploadListingGate {
    private var entered = false
    private var opened = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func hold() async {
        entered = true
        for waiter in entryWaiters { waiter.resume() }
        entryWaiters.removeAll()
        if !opened {
            await withCheckedContinuation { releaseWaiters.append($0) }
        }
    }

    func waitUntilEntered() async {
        if !entered {
            await withCheckedContinuation { entryWaiters.append($0) }
        }
    }

    func open() {
        opened = true
        for waiter in releaseWaiters { waiter.resume() }
        releaseWaiters.removeAll()
    }
}
