import Foundation
import os

@testable import InnoNetwork
@testable import InnoNetworkDownload

/// Wires a `DownloadManager` against a stub `URLSession` and an in-memory
/// persistence store so retry / pause-resume / restore tests can drive
/// completions deterministically (no `.invalid` URL + real URLSession race).
///
/// - `stubSession` / `stubTask` expose the first task returned by
///   `makeDownloadTask(with:)`. Tests that expect multiple retries pre-queue
///   additional stubs via `stubSession.enqueue(_:)`.
/// - `persistence` is exposed so restore-path tests can inspect records
///   after the restore coordinator runs; pre-seeded records are supplied
///   via `prepopulatedRecords:` on init.
/// - `injectCompletion(...)` simulates the URLSession delegate's completion
///   callback and also cancels the live stub runtime task, mirroring the
///   prior `injectSyntheticCompletion` behavior.
final class StubDownloadHarness: Sendable {
    let manager: DownloadManager
    let stubSession: StubDownloadURLSession
    let stubTask: StubDownloadURLTask
    let stubTaskIdentifier: Int
    let persistence: DownloadTaskPersistence
    let store: InMemoryDownloadTaskStore
    let completionStager: DownloadCompletionStager
    let completionAdmissionGate: DownloadCompletionAdmissionGate
    /// The production session delegate wired to `manager`. Tests call its
    /// transport-independent entry points with stub tasks so the real
    /// delegate, event channel, and manager pipeline all run.
    let delegate: DownloadSessionDelegate

    private let callbacks: DownloadSessionDelegateCallbacks
    private let backgroundCompletionStore: BackgroundCompletionStore
    let sessionIdentifier: String

    init(
        maxRetryCount: Int = 2,
        maxTotalRetries: Int? = nil,
        retryDelay: TimeInterval = 0,
        networkMonitor: (any NetworkMonitoring)? = nil,
        waitsForNetworkChanges: Bool = false,
        networkChangeTimeout: TimeInterval? = 0.5,
        taskInactivityTimeout: Duration? = nil,
        clock: any InnoNetworkClock = SystemClock(),
        eventDeliveryPolicy: EventDeliveryPolicy = .default,
        allowsInsecureHTTP: Bool = false,
        acceptableStatusCodes: Set<Int> = DownloadHTTPStatusFailure.defaultAcceptableStatusCodes,
        backgroundTransfers: Bool = false,
        label: String = "stub",
        sessionIdentifier: String? = nil,
        persistenceBaseDirectoryURL: URL? = nil,
        suspendsAllDownloadTasks: Bool = false,
        failsRemovesInitially: Bool = false,
        prepopulatedRecords: [DownloadTaskPersistence.Record] = [],
        initialStub: StubDownloadURLTask? = nil,
        prequeuedStubs: [StubDownloadURLTask] = [],
        preinstalledStubs: [StubDownloadURLTask] = []
    ) throws {
        let identifier = sessionIdentifier ?? "test.download.\(label).\(UUID().uuidString)"
        self.sessionIdentifier = identifier

        let stubSession = StubDownloadURLSession()
        if suspendsAllDownloadTasks {
            stubSession.suspendAllDownloadTasks()
        }
        // Preinstall must happen *before* the manager's restore task runs
        // (which happens on init). Do it before manager construction.
        for stub in preinstalledStubs {
            stubSession.preinstall(stub)
        }
        // Default stub is enqueued first so it is consumed by the initial
        // `makeDownloadTask(with:)` call. Prequeued stubs are served in
        // order for subsequent calls (retry / resume). `initialStub` lets a
        // test give that first attempt a retained request, which a task
        // rebuilt from resume data needs to pass admission.
        let stubTask = initialStub ?? StubDownloadURLTask()
        stubSession.enqueue(stubTask)
        for stub in prequeuedStubs {
            stubSession.enqueue(stub)
        }
        self.stubSession = stubSession
        self.stubTask = stubTask
        self.stubTaskIdentifier = stubTask.taskIdentifier

        let store = InMemoryDownloadTaskStore(
            seed: prepopulatedRecords,
            shouldFailRemove: failsRemovesInitially
        )
        self.store = store
        let persistence = DownloadTaskPersistence(store: store)
        self.persistence = persistence
        let baseConfig = DownloadConfiguration(
            maxRetryCount: maxRetryCount,
            maxTotalRetries: maxTotalRetries ?? (maxRetryCount + 3),
            retryDelay: retryDelay,
            timeoutForRequest: 30,
            timeoutForResource: 60 * 60 * 24,
            taskInactivityTimeout: taskInactivityTimeout,
            allowsInsecureHTTP: allowsInsecureHTTP,
            acceptableStatusCodes: acceptableStatusCodes,
            sessionIdentifier: identifier,
            networkMonitor: networkMonitor,
            waitsForNetworkChanges: waitsForNetworkChanges,
            networkChangeTimeout: networkChangeTimeout,
            eventDeliveryPolicy: eventDeliveryPolicy,
            persistenceBaseDirectoryURL: persistenceBaseDirectoryURL
        )
        let config =
            backgroundTransfers
            ? baseConfig.backgroundTransfersEnabled()
            : baseConfig
        let completionStager = DownloadCompletionStager(
            directoryURL: DownloadCompletionStager.directoryURL(for: config)
        )
        let completionAdmissionGate = DownloadCompletionAdmissionGate()
        let callbacks = DownloadSessionDelegateCallbacks()
        let backgroundCompletionStore = BackgroundCompletionStore()
        let delegate = DownloadSessionDelegate(
            callbacks: callbacks,
            backgroundCompletionStore: backgroundCompletionStore,
            completionStager: completionStager,
            completionAdmissionGate: completionAdmissionGate,
            allowsInsecureHTTP: allowsInsecureHTTP,
            acceptableStatusCodes: config.acceptableStatusCodes
        )
        self.delegate = delegate
        self.completionStager = completionStager
        self.completionAdmissionGate = completionAdmissionGate
        self.callbacks = callbacks
        self.backgroundCompletionStore = backgroundCompletionStore
        stubSession.setInvalidationHandler {
            callbacks.handleInvalidation(nil)
        }

        self.manager = try DownloadManager(
            configuration: config,
            persistence: persistence,
            urlSession: stubSession,
            delegate: delegate,
            callbacks: callbacks,
            backgroundCompletionStore: backgroundCompletionStore,
            completionStager: completionStager,
            clock: clock
        )
    }

    /// Starts a new download and returns the created `DownloadTask`. Callers
    /// can then await `waitForRuntimeTaskIdentifier` to sync with the stub's
    /// registered taskIdentifier.
    func startDownload(
        url: URL = URL(string: "https://example.invalid/file.zip")!,
        destinationURL: URL = URL(fileURLWithPath: "/tmp/\(UUID().uuidString).zip"),
        tag: CancellationTag? = nil
    ) async -> DownloadTask {
        await manager.download(
            url: url,
            to: destinationURL,
            tag: tag
        )
    }

    /// Injects a synthetic completion directly into the actor for tests that
    /// need to await the terminal handling before asserting.
    func injectCompletion(
        taskIdentifier: Int,
        taskDescription: String? = nil,
        originalRequestURL: URL? = nil,
        currentRequestURL: URL? = nil,
        usesLastRequestURLs: Bool = true,
        location: URL? = nil,
        error: SendableUnderlyingError? = nil,
        resumeData: Data? = nil
    ) async {
        let inferredURL = usesLastRequestURLs ? stubSession.lastURL : nil
        await manager.handleCompletion(
            taskIdentifier: taskIdentifier,
            taskDescription: taskDescription,
            originalRequestURL: originalRequestURL ?? inferredURL,
            currentRequestURL: currentRequestURL ?? inferredURL,
            location: location,
            error: error,
            resumeData: resumeData
        )
    }

    func injectDelegateProgress(
        taskIdentifier: Int,
        bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        callbacks.handleProgress(
            taskIdentifier: taskIdentifier,
            bytesWritten: bytesWritten,
            totalBytesWritten: totalBytesWritten,
            totalBytesExpectedToWrite: totalBytesExpectedToWrite
        )
    }

    func injectDelegateCompletion(
        taskIdentifier: Int,
        taskDescription: String? = nil,
        originalRequestURL: URL? = nil,
        currentRequestURL: URL? = nil,
        usesLastRequestURLs: Bool = true,
        location: URL? = nil,
        error: SendableUnderlyingError? = nil
    ) {
        let inferredURL = usesLastRequestURLs ? stubSession.lastURL : nil
        callbacks.handleCompletion(
            taskIdentifier: taskIdentifier,
            taskDescription: taskDescription,
            originalRequestURL: originalRequestURL ?? inferredURL,
            currentRequestURL: currentRequestURL ?? inferredURL,
            location: location,
            error: error
        )
    }

    /// Hands a payload the test already journaled to the manager the way the
    /// delegate does right after staging it.
    func injectDelegateCompletion(
        taskIdentifier: Int,
        taskDescription: String,
        requestURL: URL,
        journaled completion: StagedCompletion
    ) {
        callbacks.handleCompletion(
            taskIdentifier: taskIdentifier,
            taskDescription: taskDescription,
            originalRequestURL: requestURL,
            currentRequestURL: requestURL,
            payload: .journaled(completion),
            error: nil
        )
    }

    func injectBackgroundEventsFinished() {
        callbacks.handleBackgroundEventsFinished(
            completion: backgroundCompletionStore.take()
        )
    }

    func handleBackgroundSessionCompletion(_ completion: @escaping @Sendable () -> Void) {
        manager.handleBackgroundSessionCompletion(sessionIdentifier, completion: completion)
    }
}
