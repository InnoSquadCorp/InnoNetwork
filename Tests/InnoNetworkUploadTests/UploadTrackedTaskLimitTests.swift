import Foundation
import Testing

@testable import InnoNetworkUpload

@Suite("Upload tracked-task limit counts live work", .serialized, .timeLimit(.minutes(1)))
struct UploadTrackedTaskLimitTests {
    @Test("A default manager keeps accepting uploads after more than 256 have finished")
    func finishedUploadsDoNotConsumeTheLiveLimit() async throws {
        let (manager, session, channel) = makeUploadHarness(configuration: .safeDefaults())
        let file = try makeTemporaryUploadFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let request = Self.request()
        let limit = UploadResourcePolicy.safeDefaults.maximumTrackedTasks
        let total = limit + 44

        for _ in 0..<total {
            let operation = try await manager.upload(request, fromFile: file)
            let systemTask = try #require(session.latestTask)
            Self.complete(systemTask, request: request, statusCode: 200, on: channel)
            await drainUploadDelegateEvents(manager, channel)
            #expect(await operation.task.state == .completed)
        }

        // Terminal history is still governed only by the (unbounded) retention policy.
        #expect(await manager.allTasks().count == total)
        await manager.shutdown()
    }

    @Test("An explicit limit refuses live uploads and retries until live work finishes")
    func explicitLimitBoundsLiveUploadsAndRetries() async throws {
        let policy = UploadResourcePolicy(
            maximumTrackedTasks: 2,
            maximumBufferedDelegateEvents: 8,
            maximumBufferedDelegateBytes: 1_024,
            maximumPendingUnknownTasks: 4
        )
        let (manager, session, channel) = makeUploadHarness(
            configuration: .advanced(resourcePolicy: policy)
        )
        let file = try makeTemporaryUploadFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        var mutableRequest = Self.request()
        mutableRequest.setValue("live-limit", forHTTPHeaderField: "Idempotency-Key")
        let request = mutableRequest

        let first = try await manager.upload(request, fromFile: file)
        let firstSystemTask = try #require(session.latestTask)
        _ = try await manager.upload(request, fromFile: file)
        let secondSystemTask = try #require(session.latestTask)
        await #expect(throws: UploadError.resourceLimitExceeded(limit: 2)) {
            _ = try await manager.upload(request, fromFile: file)
        }
        #expect(session.taskCount == 2)

        // A failed upload stays retained but no longer occupies a live slot.
        Self.complete(firstSystemTask, request: request, statusCode: 503, on: channel)
        await drainUploadDelegateEvents(manager, channel)
        #expect(await first.task.state == .failed)
        _ = try await manager.upload(request, fromFile: file)
        #expect(session.taskCount == 3)

        // Retrying turns the retained terminal task back into live work, so it
        // honours the same limit and leaves the failed task untouched.
        await #expect(throws: UploadError.resourceLimitExceeded(limit: 2)) {
            _ = try await manager.retry(first.task, with: request, fromFile: file)
        }
        #expect(await first.task.state == .failed)
        #expect(session.taskCount == 3)

        Self.complete(secondSystemTask, request: request, statusCode: 200, on: channel)
        await drainUploadDelegateEvents(manager, channel)
        let retried = try await manager.retry(first.task, with: request, fromFile: file)
        #expect(retried.task === first.task)
        #expect(await first.task.state == .uploading)
        #expect(session.taskCount == 4)
        await #expect(throws: UploadError.resourceLimitExceeded(limit: 2)) {
            _ = try await manager.upload(request, fromFile: file)
        }
        #expect(await manager.allTasks().count == 3)
        await manager.shutdown()
    }

    @Test("A background completion is adopted even while live work fills the limit")
    func completionAdoptionIsNotDroppedAtTheLimit() async throws {
        let policy = UploadResourcePolicy(
            maximumTrackedTasks: 1,
            maximumBufferedDelegateEvents: 8,
            maximumBufferedDelegateBytes: 1_024,
            maximumPendingUnknownTasks: 4
        )
        let (manager, session, channel) = makeUploadHarness(
            configuration: .background(sessionIdentifier: "test.limit.adoption", resourcePolicy: policy)
        )
        let file = try makeTemporaryUploadFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let request = Self.request()
        let live = try await manager.upload(request, fromFile: file)
        #expect(session.taskCount == 1)

        let finished = StubUploadURLTask(taskIdentifier: 99, request: request, taskDescription: "adopted")
        Self.complete(finished, request: request, statusCode: 200, on: channel)
        await drainUploadDelegateEvents(manager, channel)

        #expect(await manager.task(withId: "adopted")?.state == .completed)
        #expect(await live.task.state == .uploading)
        await #expect(throws: UploadError.resourceLimitExceeded(limit: 1)) {
            _ = try await manager.upload(request, fromFile: file)
        }
        await manager.shutdown()
    }

    @Test("A suspended adoption does not take the live slot of a restored running upload")
    func suspendedAdoptionLeavesLiveSlotForRestoration() async throws {
        let policy = UploadResourcePolicy(
            maximumTrackedTasks: 1,
            maximumBufferedDelegateEvents: 8,
            maximumBufferedDelegateBytes: 1_024,
            maximumPendingUnknownTasks: 4
        )
        let listingGate = UploadListingGate()
        let adoptionGate = UploadListingGate()
        let request = Self.request()
        let running = StubUploadURLTask(
            taskIdentifier: 5,
            request: request,
            taskDescription: UploadTaskDescription.active(id: "live"),
            state: .running
        )
        let (manager, _, channel) = makeUploadHarness(
            configuration: .background(sessionIdentifier: "test.limit.adoption.restore", resourcePolicy: policy),
            tasks: [running],
            beforeListingTasks: { await listingGate.hold() },
            adoptionPreparationHook: { _ in await adoptionGate.hold() }
        )

        let restoration = Task { await manager.restoreTasks().map(\.id) }
        await listingGate.waitUntilEntered()
        let finished = StubUploadURLTask(taskIdentifier: 99, request: request, taskDescription: "adopted")
        Self.complete(finished, request: request, statusCode: 200, on: channel)
        // The adoption is now registered but not yet terminal. The restoration
        // runs on the manager while the adoption is parked in its hook.
        await adoptionGate.waitUntilEntered()
        await listingGate.open()
        let restored = await restoration.value
        await adoptionGate.open()
        await drainUploadDelegateEvents(manager, channel)

        // Adopted completions belong to the restored set as well.
        #expect(restored == ["adopted", "live"])
        #expect(running.cancelCount == 0)
        #expect(await manager.task(withId: "live")?.state == .uploading)
        #expect(await manager.task(withId: "adopted")?.state == .completed)
        await manager.shutdown()
    }

    private static func request() -> URLRequest {
        var request = URLRequest(url: URL(string: "https://upload.example.test/files")!)
        request.httpMethod = "POST"
        return request
    }

    private static func complete(
        _ systemTask: StubUploadURLTask,
        request: URLRequest,
        statusCode: Int,
        on channel: UploadDelegateEventChannel
    ) {
        channel.send(
            .completed(
                taskIdentifier: systemTask.taskIdentifier,
                taskDescription: systemTask.taskDescription,
                originalRequest: request,
                currentRequest: request,
                response: HTTPURLResponse(
                    url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: nil
                ),
                error: nil
            )
        )
    }
}
