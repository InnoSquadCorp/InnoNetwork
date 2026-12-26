import Foundation
import InnoNetworkTestSupport
import Testing
import os

@testable import InnoNetworkWebSocket

@Suite("WebSocket Configuration Tests")
struct WebSocketConfigurationTests {

    @Test("Safe defaults configuration has expected values")
    func safeDefaultsConfiguration() {
        let config = WebSocketConfiguration.safeDefaults()

        #expect(config.maxConnectionsPerHost == 5)
        #expect(config.connectionTimeout == 30)
        #expect(config.heartbeatInterval == 30)
        #expect(config.pongTimeout == 10)
        #expect(config.maxMissedPongs == 1)
        #expect(config.reconnectDelay == 1.0)
        #expect(config.reconnectJitterRatio == 0.2)
        #expect(config.maxReconnectDelay == 0)
        #expect(config.maxReconnectAttempts == 5)
        #expect(config.allowsCellularAccess == true)
        #expect(config.allowsInsecureWebSocket == false)
    }

    @Test("maxReconnectDelay is opt-in by default")
    func maxReconnectDelayDefaultIsDisabled() {
        #expect(WebSocketConfiguration.safeDefaults().maxReconnectDelay == 0)
    }

    @Test("Negative maxReconnectDelay clamps to zero (cap disabled)")
    func negativeMaxReconnectDelayClampsToZero() {
        let config = WebSocketConfiguration(maxReconnectDelay: -5)
        #expect(config.maxReconnectDelay == 0)
    }

    @Test("advanced packs start with cap disabled")
    func advancedPacksDefaultToDisabledCap() {
        let config = WebSocketConfiguration.advanced()
        #expect(config.maxReconnectDelay == 0)
    }

    @Test("advanced packs can override reconnect tuning")
    func advancedPacksOverride() {
        let config = WebSocketConfiguration.advanced(
            connection: WebSocketConnectionPack(
                connectionTimeout: 60,
                allowsInsecureWebSocket: true
            ),
            reconnect: WebSocketReconnectPack(delay: 2, maxAttempts: 12)
        )

        #expect(config.connectionTimeout == 60)
        #expect(config.reconnectDelay == 2)
        #expect(config.maxReconnectAttempts == 12)
        #expect(config.allowsInsecureWebSocket)
    }

    @Test("advanced pack defaults preserve the high-tuning preset")
    func advancedPackDefaultsPreservePreset() {
        let config = WebSocketConfiguration.advanced()

        #expect(config.maxConnectionsPerHost == 8)
        #expect(config.connectionTimeout == 45)
        #expect(config.heartbeatInterval == 15)
        #expect(config.pongTimeout == 5)
        #expect(config.maxMissedPongs == 2)
        #expect(config.reconnectDelay == 0.5)
        #expect(config.reconnectJitterRatio == 0.1)
        #expect(config.maxReconnectDelay == 0)
        #expect(config.maxReconnectAttempts == 8)
        #expect(config.reconnectMaxTotalDuration == 0)
        #expect(config.allowsCellularAccess)
        #expect(config.allowsInsecureWebSocket == false)
        #expect(config.requestHeaders.isEmpty)
        #expect(config.handshakeRequestAdapters.isEmpty)
        #expect(config.eventDeliveryPolicy.maxBufferedEventsPerPartition == 512)
        #expect(config.eventDeliveryPolicy.maxBufferedEventsPerConsumer == 512)
        #expect(config.eventMetricsReporter == nil)
        #expect(config.sendQueueLimit == 512)
        #expect(config.sendQueueOverflowPolicy == .fail)
        #expect(config.closeHandshakeTimeout == .seconds(3))
        #expect(config.maximumMessageSize == 1 * 1024 * 1024)
        #expect(config.permessageDeflateEnabled == false)
    }

    @Test("WebSocket admission rejects insecure and ambiguous URLs before URLSession")
    func webSocketURLAdmissionRejectsBeforeTransport() async {
        let rejectedURLs = [
            URL(string: "ws://example.invalid/socket")!,
            URL(string: "wss://user:secret@example.invalid/socket")!,
            URL(string: "wss://example.invalid/a/%2e%2e/socket")!,
            URL(string: "wss://example.invalid/socket#fragment")!,
        ]

        for url in rejectedURLs {
            let configuration = WebSocketConfiguration(
                heartbeatInterval: 0,
                maxReconnectAttempts: 0,
            )
            let session = StubWebSocketURLSession()
            let callbacks = WebSocketSessionDelegateCallbacks()
            let delegate = WebSocketSessionDelegate(
                callbacks: callbacks,
            )
            let manager = WebSocketManager(
                configuration: configuration,
                urlSession: session,
                delegate: delegate,
                callbacks: callbacks
            )

            let task = await manager.connect(url: url)
            #expect(await task.state == .failed)
            #expect(await task.error == .invalidURL("Rejected by URL admission policy"))
            #expect(session.requests.isEmpty)
            #expect(session.createdTasks.isEmpty)

            let shutdown = Task { await manager.shutdown() }
            #expect(await session.waitForInvalidation())
            callbacks.handleInvalidation(nil)
            await shutdown.value
        }
    }

    @Test("WebSocket configuration can explicitly opt into plain WS")
    func webSocketInsecureOptIn() async {
        let configuration = WebSocketConfiguration(
            heartbeatInterval: 0,
            maxReconnectAttempts: 0,
            allowsInsecureWebSocket: true,
        )
        let session = StubWebSocketURLSession()
        let callbacks = WebSocketSessionDelegateCallbacks()
        let delegate = WebSocketSessionDelegate(
            callbacks: callbacks,
        )
        let manager = WebSocketManager(
            configuration: configuration,
            urlSession: session,
            delegate: delegate,
            callbacks: callbacks
        )

        _ = await manager.connect(url: URL(string: "ws://localhost/socket")!)
        #expect(session.requests.count == 1)
        #expect(session.lastRequest?.url?.scheme == "ws")

        let shutdown = Task { await manager.shutdown() }
        #expect(await session.waitForInvalidation())
        callbacks.handleInvalidation(nil)
        await shutdown.value
    }

    @Test("Custom configuration is applied correctly")
    func customConfiguration() {
        let config = WebSocketConfiguration(
            maxConnectionsPerHost: 10,
            connectionTimeout: 60,
            heartbeatInterval: 15,
            pongTimeout: 6,
            maxMissedPongs: 2,
            reconnectDelay: 2.0,
            reconnectJitterRatio: 0.1,
            maxReconnectDelay: 12.0,
            maxReconnectAttempts: 10,
            allowsCellularAccess: false,
            requestHeaders: ["Authorization": "Bearer token"]
        )

        #expect(config.maxConnectionsPerHost == 10)
        #expect(config.connectionTimeout == 60)
        #expect(config.heartbeatInterval == 15)
        #expect(config.pongTimeout == 6)
        #expect(config.maxMissedPongs == 2)
        #expect(config.reconnectDelay == 2.0)
        #expect(config.reconnectJitterRatio == 0.1)
        #expect(config.maxReconnectDelay == 12.0)
        #expect(config.maxReconnectAttempts == 10)
        #expect(config.allowsCellularAccess == false)
        #expect(config.requestHeaders["Authorization"] == "Bearer token")
    }

    @Test("closeHandshakeTimeout default is three seconds and clamps negatives")
    func closeHandshakeTimeoutClampingAndDefault() {
        #expect(WebSocketConfiguration.safeDefaults().closeHandshakeTimeout == .seconds(3))
        let custom = WebSocketConfiguration(closeHandshakeTimeout: .seconds(7))
        #expect(custom.closeHandshakeTimeout == .seconds(7))
        let clamped = WebSocketConfiguration(closeHandshakeTimeout: .seconds(-2))
        #expect(clamped.closeHandshakeTimeout == .zero)
        let advanced = WebSocketConfiguration.advanced(
            liveness: WebSocketLivenessPack(closeHandshakeTimeout: .milliseconds(500))
        )
        #expect(advanced.closeHandshakeTimeout == .milliseconds(500))
    }

    @Test("Handshake adapters run for each connection request after static headers")
    func handshakeAdaptersRunForEachConnectionRequest() async throws {
        let tokenStore = WebSocketHandshakeTokenStore(tokens: ["first", "second"])
        let config = WebSocketConfiguration(
            heartbeatInterval: 0,
            requestHeaders: ["Authorization": "Bearer stale"],
            handshakeRequestAdapters: [
                WebSocketHandshakeRequestAdapter { request in
                    var adapted = request
                    let token = await tokenStore.next()
                    adapted.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                    adapted.setValue(
                        request.value(forHTTPHeaderField: "Sec-WebSocket-Protocol") ?? "none",
                        forHTTPHeaderField: "X-Observed-Subprotocol"
                    )
                    return adapted
                }
            ]
        )
        let stubSession = StubWebSocketURLSession()
        let firstURLTask = StubWebSocketURLTask(taskIdentifier: 101)
        let secondURLTask = StubWebSocketURLTask(taskIdentifier: 102)
        stubSession.enqueue(firstURLTask)
        stubSession.enqueue(secondURLTask)
        let callbacks = WebSocketSessionDelegateCallbacks()
        let delegate = WebSocketSessionDelegate(
            callbacks: callbacks,
        )
        let manager = WebSocketManager(
            configuration: config,
            urlSession: stubSession,
            delegate: delegate,
            callbacks: callbacks
        )
        let url = URL(string: "wss://example.invalid/socket")!

        _ = await manager.connect(url: url, subprotocols: ["graphql-ws"])
        _ = await manager.connect(url: url)

        let requests = stubSession.requests
        let firstRequest = try #require(requests.first)
        let secondRequest = try #require(requests.dropFirst().first)
        #expect(firstRequest.value(forHTTPHeaderField: "Authorization") == "Bearer first")
        #expect(secondRequest.value(forHTTPHeaderField: "Authorization") == "Bearer second")
        #expect(firstRequest.value(forHTTPHeaderField: "Sec-WebSocket-Protocol") == "graphql-ws")
        #expect(firstRequest.value(forHTTPHeaderField: "X-Observed-Subprotocol") == "graphql-ws")
        #expect(secondRequest.value(forHTTPHeaderField: "X-Observed-Subprotocol") == "none")
        #expect(firstURLTask.resumeCount == 1)
        #expect(secondURLTask.resumeCount == 1)

        manager.handleDisconnected(
            taskIdentifier: firstURLTask.taskIdentifier,
            closeCode: .normalClosure,
            reason: nil
        )
        manager.handleDisconnected(
            taskIdentifier: secondURLTask.taskIdentifier,
            closeCode: .normalClosure,
            reason: nil
        )
    }

    @Test("Handshake adapters cannot bypass URL admission")
    func handshakeAdapterURLIsRevalidated() async {
        let config = WebSocketConfiguration(
            heartbeatInterval: 0,
            reconnectDelay: 0,
            maxReconnectAttempts: 0,
            handshakeRequestAdapters: [
                WebSocketHandshakeRequestAdapter { request in
                    var adapted = request
                    adapted.url = URL(string: "ws://user:secret@example.invalid/a/%2e%2e/socket")!
                    return adapted
                }
            ]
        )
        let session = StubWebSocketURLSession()
        let callbacks = WebSocketSessionDelegateCallbacks()
        let delegate = WebSocketSessionDelegate(
            callbacks: callbacks,
        )
        let manager = WebSocketManager(
            configuration: config,
            urlSession: session,
            delegate: delegate,
            callbacks: callbacks
        )

        let task = await manager.connect(url: URL(string: "wss://example.invalid/socket")!)
        #expect(await task.state == .failed)
        #expect(session.requests.isEmpty)
        #expect(session.createdTasks.isEmpty)

        let shutdown = Task { await manager.shutdown() }
        #expect(await session.waitForInvalidation())
        callbacks.handleInvalidation(nil)
        await shutdown.value
    }

    @Test("URLSessionConfiguration is created correctly")
    func urlSessionConfiguration() {
        let config = WebSocketConfiguration(
            maxConnectionsPerHost: 4,
            connectionTimeout: 45,
            allowsCellularAccess: false,
        )

        let sessionConfig = config.makeURLSessionConfiguration()

        #expect(sessionConfig.timeoutIntervalForRequest == 45)
        #expect(sessionConfig.allowsCellularAccess == false)
        #expect(sessionConfig.httpMaximumConnectionsPerHost == 4)
    }

    @Test("Negative values are clamped to safe bounds")
    func negativeValueClamping() {
        let config = WebSocketConfiguration(
            maxConnectionsPerHost: -1,
            connectionTimeout: -10,
            heartbeatInterval: -5,
            pongTimeout: -3,
            maxMissedPongs: -2,
            reconnectDelay: -1,
            reconnectJitterRatio: -0.5,
            maxReconnectDelay: -5,
            maxReconnectAttempts: -4
        )

        #expect(config.maxConnectionsPerHost == 1)
        #expect(config.connectionTimeout == 0)
        #expect(config.heartbeatInterval == 0)
        #expect(config.pongTimeout == 0)
        #expect(config.maxMissedPongs == 1)
        #expect(config.reconnectDelay == 0)
        #expect(config.reconnectJitterRatio == 0)
        #expect(config.maxReconnectDelay == 0)
        #expect(config.maxReconnectAttempts == 0)
    }
}


private actor WebSocketHandshakeTokenStore {
    private var tokens: [String]

    init(tokens: [String]) {
        self.tokens = tokens
    }

    func next() -> String {
        guard !tokens.isEmpty else { return "" }
        return tokens.removeFirst()
    }
}


@Suite("WebSocket Task Tests")
struct WebSocketTaskTests {

    @Test("Task is created with correct initial state")
    func initialState() async {
        let url = URL(string: "wss://echo.websocket.org")!
        let task = WebSocketTask(url: url)

        #expect(await task.state == .idle)
        #expect(await task.attemptedReconnectCount == 0)
        #expect(await task.error == nil)
        #expect(await task.closeCode == nil)
    }

    @Test("Task is created with subprotocols")
    func withSubprotocols() async {
        let url = URL(string: "wss://echo.websocket.org")!
        let subprotocols = ["graphql-ws", "mqtt"]
        let task = WebSocketTask(url: url, subprotocols: subprotocols)

        #expect(await task.subprotocols == subprotocols)
    }

    @Test("Task state can be updated")
    func stateUpdate() async {
        let url = URL(string: "wss://echo.websocket.org")!
        let task = WebSocketTask(url: url)

        await task.restoreStateForTesting(.connecting)
        #expect(await task.state == .connecting)

        let result = await task.updateState(.connected)
        #expect(result == .applied(previous: .connecting, next: .connected))
        #expect(await task.state == .connected)
    }

    @Test("State helpers synchronize lifecycle metadata")
    func stateHelpersSynchronizeLifecycleMetadata() async {
        let url = URL(string: "wss://echo.websocket.org")!
        let task = WebSocketTask(url: url)

        let connecting = await task.applyLifecycleEvent(.connect)
        _ = await task.applyLifecycleEvent(
            .failure(
                generation: connecting.state.generation,
                disposition: .transportFailure(.pingTimeout),
                error: .pingTimeout
            ),
            context: .init(reconnectAction: .terminal)
        )
        #expect(await task.state == .failed)
        #expect(await task.error == .pingTimeout)
        #expect(await task.closeDisposition == .transportFailure(.pingTimeout))

        let result = await task.updateState(.connecting)
        #expect(result == .rejected(previous: .failed, next: .connecting))
        #expect(await task.error == .pingTimeout)
        #expect(await task.closeDisposition == .transportFailure(.pingTimeout))

        // Terminal handles are immutable in production. The test-only restore
        // hook still lets this metadata synchronization test exercise a fresh
        // nonterminal state without weakening the public lifecycle contract.
        await task.restoreStateForTesting(.connecting)
        #expect(await task.error == nil)
        #expect(await task.closeCode == nil)
        #expect(await task.closeDisposition == nil)

        let failed = await task.applyLifecycleEvent(
            .failure(
                generation: connecting.state.generation,
                disposition: .transportFailure(.pingTimeout),
                error: .pingTimeout
            ),
            context: .init(reconnectAction: .terminal)
        )
        #expect(failed.state.publicState == .failed)
        #expect(await task.error == .pingTimeout)

        await task.restoreStateForTesting(.connected)
        #expect(await task.state == .connected)
        #expect(await task.error == nil)
        #expect(await task.closeCode == nil)
        #expect(await task.closeDisposition == nil)
    }

    @Test("Task reconnect count is incremented")
    func reconnectCount() async {
        let url = URL(string: "wss://echo.websocket.org")!
        let task = WebSocketTask(url: url)

        let count1 = await task.incrementAttemptedReconnectCount()
        #expect(count1 == 1)

        let count2 = await task.incrementAttemptedReconnectCount()
        #expect(count2 == 2)
    }

    @Test("Task can be reset")
    func taskReset() async {
        let url = URL(string: "wss://echo.websocket.org")!
        let task = WebSocketTask(url: url)

        await task.restoreStateForTesting(.failed)
        await task.setError(.maxReconnectAttemptsExceeded)
        _ = await task.incrementAttemptedReconnectCount()

        await task.reset()

        #expect(await task.state == .idle)
        #expect(await task.attemptedReconnectCount == 0)
        #expect(await task.error == nil)
    }
}


@Suite("WebSocket State Tests")
struct WebSocketStateTests {

    @Test("All expected states exist")
    func states() {
        #expect(WebSocketState.idle.rawValue == "idle")
        #expect(WebSocketState.connecting.rawValue == "connecting")
        #expect(WebSocketState.connected.rawValue == "connected")
        #expect(WebSocketState.disconnecting.rawValue == "disconnecting")
        #expect(WebSocketState.disconnected.rawValue == "disconnected")
        #expect(WebSocketState.reconnecting.rawValue == "reconnecting")
        #expect(WebSocketState.failed.rawValue == "failed")
    }
}


@Suite("WebSocket Error Tests")
struct WebSocketErrorTests {

    @Test("Error descriptions are meaningful")
    func errorDescriptions() {
        #expect(WebSocketError.cancelled.errorDescription?.contains("cancelled") == true)
        #expect(WebSocketError.pingTimeout.errorDescription?.contains("ping") == true)
        #expect(WebSocketError.maxReconnectAttemptsExceeded.errorDescription?.contains("reconnect") == true)
        #expect(WebSocketError.invalidURL("test").errorDescription?.contains("test") == true)
    }

    @Test("Disconnected error with nil reason")
    func disconnectedNilReason() {
        let error = WebSocketError.disconnected(nil)
        #expect(error.errorDescription?.contains("disconnected") == true)
    }
}


@Suite("WebSocket Manager Tests")
struct WebSocketManagerTests {

    @Test("Manager can be created with custom configuration")
    func customManager() async {
        let config = WebSocketConfiguration(maxConnectionsPerHost: 5)
        let manager = WebSocketManager(configuration: config)

        #expect((await manager.allTasks()).isEmpty)
    }

    @Test("Manager can be created with default configuration")
    func defaultManager() async {
        let manager = WebSocketManager()

        #expect((await manager.allTasks()).isEmpty)
    }

    @Test("Active tasks are empty initially")
    func activeTasksEmpty() async {
        let manager = WebSocketManager()
        let activeTasks = await manager.activeTasks()

        #expect(activeTasks.isEmpty)
    }

    @Test("Retry replaces a terminal task with a fresh registered task")
    func retryReplacesTerminalTaskInRegistry() async throws {
        let harness = StubMessagingHarness(
            heartbeatInterval: 0,
            reconnectDelay: 0,
            maxReconnectAttempts: 0
        )
        let task = WebSocketTask(url: URL(string: "wss://example.invalid/socket")!)
        await task.restoreStateForTesting(.failed)

        let retryResult = try #require(await harness.manager.retry(task))
        let replacement = retryResult.task
        let replacementIdentifier = try #require(
            await waitForWebSocketRuntimeTaskIdentifier(
                manager: harness.manager,
                task: replacement
            ))

        #expect(replacement.id != task.id)
        #expect(await task.state == .failed)
        #expect(await harness.manager.task(withId: task.id) == nil)
        #expect(await harness.manager.runtimeTaskIdentifier(for: task) == nil)
        #expect(await harness.manager.task(withId: replacement.id)?.id == replacement.id)
        #expect((await harness.manager.allTasks()).contains { $0.id == replacement.id })
        #expect((await harness.manager.activeTasks()).contains { $0.id == replacement.id })
        #expect(replacementIdentifier == harness.stubTaskIdentifier)

        await harness.manager.disconnect(replacement)
        harness.manager.handleDisconnected(
            taskIdentifier: replacementIdentifier,
            closeCode: .normalClosure,
            reason: nil
        )
        #expect(await waitForWebSocketTaskRemoval(manager: harness.manager, task: replacement))
    }

    @Test("Retry returns a stream that captures a synchronous didOpen from resume")
    func retryResultStreamCapturesSynchronousOpen() async throws {
        let harness = StubMessagingHarness(
            heartbeatInterval: 0,
            reconnectDelay: 0,
            maxReconnectAttempts: 0
        )
        let source = WebSocketTask(
            url: URL(string: "wss://example.invalid/retry-result-stream")!
        )
        await source.restoreStateForTesting(.failed)
        let resumeHookFired = OSAllocatedUnfairLock<Bool>(initialState: false)
        let streamConsumerCountAtResume = OSAllocatedUnfairLock<Int?>(initialState: nil)
        let eventHub = await harness.manager.eventHub
        let runtimeRegistry = await harness.manager.runtimeRegistry

        harness.stubTask.setResumeHook {
            resumeHookFired.withLock { $0 = true }
            let inspectionFinished = DispatchSemaphore(value: 0)
            Task.detached {
                let replacement = await runtimeRegistry.webSocketTask(
                    for: harness.stubTaskIdentifier
                )
                let consumerCount: Int
                if let replacement {
                    consumerCount = await eventHub.streamConsumerCount(
                        taskID: replacement.id
                    )
                } else {
                    consumerCount = -1
                }
                streamConsumerCountAtResume.withLock { count in
                    if count == nil { count = consumerCount }
                }
                inspectionFinished.signal()
            }
            if inspectionFinished.wait(timeout: .now() + TestWaitBudget.upperBound(1.0)) == .timedOut {
                streamConsumerCountAtResume.withLock { count in
                    if count == nil { count = -1 }
                }
            }
            harness.manager.handleConnected(
                taskIdentifier: harness.stubTaskIdentifier,
                protocolName: "retry-protocol"
            )
        }

        let retryResult = try #require(await harness.manager.retry(source))
        #expect(resumeHookFired.withLock { $0 })
        #expect(streamConsumerCountAtResume.withLock { $0 } == 1)
        #expect(retryResult.task.id != source.id)

        let observedConnected = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await event in retryResult.events {
                    if case .connected("retry-protocol") = event {
                        return true
                    }
                }
                return false
            }
            group.addTask {
                try? await ContinuousClock().sleep(for: .seconds(1))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }

        #expect(observedConnected)
        #expect(await retryResult.task.state == .connected)

        await harness.manager.disconnect(retryResult.task)
        harness.manager.handleDisconnected(
            taskIdentifier: harness.stubTaskIdentifier,
            closeCode: .normalClosure,
            reason: nil
        )
        #expect(
            await waitForWebSocketTaskRemoval(
                manager: harness.manager,
                task: retryResult.task
            )
        )
    }

    @Test("Retry from onError callback survives terminal cleanup")
    func retryFromOnErrorCallbackSurvivesTerminalCleanup() async throws {
        let harness = StubMessagingHarness(
            heartbeatInterval: 0,
            reconnectDelay: 0,
            maxReconnectAttempts: 0
        )
        let task = try await harness.connectAndReady()
        let retryURLTask = StubWebSocketURLTask()
        harness.stubSession.enqueue(retryURLTask)
        let didRetry = OSAllocatedUnfairLock(initialState: false)
        let replacementBox = OSAllocatedUnfairLock<WebSocketTask?>(initialState: nil)

        await harness.manager.setOnErrorHandler { callbackTask, _ in
            let shouldRetry = didRetry.withLock { alreadyRetried in
                guard !alreadyRetried else { return false }
                alreadyRetried = true
                return true
            }
            guard shouldRetry, callbackTask.id == task.id else { return }
            let retryResult = await harness.manager.retry(callbackTask)
            replacementBox.withLock { $0 = retryResult?.task }
        }

        harness.manager.handleError(
            taskIdentifier: harness.stubTaskIdentifier,
            error: URLError(.cannotConnectToHost)
        )

        let replacement = try #require(await waitForExplicitRetryReplacement(in: replacementBox))
        let retryIdentifier = try #require(
            await waitForWebSocketRuntimeTaskIdentifier(
                manager: harness.manager,
                task: replacement
            ))
        #expect(retryIdentifier == retryURLTask.taskIdentifier)
        #expect(replacement.id != task.id)
        #expect(await task.state == .failed)
        #expect(await harness.manager.task(withId: task.id) == nil)
        #expect(await harness.manager.runtimeTaskIdentifier(for: task) == nil)
        #expect(await harness.manager.task(withId: replacement.id)?.id == replacement.id)
        #expect((await harness.manager.allTasks()).contains { $0.id == replacement.id })
        #expect((await harness.manager.activeTasks()).contains { $0.id == replacement.id })

        await harness.manager.disconnect(replacement)
        harness.manager.handleDisconnected(
            taskIdentifier: retryIdentifier,
            closeCode: .normalClosure,
            reason: nil
        )
        #expect(await waitForWebSocketTaskRemoval(manager: harness.manager, task: replacement))
    }

    @Test("Retry from onDisconnected callback survives terminal cleanup")
    func retryFromOnDisconnectedCallbackSurvivesTerminalCleanup() async throws {
        let harness = StubMessagingHarness(
            heartbeatInterval: 0,
            reconnectDelay: 0,
            maxReconnectAttempts: 0
        )
        let task = try await harness.connectAndReady()
        let retryURLTask = StubWebSocketURLTask()
        harness.stubSession.enqueue(retryURLTask)
        let didRetry = OSAllocatedUnfairLock(initialState: false)
        let replacementBox = OSAllocatedUnfairLock<WebSocketTask?>(initialState: nil)

        await harness.manager.setOnDisconnectedHandler { callbackTask, _ in
            let shouldRetry = didRetry.withLock { alreadyRetried in
                guard !alreadyRetried else { return false }
                alreadyRetried = true
                return true
            }
            guard shouldRetry, callbackTask.id == task.id else { return }
            let retryResult = await harness.manager.retry(callbackTask)
            replacementBox.withLock { $0 = retryResult?.task }
        }

        harness.manager.handleDisconnected(
            taskIdentifier: harness.stubTaskIdentifier,
            closeCode: .normalClosure,
            reason: nil
        )

        let replacement = try #require(await waitForExplicitRetryReplacement(in: replacementBox))
        let retryIdentifier = try #require(
            await waitForWebSocketRuntimeTaskIdentifier(
                manager: harness.manager,
                task: replacement
            ))
        #expect(retryIdentifier == retryURLTask.taskIdentifier)
        #expect(replacement.id != task.id)
        #expect(await task.state == .disconnected)
        #expect(await harness.manager.task(withId: task.id) == nil)
        #expect(await harness.manager.runtimeTaskIdentifier(for: task) == nil)
        #expect(await harness.manager.task(withId: replacement.id)?.id == replacement.id)
        #expect((await harness.manager.allTasks()).contains { $0.id == replacement.id })
        #expect((await harness.manager.activeTasks()).contains { $0.id == replacement.id })

        await harness.manager.disconnect(replacement)
        harness.manager.handleDisconnected(
            taskIdentifier: retryIdentifier,
            closeCode: .normalClosure,
            reason: nil
        )
        #expect(await waitForWebSocketTaskRemoval(manager: harness.manager, task: replacement))
    }

    @Test("Retry from error event listener survives terminal cleanup")
    func retryFromErrorEventListenerSurvivesTerminalCleanup() async throws {
        let harness = StubMessagingHarness(
            heartbeatInterval: 0,
            reconnectDelay: 0,
            maxReconnectAttempts: 0
        )
        let task = try await harness.connectAndReady()
        let retryURLTask = StubWebSocketURLTask()
        harness.stubSession.enqueue(retryURLTask)
        let didRetry = OSAllocatedUnfairLock(initialState: false)
        let replacementBox = OSAllocatedUnfairLock<WebSocketTask?>(initialState: nil)

        _ = await harness.manager.addEventListener(for: task) { event in
            let shouldRetry = didRetry.withLock { alreadyRetried in
                guard !alreadyRetried else { return false }
                guard case .error = event else { return false }
                alreadyRetried = true
                return true
            }
            guard shouldRetry else { return }
            let retryResult = await harness.manager.retry(task)
            replacementBox.withLock { $0 = retryResult?.task }
        }

        harness.manager.handleError(
            taskIdentifier: harness.stubTaskIdentifier,
            error: URLError(.cannotConnectToHost)
        )

        let replacement = try #require(await waitForExplicitRetryReplacement(in: replacementBox))
        let retryIdentifier = try #require(
            await waitForWebSocketRuntimeTaskIdentifier(
                manager: harness.manager,
                task: replacement
            ))
        #expect(retryIdentifier == retryURLTask.taskIdentifier)
        #expect(replacement.id != task.id)
        #expect(await task.state == .failed)
        #expect(await harness.manager.task(withId: task.id) == nil)
        #expect(await harness.manager.runtimeTaskIdentifier(for: task) == nil)
        #expect(await harness.manager.task(withId: replacement.id)?.id == replacement.id)
        #expect((await harness.manager.allTasks()).contains { $0.id == replacement.id })
        #expect((await harness.manager.activeTasks()).contains { $0.id == replacement.id })

        await harness.manager.disconnect(replacement)
        harness.manager.handleDisconnected(
            taskIdentifier: retryIdentifier,
            closeCode: .normalClosure,
            reason: nil
        )
        #expect(await waitForWebSocketTaskRemoval(manager: harness.manager, task: replacement))
    }

    @Test("Retry from disconnected event listener survives terminal cleanup")
    func retryFromDisconnectedEventListenerSurvivesTerminalCleanup() async throws {
        let harness = StubMessagingHarness(
            heartbeatInterval: 0,
            reconnectDelay: 0,
            maxReconnectAttempts: 0
        )
        let task = try await harness.connectAndReady()
        let retryURLTask = StubWebSocketURLTask()
        harness.stubSession.enqueue(retryURLTask)
        let didRetry = OSAllocatedUnfairLock(initialState: false)
        let replacementBox = OSAllocatedUnfairLock<WebSocketTask?>(initialState: nil)

        _ = await harness.manager.addEventListener(for: task) { event in
            let shouldRetry = didRetry.withLock { alreadyRetried in
                guard !alreadyRetried else { return false }
                guard case .disconnected = event else { return false }
                alreadyRetried = true
                return true
            }
            guard shouldRetry else { return }
            let retryResult = await harness.manager.retry(task)
            replacementBox.withLock { $0 = retryResult?.task }
        }

        harness.manager.handleDisconnected(
            taskIdentifier: harness.stubTaskIdentifier,
            closeCode: .normalClosure,
            reason: nil
        )

        let replacement = try #require(await waitForExplicitRetryReplacement(in: replacementBox))
        let retryIdentifier = try #require(
            await waitForWebSocketRuntimeTaskIdentifier(
                manager: harness.manager,
                task: replacement
            ))
        #expect(retryIdentifier == retryURLTask.taskIdentifier)
        #expect(replacement.id != task.id)
        #expect(await task.state == .disconnected)
        #expect(await harness.manager.task(withId: task.id) == nil)
        #expect(await harness.manager.runtimeTaskIdentifier(for: task) == nil)
        #expect(await harness.manager.task(withId: replacement.id)?.id == replacement.id)
        #expect((await harness.manager.allTasks()).contains { $0.id == replacement.id })
        #expect((await harness.manager.activeTasks()).contains { $0.id == replacement.id })

        await harness.manager.disconnect(replacement)
        harness.manager.handleDisconnected(
            taskIdentifier: retryIdentifier,
            closeCode: .normalClosure,
            reason: nil
        )
        #expect(await waitForWebSocketTaskRemoval(manager: harness.manager, task: replacement))
    }

    @Test("Retry from self-removing error event listener survives terminal cleanup")
    func retryFromSelfRemovingErrorEventListenerSurvivesTerminalCleanup() async throws {
        let harness = StubMessagingHarness(
            heartbeatInterval: 0,
            reconnectDelay: 0,
            maxReconnectAttempts: 0
        )
        let task = try await harness.connectAndReady()
        let retryURLTask = StubWebSocketURLTask()
        harness.stubSession.enqueue(retryURLTask)
        let didRetry = OSAllocatedUnfairLock(initialState: false)
        let subscriptionBox = OSAllocatedUnfairLock<WebSocketEventSubscription?>(initialState: nil)
        let replacementBox = OSAllocatedUnfairLock<WebSocketTask?>(initialState: nil)

        let subscription = await harness.manager.addEventListener(for: task) { event in
            let shouldRetry = didRetry.withLock { alreadyRetried in
                guard !alreadyRetried else { return false }
                guard case .error = event else { return false }
                alreadyRetried = true
                return true
            }
            guard shouldRetry else { return }
            if let subscription = subscriptionBox.withLock({ $0 }) {
                await harness.manager.removeEventListener(subscription)
            }
            do {
                try await Task.sleep(for: .milliseconds(10))
            } catch {
                return
            }
            let retryResult = await harness.manager.retry(task)
            replacementBox.withLock { $0 = retryResult?.task }
        }
        subscriptionBox.withLock { $0 = subscription }

        harness.manager.handleError(
            taskIdentifier: harness.stubTaskIdentifier,
            error: URLError(.cannotConnectToHost)
        )

        let replacement = try #require(await waitForExplicitRetryReplacement(in: replacementBox))
        let retryIdentifier = try #require(
            await waitForWebSocketRuntimeTaskIdentifier(
                manager: harness.manager,
                task: replacement
            ))
        #expect(retryIdentifier == retryURLTask.taskIdentifier)
        #expect(replacement.id != task.id)
        #expect(await task.state == .failed)
        #expect(await harness.manager.task(withId: task.id) == nil)
        #expect(await harness.manager.runtimeTaskIdentifier(for: task) == nil)
        #expect(await harness.manager.task(withId: replacement.id)?.id == replacement.id)
        #expect((await harness.manager.allTasks()).contains { $0.id == replacement.id })
        #expect((await harness.manager.activeTasks()).contains { $0.id == replacement.id })

        await harness.manager.disconnect(replacement)
        harness.manager.handleDisconnected(
            taskIdentifier: retryIdentifier,
            closeCode: .normalClosure,
            reason: nil
        )
        #expect(await waitForWebSocketTaskRemoval(manager: harness.manager, task: replacement))
    }

    @Test("Retry from self-removing disconnected event listener survives terminal cleanup")
    func retryFromSelfRemovingDisconnectedEventListenerSurvivesTerminalCleanup() async throws {
        let harness = StubMessagingHarness(
            heartbeatInterval: 0,
            reconnectDelay: 0,
            maxReconnectAttempts: 0
        )
        let task = try await harness.connectAndReady()
        let retryURLTask = StubWebSocketURLTask()
        harness.stubSession.enqueue(retryURLTask)
        let didRetry = OSAllocatedUnfairLock(initialState: false)
        let subscriptionBox = OSAllocatedUnfairLock<WebSocketEventSubscription?>(initialState: nil)
        let replacementBox = OSAllocatedUnfairLock<WebSocketTask?>(initialState: nil)

        let subscription = await harness.manager.addEventListener(for: task) { event in
            let shouldRetry = didRetry.withLock { alreadyRetried in
                guard !alreadyRetried else { return false }
                guard case .disconnected = event else { return false }
                alreadyRetried = true
                return true
            }
            guard shouldRetry else { return }
            if let subscription = subscriptionBox.withLock({ $0 }) {
                await harness.manager.removeEventListener(subscription)
            }
            do {
                try await Task.sleep(for: .milliseconds(10))
            } catch {
                return
            }
            let retryResult = await harness.manager.retry(task)
            replacementBox.withLock { $0 = retryResult?.task }
        }
        subscriptionBox.withLock { $0 = subscription }

        harness.manager.handleDisconnected(
            taskIdentifier: harness.stubTaskIdentifier,
            closeCode: .normalClosure,
            reason: nil
        )

        let replacement = try #require(await waitForExplicitRetryReplacement(in: replacementBox))
        let retryIdentifier = try #require(
            await waitForWebSocketRuntimeTaskIdentifier(
                manager: harness.manager,
                task: replacement
            ))
        #expect(retryIdentifier == retryURLTask.taskIdentifier)
        #expect(replacement.id != task.id)
        #expect(await task.state == .disconnected)
        #expect(await harness.manager.task(withId: task.id) == nil)
        #expect(await harness.manager.runtimeTaskIdentifier(for: task) == nil)
        #expect(await harness.manager.task(withId: replacement.id)?.id == replacement.id)
        #expect((await harness.manager.allTasks()).contains { $0.id == replacement.id })
        #expect((await harness.manager.activeTasks()).contains { $0.id == replacement.id })

        await harness.manager.disconnect(replacement)
        harness.manager.handleDisconnected(
            taskIdentifier: retryIdentifier,
            closeCode: .normalClosure,
            reason: nil
        )
        #expect(await waitForWebSocketTaskRemoval(manager: harness.manager, task: replacement))
    }

    @Test("Reconnect decision allows disconnected and failed states only when enabled")
    func reconnectDecision() {
        #expect(WebSocketManager.shouldReconnect(currentState: .failed, autoReconnectEnabled: true))
        #expect(WebSocketManager.shouldReconnect(currentState: .disconnected, autoReconnectEnabled: true))
        #expect(WebSocketManager.shouldReconnect(currentState: .reconnecting, autoReconnectEnabled: true))

        #expect(!WebSocketManager.shouldReconnect(currentState: .connected, autoReconnectEnabled: true))
        #expect(!WebSocketManager.shouldReconnect(currentState: .disconnecting, autoReconnectEnabled: true))
        #expect(!WebSocketManager.shouldReconnect(currentState: .failed, autoReconnectEnabled: false))
    }

    @Test("Handshake classification maps HTTP auth and retryable responses")
    func handshakeClassification() {
        #expect(
            WebSocketCloseDisposition.classifyHandshake(
                statusCode: 401,
                error: SendableUnderlyingError(
                    domain: NSURLErrorDomain, code: URLError.userAuthenticationRequired.rawValue, message: "401")
            ) == .handshakeUnauthorized(401))

        #expect(
            WebSocketCloseDisposition.classifyHandshake(
                statusCode: 403,
                error: SendableUnderlyingError(
                    domain: NSURLErrorDomain, code: URLError.noPermissionsToReadFile.rawValue, message: "403")
            ) == .handshakeForbidden(403))

        #expect(
            WebSocketCloseDisposition.classifyHandshake(
                statusCode: 503,
                error: SendableUnderlyingError(
                    domain: NSURLErrorDomain, code: URLError.badServerResponse.rawValue, message: "503")
            ) == .handshakeServerUnavailable(503))

        #expect(
            WebSocketCloseDisposition.classifyHandshake(
                statusCode: 422,
                error: SendableUnderlyingError(
                    domain: NSURLErrorDomain, code: URLError.badServerResponse.rawValue, message: "422")
            ) == .handshakeTerminalHTTP(422))
    }

    @Test("Handshake classification treats transient network errors as retryable")
    func handshakeTransientNetworkClassification() {
        let disposition = WebSocketCloseDisposition.classifyHandshake(
            statusCode: nil,
            error: SendableUnderlyingError(
                domain: NSURLErrorDomain,
                code: URLError.networkConnectionLost.rawValue,
                message: "connection lost"
            )
        )

        switch disposition {
        case .handshakeTransientNetwork(let error):
            #expect(error.code == URLError.networkConnectionLost.rawValue)
        default:
            Issue.record("Expected transient network handshake classification")
        }
    }

    @Test("Retry coordinator suppresses reconnect for auth handshake failures")
    func retryCoordinatorSuppressesAuthHandshakeFailures() async {
        let task = WebSocketTask(url: URL(string: "wss://example.com/socket")!)
        let coordinator = WebSocketReconnectCoordinator(
            configuration: .safeDefaults(),
            runtimeRegistry: WebSocketRuntimeRegistry()
        )

        let action = await coordinator.reconnectAction(
            task: task,
            closeDisposition: .handshakeUnauthorized(401),
            previousState: .connecting
        )

        #expect(action == .terminal)
    }

    @Test("Retry coordinator retries retryable handshake server failures")
    func retryCoordinatorRetriesRetryableHandshakeFailures() async {
        let task = WebSocketTask(url: URL(string: "wss://example.com/socket")!)
        let coordinator = WebSocketReconnectCoordinator(
            configuration: .advanced(
                reconnect: WebSocketReconnectPack(delay: 0, maxAttempts: 2)
            ),
            runtimeRegistry: WebSocketRuntimeRegistry()
        )

        let action = await coordinator.reconnectAction(
            task: task,
            closeDisposition: .handshakeServerUnavailable(503),
            previousState: .connecting
        )

        #expect(action == .retry)
    }

    @Test("Reconnect attempt budget uses retry-count semantics")
    func reconnectAttemptBudgetSemantics() {
        #expect(WebSocketManager.shouldRetryReconnect(after: 1, maxReconnectAttempts: 2))
        #expect(WebSocketManager.shouldRetryReconnect(after: 2, maxReconnectAttempts: 2))
        #expect(!WebSocketManager.shouldRetryReconnect(after: 3, maxReconnectAttempts: 2))
        #expect(!WebSocketManager.shouldRetryReconnect(after: 1, maxReconnectAttempts: 0))
    }

    @Test("WebSocket lifecycle helper documents legal transitions")
    func stateTransitionModel() {
        #expect(WebSocketState.connected.nextStates == [.disconnecting, .disconnected, .reconnecting, .failed])
        #expect(WebSocketState.idle.canTransition(to: .connecting))
        #expect(WebSocketState.connecting.canTransition(to: .connected))
        #expect(WebSocketState.connecting.canTransition(to: .reconnecting))
        #expect(WebSocketState.connected.canTransition(to: .reconnecting))
        #expect(WebSocketState.disconnected.nextStates.isEmpty)
        #expect(WebSocketState.failed.nextStates.isEmpty)
        #expect(!WebSocketState.failed.canTransition(to: .idle))
        #expect(!WebSocketState.disconnected.canTransition(to: .connecting))
        #expect(!WebSocketState.connected.canTransition(to: .idle))
        #expect(WebSocketState.failed.isTerminal)
        #expect(!WebSocketState.reconnecting.isTerminal)
    }

    @Test("Disconnect supports connecting and reconnecting states")
    func disconnectSupportsConnectingAndReconnectingStates() async {
        let manager = WebSocketManager(
            configuration: WebSocketConfiguration(
                heartbeatInterval: 0,
                reconnectDelay: 0,
            )
        )

        let connectingTask = await manager.connect(url: URL(string: "wss://example.invalid/socket")!)
        let connectingIdentifier = await manager.runtimeTaskIdentifier(for: connectingTask)
        await manager.disconnect(connectingTask)
        if let connectingIdentifier {
            manager.handleDisconnected(
                taskIdentifier: connectingIdentifier,
                closeCode: .normalClosure,
                reason: nil
            )
        }
        #expect(await waitForTaskRemoval(manager: manager, taskID: connectingTask.id))

        let reconnectingTask = await manager.connect(url: URL(string: "wss://example.invalid/socket")!)
        await reconnectingTask.restoreStateForTesting(.reconnecting)
        let reconnectingIdentifier = await manager.runtimeTaskIdentifier(for: reconnectingTask)
        await manager.disconnect(reconnectingTask)
        if let reconnectingIdentifier {
            manager.handleDisconnected(
                taskIdentifier: reconnectingIdentifier,
                closeCode: .normalClosure,
                reason: nil
            )
        }
        #expect(await waitForTaskRemoval(manager: manager, taskID: reconnectingTask.id))
    }

    private func waitForTaskRemoval(
        manager: WebSocketManager,
        taskID: String,
        timeout: TimeInterval = 2.0
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(TestWaitBudget.upperBound(timeout))
        while Date() < deadline {
            if await manager.task(withId: taskID) == nil {
                return true
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }
}


private func waitForExplicitRetryReplacement(
    in box: OSAllocatedUnfairLock<WebSocketTask?>,
    timeout: TimeInterval = 2.0
) async -> WebSocketTask? {
    let deadline = Date().addingTimeInterval(TestWaitBudget.upperBound(timeout))
    while Date() < deadline {
        if let replacement = box.withLock({ $0 }) {
            return replacement
        }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return nil
}


// `WebSocketEventRecorder` is provided by `WebSocketTestSupport.swift`.


@Suite("WebSocket Listener Lifecycle Tests")
struct WebSocketListenerLifecycleTests {
    // These tests drive delegate callbacks themselves. Use stub transports so
    // real DNS/connect failures cannot race the scripted lifecycle events.
    @Test("A server that accepts and then drops every connection exhausts the reconnect budget")
    func flappingServerExhaustsReconnectBudget() async throws {
        let firstURLTask = StubWebSocketURLTask(taskIdentifier: 9_101)
        let secondURLTask = StubWebSocketURLTask(taskIdentifier: 9_102)
        let thirdURLTask = StubWebSocketURLTask(taskIdentifier: 9_103)
        let harness = StubMessagingHarness(
            heartbeatInterval: 0,
            reconnectDelay: 0,
            maxReconnectAttempts: 2,
            stubTask: firstURLTask
        )
        harness.stubSession.enqueue(secondURLTask)
        harness.stubSession.enqueue(thirdURLTask)
        let manager = harness.manager

        let task = try await harness.connectAndReady()
        var seenIdentifiers: Set<Int> = [firstURLTask.taskIdentifier]

        // Every reconnect opens successfully and is dropped at once, well
        // inside the default ten-second stability interval. Before 7.0 each
        // open reset the budget and the loop below would never end.
        manager.handleError(taskIdentifier: firstURLTask.taskIdentifier, error: URLError(.networkConnectionLost))
        for (index, expected) in [secondURLTask, thirdURLTask].enumerated() {
            let identifier = try #require(
                await waitForRuntimeTaskIdentifier(
                    manager: manager,
                    task: task,
                    excluding: seenIdentifiers,
                    timeout: 3.0
                )
            )
            #expect(identifier == expected.taskIdentifier)
            seenIdentifiers.insert(identifier)
            manager.handleConnected(taskIdentifier: identifier, protocolName: nil)
            #expect(await waitForWebSocketState(task) { $0 == .connected })
            // The state turns `.connected` before the counters are settled in
            // the same callback; wait for the callback to finish.
            await manager.waitForDelegateEventsProcessed()
            #expect(await task.attemptedReconnectCount == 0)
            #expect(await task.successfulReconnectCount == index + 1)
            manager.handleError(taskIdentifier: identifier, error: URLError(.networkConnectionLost))
        }

        #expect(
            await waitForTaskError(task: task, timeout: 5.0) { error in
                if case .maxReconnectAttemptsExceeded = error {
                    return true
                }
                return false
            })
        #expect(await task.state == .failed)
    }

    @Test("A first connection that needed handshake retries is not a reconnect")
    func firstConnectionAfterHandshakeRetriesIsNotAReconnect() async throws {
        let firstURLTask = StubWebSocketURLTask(taskIdentifier: 9_201)
        let secondURLTask = StubWebSocketURLTask(taskIdentifier: 9_202)
        let thirdURLTask = StubWebSocketURLTask(taskIdentifier: 9_203)
        let harness = StubMessagingHarness(
            heartbeatInterval: 0,
            reconnectDelay: 0,
            maxReconnectAttempts: 3,
            stubTask: firstURLTask
        )
        harness.stubSession.enqueue(secondURLTask)
        harness.stubSession.enqueue(thirdURLTask)
        let manager = harness.manager

        let task = await manager.connect(url: URL(string: "wss://stub.invalid/socket")!)
        // The first handshake times out before the socket has ever opened.
        manager.handleError(taskIdentifier: firstURLTask.taskIdentifier, error: URLError(.timedOut))
        let retried = try #require(
            await waitForRuntimeTaskIdentifier(
                manager: manager,
                task: task,
                excluding: [firstURLTask.taskIdentifier],
                timeout: 3.0
            )
        )
        #expect(retried == secondURLTask.taskIdentifier)
        manager.handleConnected(taskIdentifier: retried, protocolName: nil)
        #expect(await waitForWebSocketState(task) { $0 == .connected })
        await manager.waitForDelegateEventsProcessed()
        #expect(await task.successfulReconnectCount == 0)

        // Dropping that connection and connecting again is a reconnect.
        manager.handleError(taskIdentifier: retried, error: URLError(.networkConnectionLost))
        let reconnected = try #require(
            await waitForRuntimeTaskIdentifier(
                manager: manager,
                task: task,
                excluding: [firstURLTask.taskIdentifier, retried],
                timeout: 3.0
            )
        )
        manager.handleConnected(taskIdentifier: reconnected, protocolName: nil)
        #expect(await waitForWebSocketState(task) { $0 == .connected })
        await manager.waitForDelegateEventsProcessed()
        #expect(await task.successfulReconnectCount == 1)
    }

    @Test("Reconnect runtime chain reaches max reconnect attempts")
    func reconnectRuntimeChainReachesMaxAttempts() async throws {
        let firstURLTask = StubWebSocketURLTask(taskIdentifier: 9_001)
        let secondURLTask = StubWebSocketURLTask(taskIdentifier: 9_002)
        let thirdURLTask = StubWebSocketURLTask(taskIdentifier: 9_003)
        let harness = StubMessagingHarness(
            heartbeatInterval: 0,
            reconnectDelay: 0,
            maxReconnectAttempts: 2,
            stubTask: firstURLTask
        )
        harness.stubSession.enqueue(secondURLTask)
        harness.stubSession.enqueue(thirdURLTask)
        let manager = harness.manager
        let recorder = WebSocketEventRecorder()

        let task = try await harness.connectAndReady()
        _ = await manager.addEventListener(for: task) { event in
            recorder.record(event)
        }

        let firstTaskIdentifier = try #require(await waitForRuntimeTaskIdentifier(manager: manager, task: task))
        #expect(firstTaskIdentifier == firstURLTask.taskIdentifier)
        manager.handleError(taskIdentifier: firstTaskIdentifier, error: URLError(.cannotConnectToHost))

        let secondTaskIdentifier = try #require(
            await waitForRuntimeTaskIdentifier(
                manager: manager,
                task: task,
                excluding: [firstTaskIdentifier],
                timeout: 3.0
            )
        )
        #expect(secondTaskIdentifier == secondURLTask.taskIdentifier)
        manager.handleError(taskIdentifier: secondTaskIdentifier, error: URLError(.cannotConnectToHost))

        let thirdTaskIdentifier = try #require(
            await waitForRuntimeTaskIdentifier(
                manager: manager,
                task: task,
                excluding: [firstTaskIdentifier, secondTaskIdentifier],
                timeout: 3.0
            )
        )
        #expect(thirdTaskIdentifier == thirdURLTask.taskIdentifier)
        manager.handleError(taskIdentifier: thirdTaskIdentifier, error: URLError(.cannotConnectToHost))

        #expect(
            await waitForTaskError(task: task, timeout: 5.0) { error in
                if case .maxReconnectAttemptsExceeded = error {
                    return true
                }
                return false
            })
        #expect(await task.attemptedReconnectCount >= 3)
        #expect(await waitForListenerCleanup(manager: manager, task: task))

        let maxExceededEvent = await waitForEvent(recorder: recorder, timeout: 1.0) { event in
            if case .error(.maxReconnectAttemptsExceeded) = event {
                return true
            }
            return false
        }
        #expect(maxExceededEvent)
    }

    @Test("Max reconnect attempts zero fails immediately")
    func maxReconnectAttemptsZeroFailsImmediately() async throws {
        let harness = StubMessagingHarness()
        let manager = harness.manager
        let recorder = WebSocketEventRecorder()

        let task = await manager.connect(url: URL(string: "wss://stub.invalid/socket")!)
        _ = await manager.addEventListener(for: task) { event in
            recorder.record(event)
        }

        let taskIdentifier = try #require(await waitForRuntimeTaskIdentifier(manager: manager, task: task))
        manager.handleError(taskIdentifier: taskIdentifier, error: URLError(.cannotConnectToHost))

        #expect(await waitForListenerCleanup(manager: manager, task: task))
        let maxExceededEvent = await waitForEvent(recorder: recorder, timeout: 2.0) { event in
            if case .error(.maxReconnectAttemptsExceeded) = event {
                return true
            }
            return false
        }
        #expect(maxExceededEvent)
    }

    @Test("Listener persists across auto reconnect and is cleaned on disconnect")
    func listenerPersistsAcrossReconnect() async throws {
        let firstURLTask = StubWebSocketURLTask(taskIdentifier: 9_101)
        let secondURLTask = StubWebSocketURLTask(taskIdentifier: 9_102)
        let harness = StubMessagingHarness(maxReconnectAttempts: 3, stubTask: firstURLTask)
        harness.stubSession.enqueue(secondURLTask)
        let manager = harness.manager

        let task = await manager.connect(url: URL(string: "wss://stub.invalid/socket")!)
        let _ = await manager.addEventListener(for: task) { event in
            _ = event
        }

        let firstTaskIdentifier = try #require(await waitForRuntimeTaskIdentifier(manager: manager, task: task))
        manager.handleDisconnected(
            taskIdentifier: firstTaskIdentifier,
            closeCode: .abnormalClosure,
            reason: "transient network error"
        )

        let secondTaskIdentifier = try #require(
            await waitForRuntimeTaskIdentifier(manager: manager, task: task, excluding: [firstTaskIdentifier])
        )
        #expect(secondTaskIdentifier == secondURLTask.taskIdentifier)
        #expect(await manager.listenerCount(for: task) == 1)

        await manager.disconnect(task)
        manager.handleDisconnected(taskIdentifier: secondTaskIdentifier, closeCode: .normalClosure, reason: nil)
        #expect(await waitForListenerCleanup(manager: manager, task: task))
    }

    @Test("Disconnect reason is propagated to disconnected event")
    func disconnectReasonPropagation() async throws {
        let harness = StubMessagingHarness()
        let manager = harness.manager
        let recorder = WebSocketEventRecorder()

        let task = await manager.connect(url: URL(string: "wss://stub.invalid/socket")!)
        _ = await manager.addEventListener(for: task) { event in
            recorder.record(event)
        }

        let taskIdentifier = try #require(await waitForRuntimeTaskIdentifier(manager: manager, task: task))
        manager.handleDisconnected(
            taskIdentifier: taskIdentifier,
            closeCode: .normalClosure,
            reason: "server shutdown"
        )

        let reasonDelivered = await waitForEvent(recorder: recorder, timeout: 2.0) { event in
            if case .disconnected(.disconnected(let underlying)) = event {
                return underlying?.domain == "InnoNetworkWebSocket.CloseReason"
                    && underlying?.message == "server shutdown"
                    && underlying?.code == Int(URLSessionWebSocketTask.CloseCode.normalClosure.rawValue)
            }
            return false
        }
        #expect(reasonDelivered)
        #expect(await waitForListenerCleanup(manager: manager, task: task))
    }

    @Test("Manual disconnect emits contextual disconnected reason")
    func manualDisconnectReasonPropagation() async throws {
        let harness = StubMessagingHarness()
        let manager = harness.manager
        let recorder = WebSocketEventRecorder()

        let task = await manager.connect(url: URL(string: "wss://stub.invalid/socket")!)
        _ = await manager.addEventListener(for: task) { event in
            recorder.record(event)
        }

        let taskIdentifier = try #require(await waitForRuntimeTaskIdentifier(manager: manager, task: task))
        await task.setAutoReconnectEnabled(false)
        await task.beginManualDisconnect(
            error: .disconnected(
                SendableUnderlyingError(
                    domain: "InnoNetworkWebSocket.ManualDisconnect",
                    code: Int(URLSessionWebSocketTask.CloseCode.goingAway.rawValue),
                    message: "Client initiated disconnect."
                )
            )
        )
        await task.restoreStateForTesting(.disconnecting)
        manager.handleDisconnected(
            taskIdentifier: taskIdentifier,
            closeCode: .goingAway,
            reason: nil
        )

        let reasonDelivered = await waitForEvent(recorder: recorder, timeout: 2.0) { event in
            if case .disconnected(.disconnected(let underlying)) = event {
                return underlying?.domain == "InnoNetworkWebSocket.ManualDisconnect"
                    && underlying?.message == "Client initiated disconnect."
                    && underlying?.code == Int(URLSessionWebSocketTask.CloseCode.goingAway.rawValue)
            }
            return false
        }
        #expect(reasonDelivered)
        #expect(await waitForListenerCleanup(manager: manager, task: task))
    }

    @Test("Manual disconnect remains disconnecting until the close callback arrives")
    func manualDisconnectWaitsForCloseCallback() async throws {
        let harness = StubMessagingHarness()
        let manager = harness.manager

        let task = await manager.connect(url: URL(string: "wss://stub.invalid/socket")!)
        let taskIdentifier = try #require(await waitForRuntimeTaskIdentifier(manager: manager, task: task))

        await task.setAutoReconnectEnabled(false)
        await task.beginManualDisconnect(
            error: .disconnected(
                SendableUnderlyingError(
                    domain: "InnoNetworkWebSocket.ManualDisconnect",
                    code: Int(URLSessionWebSocketTask.CloseCode.goingAway.rawValue),
                    message: "Client initiated disconnect."
                )
            )
        )
        await task.restoreStateForTesting(.disconnecting)
        #expect(await task.state == .disconnecting)
        #expect(await manager.task(withId: task.id) != nil)

        manager.handleDisconnected(
            taskIdentifier: taskIdentifier,
            closeCode: .goingAway,
            reason: "server-ack"
        )

        #expect(await waitForListenerCleanup(manager: manager, task: task))
    }

    @Test("Cancelled transport during manual close is not emitted as error")
    func cancelledTransportDuringManualCloseIsIgnored() async throws {
        let harness = StubMessagingHarness()
        let manager = harness.manager
        let recorder = WebSocketEventRecorder()

        let task = await manager.connect(url: URL(string: "wss://stub.invalid/socket")!)
        _ = await manager.addEventListener(for: task) { event in
            recorder.record(event)
        }

        let taskIdentifier = try #require(await waitForRuntimeTaskIdentifier(manager: manager, task: task))
        await task.setAutoReconnectEnabled(false)
        await task.beginManualDisconnect(
            error: .disconnected(
                SendableUnderlyingError(
                    domain: "InnoNetworkWebSocket.ManualDisconnect",
                    code: Int(URLSessionWebSocketTask.CloseCode.normalClosure.rawValue),
                    message: "Client initiated disconnect."
                )
            )
        )
        await task.restoreStateForTesting(.disconnecting)
        manager.handleSessionError(
            taskIdentifier: taskIdentifier,
            error: SendableUnderlyingError(
                domain: NSURLErrorDomain,
                code: URLError.cancelled.rawValue,
                message: "manual close transport cancellation"
            )
        )

        await manager.waitForDelegateEventsProcessed()
        let cancelledErrorDelivered = await TestWaitBudget.observingAbsence {
            await waitForEvent(recorder: recorder, timeout: 0.3) { event in
                if case .error(.cancelled) = event {
                    return true
                }
                return false
            }
        }
        #expect(!cancelledErrorDelivered)

        manager.handleDisconnected(
            taskIdentifier: taskIdentifier,
            closeCode: .normalClosure,
            reason: nil
        )
        #expect(await waitForListenerCleanup(manager: manager, task: task))
    }

    @Test("Disconnecting callback does not emit duplicate disconnected reason")
    func disconnectingCallbackSkipsDuplicateEmission() async throws {
        let harness = StubMessagingHarness()
        let manager = harness.manager
        let recorder = WebSocketEventRecorder()

        let task = await manager.connect(url: URL(string: "wss://stub.invalid/socket")!)
        _ = await manager.addEventListener(for: task) { event in
            recorder.record(event)
        }

        let taskIdentifier = try #require(await waitForRuntimeTaskIdentifier(manager: manager, task: task))
        await task.restoreStateForTesting(.disconnecting)
        manager.handleDisconnected(
            taskIdentifier: taskIdentifier,
            closeCode: .goingAway,
            reason: "duplicate-check"
        )

        await manager.waitForDelegateEventsProcessed()
        let duplicateDelivered = await TestWaitBudget.observingAbsence {
            await waitForEvent(recorder: recorder, timeout: 0.3) { event in
                if case .disconnected(.disconnected(let underlying)) = event {
                    return underlying?.message == "duplicate-check"
                }
                return false
            }
        }
        #expect(!duplicateDelivered)

        await task.restoreStateForTesting(.disconnected)
        manager.handleDisconnected(
            taskIdentifier: taskIdentifier,
            closeCode: .goingAway,
            reason: "duplicate-check-disconnected"
        )

        await manager.waitForDelegateEventsProcessed()
        let duplicateWhenDisconnected = await TestWaitBudget.observingAbsence {
            await waitForEvent(recorder: recorder, timeout: 0.3) { event in
                if case .disconnected(.disconnected(let underlying)) = event {
                    return underlying?.message == "duplicate-check-disconnected"
                }
                return false
            }
        }
        #expect(!duplicateWhenDisconnected)

        await task.restoreStateForTesting(.connected)
        await task.setAutoReconnectEnabled(false)
        await task.beginManualDisconnect(
            error: .disconnected(
                SendableUnderlyingError(
                    domain: "InnoNetworkWebSocket.ManualDisconnect",
                    code: Int(URLSessionWebSocketTask.CloseCode.normalClosure.rawValue),
                    message: "Client initiated disconnect."
                )
            )
        )
        await task.restoreStateForTesting(.disconnecting)
        manager.handleDisconnected(
            taskIdentifier: taskIdentifier,
            closeCode: .normalClosure,
            reason: nil
        )
        #expect(await waitForListenerCleanup(manager: manager, task: task))
    }

    @Test("Disconnecting task ignores stale connected callback")
    func disconnectingTaskIgnoresStaleConnectedCallback() async throws {
        let harness = StubMessagingHarness()
        let task = try await harness.connectAndReady()
        let recorder = WebSocketEventRecorder()
        _ = await harness.manager.addEventListener(for: task) { event in
            recorder.record(event)
        }

        await harness.manager.disconnect(task)
        #expect(await task.state == .disconnecting)

        harness.manager.handleConnected(taskIdentifier: harness.stubTaskIdentifier, protocolName: "stale")

        await harness.manager.waitForDelegateEventsProcessed()
        let connectedDelivered = await TestWaitBudget.observingAbsence {
            await waitForEvent(recorder: recorder, timeout: 0.3) { event in
                if case .connected = event { return true }
                return false
            }
        }
        #expect(!connectedDelivered)
        #expect(await task.state == .disconnecting)

        harness.manager.handleDisconnected(
            taskIdentifier: harness.stubTaskIdentifier,
            closeCode: .normalClosure,
            reason: nil
        )
        let disconnectedDelivered = await waitForEvent(recorder: recorder, timeout: 1.0) { event in
            if case .disconnected = event { return true }
            return false
        }
        #expect(disconnectedDelivered)
        #expect(await waitForListenerCleanup(manager: harness.manager, task: task))
        #expect(await waitForTaskRemoval(manager: harness.manager, task: task))
    }

    @Test("Duplicate connected callback does not reset counters or error")
    func duplicateConnectedCallbackDoesNotResetCountersOrError() async throws {
        let harness = StubMessagingHarness()
        let task = try await harness.connectAndReady()

        _ = await task.incrementAttemptedReconnectCount()
        let pingBeforeCallback = await task.incrementPingCounter()
        await task.setError(.pingTimeout)
        let successfulReconnectsBeforeCallback = await task.successfulReconnectCount

        harness.manager.handleConnected(taskIdentifier: harness.stubTaskIdentifier, protocolName: "duplicate")

        try? await Task.sleep(for: .milliseconds(100))

        #expect(await task.state == .connected)
        #expect(await task.attemptedReconnectCount == 1)
        #expect(await task.successfulReconnectCount == successfulReconnectsBeforeCallback)
        #expect(await task.error == .pingTimeout)

        let pingAfterCallback = await task.incrementPingCounter()
        #expect(pingAfterCallback == pingBeforeCallback + 1)
    }

    @Test("Stale close callback does not advance reconnect attempts")
    func staleCloseCallbackDoesNotAdvanceReconnectAttempts() async throws {
        let harness = StubMessagingHarness(reconnectDelay: 0, maxReconnectAttempts: 3)
        let task = try await harness.connectAndReady()

        let staleIdentifier = harness.stubTaskIdentifier
        _ = await task.advanceConnectionGeneration()
        let attemptsBeforeCallback = await task.attemptedReconnectCount

        harness.manager.handleDisconnected(
            taskIdentifier: staleIdentifier,
            closeCode: .goingAway,
            reason: "stale-generation"
        )

        try? await Task.sleep(for: .milliseconds(100))

        #expect(await task.state == .connected)
        #expect(await task.attemptedReconnectCount == attemptsBeforeCallback)
        #expect(harness.stubSession.createdTasks.count == 1)
    }

    @Test("Manual disconnect failure callback does not consume reconnect budget")
    func manualDisconnectFailureCallbackDoesNotConsumeReconnectBudget() async throws {
        let harness = StubMessagingHarness(reconnectDelay: 0, maxReconnectAttempts: 3)
        let task = try await harness.connectAndReady()
        let attemptsBeforeCallback = await task.attemptedReconnectCount

        await harness.manager.disconnect(task)
        #expect(await task.state == .disconnecting)

        harness.manager.handleSessionError(
            taskIdentifier: harness.stubTaskIdentifier,
            error: SendableUnderlyingError(
                domain: NSURLErrorDomain,
                code: URLError.timedOut.rawValue,
                message: "late timeout during manual close"
            )
        )

        try? await Task.sleep(for: .milliseconds(100))

        #expect(await task.state == .disconnecting)
        #expect(await task.attemptedReconnectCount == attemptsBeforeCallback)
        #expect(harness.stubSession.createdTasks.count == 1)

        harness.manager.handleDisconnected(
            taskIdentifier: harness.stubTaskIdentifier,
            closeCode: .normalClosure,
            reason: nil
        )
        #expect(await waitForTaskRemoval(manager: harness.manager, task: task))
    }

    @Test("Manual disconnect close event removes listeners and task runtime without reconnect")
    func manualDisconnectTerminalCleanupDoesNotReconnect() async throws {
        let harness = StubMessagingHarness(reconnectDelay: 0, maxReconnectAttempts: 3)
        let task = try await harness.connectAndReady()
        let recorder = WebSocketEventRecorder()
        _ = await harness.manager.addEventListener(for: task) { event in
            recorder.record(event)
        }

        await harness.manager.disconnect(task)
        harness.manager.handleDisconnected(
            taskIdentifier: harness.stubTaskIdentifier,
            closeCode: .goingAway,
            reason: "client-close"
        )

        let disconnectedDelivered = await waitForEvent(recorder: recorder, timeout: 1.0) { event in
            if case .disconnected = event { return true }
            return false
        }
        #expect(disconnectedDelivered)
        #expect(await task.state == .disconnected)
        #expect(harness.stubSession.createdTasks.count == 1)
        #expect(await waitForListenerCleanup(manager: harness.manager, task: task))
        #expect(await waitForTaskRemoval(manager: harness.manager, task: task))
    }

    @Test("Terminal handshake failure removes listeners and task runtime")
    func terminalHandshakeFailureRemovesRuntime() async throws {
        let harness = StubMessagingHarness(reconnectDelay: 0, maxReconnectAttempts: 3)
        let recorder = WebSocketEventRecorder()
        let task = await harness.manager.connect(url: URL(string: "wss://stub.invalid/socket")!)
        _ = await harness.manager.addEventListener(for: task) { event in
            recorder.record(event)
        }
        let identifier = try #require(await waitForRuntimeTaskIdentifier(manager: harness.manager, task: task))

        harness.manager.handleSessionError(
            taskIdentifier: identifier,
            error: SendableUnderlyingError(
                domain: NSURLErrorDomain,
                code: URLError.userAuthenticationRequired.rawValue,
                message: "401"
            ),
            statusCode: 401
        )

        let errorDelivered = await waitForEvent(recorder: recorder, timeout: 1.0) { event in
            if case .error(.connectionFailed) = event { return true }
            return false
        }
        #expect(errorDelivered)
        #expect(await task.state == .failed)
        #expect(harness.stubSession.createdTasks.count == 1)
        #expect(await waitForListenerCleanup(manager: harness.manager, task: task))
        #expect(await waitForTaskRemoval(manager: harness.manager, task: task))
    }

    @Test("Lifecycle model covers documented transition paths")
    func lifecycleModelTransitionPaths() {
        let sequences: [[WebSocketState]] = [
            [.idle, .connecting, .connected, .disconnecting, .disconnected],
            [.idle, .connecting, .failed],
            [.connected, .reconnecting, .connecting, .connected],
            [.connected, .disconnected],
        ]

        for sequence in sequences {
            for (current, next) in zip(sequence, sequence.dropFirst()) {
                #expect(current.canTransition(to: next))
            }
        }
    }

    @Test("Seeded lifecycle walks stay inside the documented transition table")
    func seededLifecycleTransitionWalks() {
        var seed: UInt64 = 0xC0FFEE
        var state = WebSocketState.idle
        for _ in 0..<128 {
            let nextStates = Array(state.nextStates).sorted { $0.rawValue < $1.rawValue }
            if nextStates.isEmpty {
                #expect(state.isTerminal)
                // A new task starts a new lifecycle walk; this is not a
                // transition of the retired terminal handle.
                state = .idle
                continue
            }
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            let next = nextStates[Int(seed % UInt64(nextStates.count))]
            #expect(state.canTransition(to: next))
            if state == .disconnecting {
                #expect(next == .disconnected)
            }
            state = next
        }
    }

    @Test("Lifecycle model enforces terminal cleanup invariants")
    func lifecycleModelTerminalCleanupInvariants() {
        let sequences: [[WebSocketLifecycleModel.Event]] = [
            [.connect, .didOpen, .manualDisconnect, .didClose],
            [.connect, .didOpen, .peerRetryableClose, .reconnectTimerFired, .didOpen, .terminalFailure],
            [.connect, .terminalFailure],
            [.connect, .didOpen, .manualDisconnect, .staleDidOpen, .didClose],
        ]

        for sequence in sequences {
            var model = WebSocketLifecycleModel()
            for event in sequence {
                let generationBefore = model.generation
                let closeTimeoutBefore = model.closeTimeoutActive
                model.apply(event)
                if event == .staleDidOpen {
                    #expect(model.generation == generationBefore)
                    #expect(model.closeTimeoutActive == closeTimeoutBefore)
                }
                #expect(model.invariantsHold)
            }
        }
    }

    @Test("Final reconnect failure removes listeners and task runtime", arguments: [false, true], [false, true])
    func terminalFailureRemovesListeners(secondFailsOnResume: Bool, delayTerminalListener: Bool) async throws {
        let firstURLTask = StubWebSocketURLTask(taskIdentifier: 9_201)
        let secondURLTask = StubWebSocketURLTask(taskIdentifier: 9_202)
        let harness = StubMessagingHarness(maxReconnectAttempts: 1, stubTask: firstURLTask)
        harness.stubSession.enqueue(secondURLTask)
        let manager = harness.manager
        let recorder = WebSocketEventRecorder()
        let terminalGate = AsyncDispatchGate()
        defer { terminalGate.release() }

        if secondFailsOnResume {
            secondURLTask.setResumeHook { [weak manager, taskIdentifier = secondURLTask.taskIdentifier] in
                manager?.handleError(taskIdentifier: taskIdentifier, error: URLError(.cannotConnectToHost))
            }
        }

        let task = await manager.connect(url: URL(string: "wss://stub.invalid/socket")!)
        _ = await manager.addEventListener(for: task) { event in
            if delayTerminalListener, case .error(.maxReconnectAttemptsExceeded) = event {
                await terminalGate.arriveAndWait()
            }
            recorder.record(event)
        }

        let firstTaskIdentifier = try #require(await waitForRuntimeTaskIdentifier(manager: manager, task: task))
        #expect(firstTaskIdentifier == firstURLTask.taskIdentifier)
        manager.handleError(taskIdentifier: firstTaskIdentifier, error: URLError(.cannotConnectToHost))

        if !secondFailsOnResume {
            let secondTaskIdentifier = try #require(
                await waitForRuntimeTaskIdentifier(manager: manager, task: task, excluding: [firstTaskIdentifier])
            )
            #expect(secondTaskIdentifier == secondURLTask.taskIdentifier)
            manager.handleError(taskIdentifier: secondTaskIdentifier, error: URLError(.cannotConnectToHost))
        }

        // An immediately failing retry can disappear before the next poll.
        // Observe terminal cleanup, not the lifetime of that intermediate ID.
        #expect(await waitForListenerCleanup(manager: manager, task: task))
        #expect(await manager.task(withId: task.id) == nil)
        #expect(await task.state == .failed)
        #expect(await task.error == .maxReconnectAttemptsExceeded)
        #expect(await task.attemptedReconnectCount == 2)
        #expect(harness.stubSession.createdTasks.map(\.taskIdentifier) == [9_201, 9_202])
        #expect(firstURLTask.didCancelUnconditionally)
        #expect(secondURLTask.didCancelUnconditionally)
        if delayTerminalListener {
            #expect(await waitForCondition(timeout: 1.0) { terminalGate.hasArrivedSync })
            #expect(
                !recorder.snapshot().contains { event in
                    if case .error(.maxReconnectAttemptsExceeded) = event { return true }
                    return false
                })
        }
        terminalGate.release()
        // Partition retirement does not await user listener completion.
        #expect(
            await waitForEvent(recorder: recorder, timeout: 1.0) { event in
                if case .error(.maxReconnectAttemptsExceeded) = event { return true }
                return false
            })
        let terminalErrors = recorder.snapshot().filter { event in
            if case .error(.maxReconnectAttemptsExceeded) = event { return true }
            return false
        }
        #expect(terminalErrors.count == 1)
    }

    @Test("Server normal close does not trigger reconnect")
    func serverNormalCloseDoesNotReconnect() async throws {
        let harness = StubMessagingHarness(maxReconnectAttempts: 3)
        let manager = harness.manager

        let task = await manager.connect(url: URL(string: "wss://stub.invalid/socket")!)
        let firstTaskIdentifier = try #require(await waitForRuntimeTaskIdentifier(manager: manager, task: task))

        manager.handleDisconnected(
            taskIdentifier: firstTaskIdentifier,
            closeCode: .normalClosure,
            reason: "server-finished"
        )

        #expect(await waitForTaskRemoval(manager: manager, task: task))
        #expect(harness.stubSession.createdTasks.count == 1)
        #expect(await task.attemptedReconnectCount == 0)
    }

    @Test("Retryable server close triggers reconnect")
    func retryableServerCloseReconnects() async throws {
        let firstURLTask = StubWebSocketURLTask(taskIdentifier: 9_301)
        let secondURLTask = StubWebSocketURLTask(taskIdentifier: 9_302)
        let harness = StubMessagingHarness(maxReconnectAttempts: 2, stubTask: firstURLTask)
        harness.stubSession.enqueue(secondURLTask)
        let manager = harness.manager

        let task = await manager.connect(url: URL(string: "wss://stub.invalid/socket")!)
        let firstTaskIdentifier = try #require(await waitForRuntimeTaskIdentifier(manager: manager, task: task))

        manager.handleDisconnected(
            taskIdentifier: firstTaskIdentifier,
            closeCode: .goingAway,
            reason: "server-restart"
        )

        let secondTaskIdentifier = try #require(
            await waitForRuntimeTaskIdentifier(
                manager: manager,
                task: task,
                excluding: [firstTaskIdentifier]
            )
        )
        #expect(secondTaskIdentifier == secondURLTask.taskIdentifier)
        #expect(await task.attemptedReconnectCount == 1)
        #expect(harness.stubSession.createdTasks.count == 2)
        manager.handleDisconnected(taskIdentifier: secondTaskIdentifier, closeCode: .normalClosure, reason: nil)
        #expect(await waitForListenerCleanup(manager: manager, task: task))
    }

    private func waitForRuntimeTaskIdentifier(
        manager: WebSocketManager,
        task: WebSocketTask,
        excluding: Set<Int> = [],
        timeout: TimeInterval = 2.0
    ) async -> Int? {
        let deadline = Date().addingTimeInterval(TestWaitBudget.upperBound(timeout))
        while Date() < deadline {
            if let identifier = await manager.runtimeTaskIdentifier(for: task), !excluding.contains(identifier) {
                return identifier
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return nil
    }

    private func waitForEvent(
        recorder: WebSocketEventRecorder,
        timeout: TimeInterval,
        predicate: @escaping (WebSocketEvent) -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(TestWaitBudget.upperBound(timeout))
        while Date() < deadline {
            let events = recorder.snapshot()
            if events.contains(where: predicate) {
                return true
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    private func waitForTaskError(
        task: WebSocketTask,
        timeout: TimeInterval = 2.0,
        predicate: @escaping (WebSocketError?) -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(TestWaitBudget.upperBound(timeout))
        while Date() < deadline {
            if predicate(await task.error) {
                return true
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    private func waitForListenerCleanup(
        manager: WebSocketManager,
        task: WebSocketTask,
        timeout: TimeInterval = 2.0
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(TestWaitBudget.upperBound(timeout))
        while Date() < deadline {
            let listenerCount = await manager.listenerCount(for: task)
            let runtimeIdentifier = await manager.runtimeTaskIdentifier(for: task)
            let registeredTask = await manager.task(withId: task.id)
            if listenerCount == 0 && runtimeIdentifier == nil && registeredTask == nil {
                return true
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    private func waitForTaskRemoval(
        manager: WebSocketManager,
        task: WebSocketTask,
        timeout: TimeInterval = 2.0
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(TestWaitBudget.upperBound(timeout))
        while Date() < deadline {
            if await manager.task(withId: task.id) == nil {
                return true
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return false
    }
}

private struct WebSocketLifecycleModel {
    enum Event: Equatable {
        case connect
        case didOpen
        case staleDidOpen
        case manualDisconnect
        case didClose
        case peerRetryableClose
        case reconnectTimerFired
        case terminalFailure
    }

    private(set) var state = WebSocketState.idle
    private(set) var generation = 0
    private(set) var runtimeActive = false
    private(set) var eventHubFinished = false
    private(set) var reconnectScheduled = false
    private(set) var closeTimeoutActive = false
    private(set) var manualDisconnectRequested = false

    var invariantsHold: Bool {
        if state.isTerminal {
            return !runtimeActive
                && eventHubFinished
                && !reconnectScheduled
                && !closeTimeoutActive
        }
        if manualDisconnectRequested && reconnectScheduled {
            return false
        }
        return true
    }

    mutating func apply(_ event: Event) {
        switch event {
        case .connect:
            generation += 1
            state = .connecting
            runtimeActive = true
            eventHubFinished = false
            reconnectScheduled = false
            closeTimeoutActive = false
            manualDisconnectRequested = false
        case .didOpen:
            guard state == .connecting || state == .reconnecting else { return }
            state = .connected
        case .staleDidOpen:
            return
        case .manualDisconnect:
            manualDisconnectRequested = true
            reconnectScheduled = false
            closeTimeoutActive = true
            if state.canTransition(to: .disconnecting) {
                state = .disconnecting
            }
        case .didClose:
            state = .disconnected
            runtimeActive = false
            eventHubFinished = true
            reconnectScheduled = false
            closeTimeoutActive = false
        case .peerRetryableClose:
            guard state == .connected, !manualDisconnectRequested else { return }
            state = .reconnecting
            reconnectScheduled = true
        case .reconnectTimerFired:
            guard reconnectScheduled, !manualDisconnectRequested else { return }
            generation += 1
            state = .connecting
            reconnectScheduled = false
            runtimeActive = true
            eventHubFinished = false
        case .terminalFailure:
            state = .failed
            runtimeActive = false
            eventHubFinished = true
            reconnectScheduled = false
            closeTimeoutActive = false
        }
    }
}
