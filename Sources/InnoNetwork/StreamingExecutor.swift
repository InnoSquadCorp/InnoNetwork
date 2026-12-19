import Foundation

private actor StreamingTimeoutResultGate<Value: Sendable> {
    private var result: Result<Value, any Error>?
    private var waiters: [CheckedContinuation<Result<Value, any Error>, Never>] = []

    func wait() async -> Result<Value, any Error> {
        if let result { return result }
        return await withCheckedContinuation { continuation in
            if let result {
                continuation.resume(returning: result)
            } else {
                waiters.append(continuation)
            }
        }
    }

    @discardableResult
    func resolve(_ result: Result<Value, any Error>) -> Bool {
        guard self.result == nil else { return false }
        self.result = result
        let pending = waiters
        waiters.removeAll(keepingCapacity: false)
        for waiter in pending {
            waiter.resume(returning: result)
        }
        return true
    }
}

/// Executes a ``StreamingAPIDefinition`` request as a long-lived line-delimited
/// stream. Owns per-attempt request preparation, line iteration, optional
/// Last-Event-ID resume, response interceptor application, and lifecycle event
/// publication so ``DefaultNetworkClient/stream(_:)`` stays a thin sequence
/// factory.
///
/// The body of ``run(request:requestID:configuration:executionRuntime:sink:)``
/// preserves the same observable sequence the inline `stream(_:)` body emitted
/// before extraction:
///
/// 1. `requestStart` event
/// 2. session-level then per-endpoint request interceptors, then
///    `RefreshTokenPolicy.applyCurrentToken`
/// 3. `requestAdapted` event
/// 4. rate-limit and dedicated stream admission at the physical dispatch boundary
/// 5. transport `bytes(for:context:)` call
/// 6. `responseReceived` event
/// 7. session-level response interceptors (the `Response.data` is intentionally
///    empty because stream contents are decoded line-by-line)
/// 8. acceptable status code validation with optional retry-policy handling
///    before any stream body bytes are consumed
/// 9. line iteration with `decode(line:)` and event id tracking
/// 10. resume decision when the iterator throws mid-stream
/// 11. `requestFinished` on clean completion or `requestFailed` on terminal error
package struct StreamingExecutor: Sendable {
    package let session: URLSessionProtocol
    package let eventHub: NetworkEventHub

    package init(session: URLSessionProtocol, eventHub: NetworkEventHub) {
        self.session = session
        self.eventHub = eventHub
    }

    package func run<T: StreamingAPIDefinition>(
        request: T,
        requestID: UUID,
        configuration: NetworkConfiguration,
        executionRuntime: RequestExecutionRuntime,
        sink: StreamingOutputSink<T.Output>
    ) async {
        let resumePolicy = request.resumePolicy
        let timeoutPolicy = request.timeoutPolicy
        let logicalStart = executionRuntime.clock.monotonicNow()
        do {
            guard !(request is any RequestSecurityProviding) else {
                throw RequestSecurityFailure.unsupportedExecution.networkError
            }
            try Self.validateSessionAuthentication(request, configuration: configuration)
            try resumePolicy.validate()
        } catch {
            let mapped = Self.mapTransportError(error, startedAt: nil)
            let nsError = mapped as NSError
            await eventHub.publishTerminal(
                .requestFailed(
                    requestID: requestID,
                    errorCode: nsError.code,
                    message: mapped.observabilityCategory
                ),
                requestID: requestID,
                observers: configuration.eventObservers
            )
            await eventHub.finish(requestID: requestID)
            sink.finish(throwing: mapped)
            return
        }

        let initialNetworkSnapshot: NetworkSnapshot?
        do {
            initialNetworkSnapshot = try await withStreamingTimeout(
                phase: .total,
                phaseBudget: nil,
                totalBudget: timeoutPolicy.total,
                logicalStart: logicalStart,
                clock: executionRuntime.clock
            ) {
                await configuration.networkMonitor?.currentSnapshot()
            }
        } catch {
            let mapped = Self.mapTransportError(error, startedAt: nil)
            let nsError = mapped as NSError
            await eventHub.publishTerminal(
                .requestFailed(
                    requestID: requestID,
                    errorCode: nsError.code,
                    message: mapped.observabilityCategory
                ),
                requestID: requestID,
                observers: configuration.eventObservers
            )
            await eventHub.finish(requestID: requestID)
            sink.finish(throwing: mapped)
            return
        }

        let resumeBudget = resumePolicy.maxAttempts
        var resumeState = StreamingResumeState()
        var resumeAttempts = 0
        var handshakeRetryState = StreamingHandshakeRetryState(snapshot: initialNetworkSnapshot)
        // A handshake rejected with a refreshable status is replayed once
        // through the session refresh, exactly like a buffered request. The
        // flag is cleared whenever a handshake is accepted, so a stream that
        // resumes hours later can refresh again.
        var replayedAfterRefresh = false
        var refreshReplayGeneration: UInt64?

        while true {
            do {
                let attemptRetryIndex = resumeAttempts + handshakeRetryState.retryIndex
                let recoveringFromGeneration = refreshReplayGeneration
                refreshReplayGeneration = nil
                let attemptResult = try await runAttempt(
                    request: request,
                    requestID: requestID,
                    configuration: configuration,
                    executionRuntime: executionRuntime,
                    resumeState: &resumeState,
                    retryIndex: attemptRetryIndex,
                    resumePolicy: resumePolicy,
                    timeoutPolicy: timeoutPolicy,
                    logicalStart: logicalStart,
                    isResuming: resumeAttempts > 0,
                    recoveringFromGeneration: recoveringFromGeneration,
                    sink: sink
                )
                replayedAfterRefresh = false

                switch attemptResult {
                case .transportFailure(
                    let streamError,
                    let attemptStartedAt,
                    let networkResponse
                ):
                    // Mid-stream transport disconnect. Resume only when:
                    // - resume policy is active
                    // - attempt budget remains
                    // - this attempt observed a safe cursor (empty cursor
                    //   explicitly resets Last-Event-ID)
                    let canResume = resumeState.canReconnect(
                        maxAttempts: resumeBudget,
                        completedResumeAttempts: resumeAttempts,
                        permitsCursorlessReconnect: resumePolicy.permitsCursorlessReconnect
                    )
                    if canResume && Self.isResumableTransportError(streamError) {
                        await eventHub.publishPhysicalTransportCompletion(
                            requestID: requestID,
                            statusCode: networkResponse.statusCode,
                            observers: configuration.eventObservers,
                            occurredAt: executionRuntime.clock.now()
                        )
                        resumeAttempts += 1
                        let reconnectDelay = resumePolicy.reconnectDelay(serverHint: resumeState.serverRetryDelay)
                        try await withStreamingTimeout(
                            phase: .total,
                            phaseBudget: nil,
                            totalBudget: timeoutPolicy.total,
                            logicalStart: logicalStart,
                            clock: executionRuntime.clock
                        ) {
                            try await Self.waitBeforeResume(
                                delay: reconnectDelay,
                                executionRuntime: executionRuntime
                            )
                        }
                        try Task.checkCancellation()
                        continue
                    }
                    throw StreamingAttemptFailure(error: streamError, startedAt: attemptStartedAt)

                case .completed(let networkResponse, let streamedByteCount):
                    let reconnectsAfterEOF =
                        resumePolicy.reconnectsAfterEOF
                        && resumeState.canReconnect(
                            maxAttempts: resumeBudget,
                            completedResumeAttempts: resumeAttempts,
                            permitsCursorlessReconnect: resumePolicy.permitsCursorlessReconnect
                        )
                    if reconnectsAfterEOF {
                        await eventHub.publishPhysicalTransportCompletion(
                            requestID: requestID,
                            statusCode: networkResponse.statusCode,
                            observers: configuration.eventObservers,
                            occurredAt: executionRuntime.clock.now()
                        )
                        resumeAttempts += 1
                        let reconnectDelay = resumePolicy.reconnectDelay(serverHint: resumeState.serverRetryDelay)
                        try await withStreamingTimeout(
                            phase: .total,
                            phaseBudget: nil,
                            totalBudget: timeoutPolicy.total,
                            logicalStart: logicalStart,
                            clock: executionRuntime.clock
                        ) {
                            try await Self.waitBeforeResume(
                                delay: reconnectDelay,
                                executionRuntime: executionRuntime
                            )
                        }
                        continue
                    }
                    // Stream completed cleanly.
                    await eventHub.publishTerminal(
                        .requestFinished(
                            requestID: requestID,
                            statusCode: networkResponse.statusCode,
                            byteCount: streamedByteCount
                        ),
                        requestID: requestID,
                        observers: configuration.eventObservers
                    )
                    await eventHub.finish(requestID: requestID)
                    sink.finish()
                    return
                }
            } catch {
                let failure = error as? StreamingAttemptFailure
                if let failure,
                    !replayedAfterRefresh,
                    failure.phase == .handshake,
                    request.sessionAuthentication != .anonymous,
                    let refreshCoordinator = executionRuntime.refreshCoordinator,
                    case .statusCode(let rejected)? = failure.error as? NetworkError,
                    let failedRequest = failure.request,
                    await refreshCoordinator.shouldRefresh(
                        statusCode: rejected.statusCode,
                        request: failedRequest
                    )
                {
                    // No body byte was delivered, so the handshake can be
                    // replayed safely. The next attempt rebuilds the request
                    // and takes its token from the refresh coordinator.
                    replayedAfterRefresh = true
                    refreshReplayGeneration = failure.refreshGeneration ?? 0
                    continue
                }
                do {
                    if let failure,
                        try await retryHandshakeIfNeeded(
                            failure,
                            state: &handshakeRetryState,
                            configuration: configuration,
                            executionRuntime: executionRuntime,
                            requestID: requestID,
                            timeoutPolicy: timeoutPolicy,
                            logicalStart: logicalStart
                        )
                    {
                        // A refresh that failed in transit while recovering
                        // from a rejected token leaves that token rejected:
                        // the retry recovers again instead of sending it,
                        // because this handshake has already used its one
                        // replay. A handshake failure is retried with the
                        // token it sent.
                        if failure.phase == .preparation {
                            refreshReplayGeneration = failure.refreshGeneration
                        }
                        continue
                    }
                } catch {
                    let mapped = Self.mapTransportError(
                        error,
                        startedAt: failure?.startedAt
                    )
                    let surfaced = configuration.captureFailurePayload ? mapped : mapped.redactingFailurePayload()
                    let nsError = surfaced as NSError
                    await eventHub.publishTerminal(
                        .requestFailed(
                            requestID: requestID,
                            errorCode: nsError.code,
                            message: surfaced.observabilityCategory
                        ),
                        requestID: requestID,
                        observers: configuration.eventObservers
                    )
                    await eventHub.finish(requestID: requestID)
                    sink.finish(throwing: surfaced)
                    return
                }

                let mapped = Self.mapTransportError(
                    failure?.error ?? error,
                    startedAt: failure?.startedAt
                )
                let surfaced = configuration.captureFailurePayload ? mapped : mapped.redactingFailurePayload()
                let nsError = surfaced as NSError
                await eventHub.publishTerminal(
                    .requestFailed(
                        requestID: requestID,
                        errorCode: nsError.code,
                        message: surfaced.observabilityCategory
                    ),
                    requestID: requestID,
                    observers: configuration.eventObservers
                )
                await eventHub.finish(requestID: requestID)
                sink.finish(throwing: surfaced)
                return
            }
        }
    }

    // MARK: - Helpers

    private static func validateSessionAuthentication<T: StreamingAPIDefinition>(
        _ request: T,
        configuration: NetworkConfiguration
    ) throws {
        guard request.sessionAuthentication == .required,
            configuration.refreshTokenPolicy == nil
        else {
            return
        }
        throw NetworkError.configuration(
            reason: .invalidRequest(
                "Session-auth-required endpoints require NetworkConfiguration.refreshTokenPolicy."
            )
        )
    }

    private func runAttempt<T: StreamingAPIDefinition>(
        request: T,
        requestID: UUID,
        configuration: NetworkConfiguration,
        executionRuntime: RequestExecutionRuntime,
        resumeState: inout StreamingResumeState,
        retryIndex: Int,
        resumePolicy: StreamingResumePolicy,
        timeoutPolicy: StreamingTimeoutPolicy,
        logicalStart: Duration,
        isResuming: Bool,
        recoveringFromGeneration: UInt64?,
        sink: StreamingOutputSink<T.Output>
    ) async throws -> StreamingAttemptResult {
        var attemptStartedAt: Date?
        var retryRequest: URLRequest?
        var appliedRefreshGeneration: UInt64?
        do {
            try Task.checkCancellation()
            resumeState.beginAttempt()
            var urlRequest = try Self.makeURLRequest(
                for: request,
                configuration: configuration,
                lastSeenEventID: resumeState.lastSeenEventID,
                resumeHeader: resumePolicy.headerName,
                isResuming: isResuming
            )
            retryRequest = urlRequest

            await eventHub.publish(
                .requestStart(
                    requestID: requestID,
                    method: urlRequest.httpMethod ?? "UNKNOWN",
                    url: NetworkURLMetadataRedactor.string(from: urlRequest.url),
                    retryIndex: retryIndex
                ),
                requestID: requestID,
                observers: configuration.eventObservers
            )

            let requestBeforeInterceptors = urlRequest
            let adapted: (request: URLRequest, refreshGeneration: UInt64?)
            do {
                adapted = try await withStreamingTimeout(
                    phase: .total,
                    phaseBudget: nil,
                    totalBudget: timeoutPolicy.total,
                    logicalStart: logicalStart,
                    clock: executionRuntime.clock
                ) {
                    try await applyRequestInterceptors(
                        requestBeforeInterceptors,
                        sessionInterceptors: configuration.requestInterceptors,
                        endpointInterceptors: request.requestInterceptors,
                        sessionSigners: configuration.requestSigners,
                        endpointSigners: request.requestSigners,
                        sessionAuthentication: request.sessionAuthentication,
                        refreshCoordinator: executionRuntime.refreshCoordinator,
                        recoveringFromGeneration: recoveringFromGeneration
                    )
                }
            } catch {
                // Nothing was sent: an interceptor, the session token or its
                // refresh, or a signer failed. The retry policy judges the
                // failure against this stream's request, as it would for a
                // buffered request, instead of ending the stream. An attempt
                // that was recovering from a rejected token hands that
                // generation on, so its retry recovers again.
                throw StreamingAttemptFailure(
                    error: error,
                    startedAt: attemptStartedAt,
                    phase: Self.isExplicitStreamingDeadline(error) ? .terminalDeadline : .preparation,
                    request: requestBeforeInterceptors,
                    refreshGeneration: recoveringFromGeneration
                )
            }
            urlRequest = adapted.request
            appliedRefreshGeneration = adapted.refreshGeneration
            retryRequest = urlRequest

            // Streaming applies endpoint/session interceptors, auth tokens,
            // and signing headers in one stage. Validate the resulting
            // request before publishing it as adapted or opening URLSession
            // bytes so no adapter can bypass the builder's URL policy.
            try NetworkURLAdmission.validate(
                urlRequest,
                policy: .http(allowsInsecure: configuration.allowsInsecureHTTP)
            )

            await eventHub.publish(
                .requestAdapted(
                    requestID: requestID,
                    method: urlRequest.httpMethod ?? "UNKNOWN",
                    url: NetworkURLMetadataRedactor.string(from: urlRequest.url),
                    retryIndex: retryIndex
                ),
                requestID: requestID,
                observers: configuration.eventObservers
            )

            let baseContext = NetworkRequestContext(
                requestID: requestID,
                retryIndex: retryIndex,
                metricsReporter: configuration.metricsReporter,
                trustPolicy: configuration.trustPolicy,
                eventObservers: configuration.eventObservers,
                redirectPolicy: configuration.redirectPolicy,
                allowsInsecureHTTP: configuration.allowsInsecureHTTP,
                allowsAutomaticRedirects: resumePolicy.headerName == nil,
                allowsURLCacheStorage: true
            )
            let hasRequestSigners =
                !configuration.requestSigners.isEmpty || !request.requestSigners.isEmpty
            let signingContext =
                hasRequestSigners ? baseContext.restrictingSignedRequestSharing() : baseContext
            // The stream handshake takes part in the host's circuit breaker:
            // an open circuit rejects it before transport, and its outcome
            // (status or transport failure) is recorded. Bytes delivered
            // after an accepted handshake are not breaker evidence, because
            // a long-lived stream normally ends by disconnecting.
            let circuitPolicy = configuration.circuitBreakerPolicy
            let circuitProbe = try await executionRuntime.circuitBreakers.prepare(
                request: urlRequest,
                policy: circuitPolicy
            )
            let streamPermit: StreamingTransportPermit
            do {
                streamPermit = try await acquireStreamingTransportPermit(
                    request: urlRequest,
                    requestID: requestID,
                    retryIndex: retryIndex,
                    configuration: configuration,
                    executionRuntime: executionRuntime,
                    totalBudget: timeoutPolicy.total,
                    logicalStart: logicalStart
                )
            } catch {
                // A local admission or rate-limit rejection produced no
                // transport outcome for the host.
                await executionRuntime.circuitBreakers.abandon(circuitProbe)
                throw error
            }
            let streamGrant = streamPermit.admissionGrant
            do {
                attemptStartedAt = executionRuntime.clock.now()
                await eventHub.publish(
                    .decision(
                        NetworkDecision(
                            requestID: requestID,
                            attemptIndex: retryIndex,
                            kind: .dispatch,
                            outcome: .allowed,
                            reason: .policyAllowed,
                            occurredAt: attemptStartedAt ?? executionRuntime.clock.now()
                        )
                    ),
                    requestID: requestID,
                    observers: configuration.eventObservers
                )
                // Decided after every wait, right before the handshake is
                // sent: the session's cookie store can change while it waits
                // for the circuit breaker, quota or admission.
                let (transportRequest, context) = CredentialedURLCacheIsolation.isolate(
                    urlRequest,
                    context: signingContext,
                    sensitiveHeaderNames: configuration.responseCacheSensitiveHeaderNames,
                    session: session
                )
                let bytes: URLSession.AsyncBytes
                let response: URLResponse
                do {
                    (bytes, response) = try await withStreamingTimeout(
                        phase: .firstResponse,
                        phaseBudget: timeoutPolicy.firstResponse,
                        totalBudget: timeoutPolicy.total,
                        logicalStart: logicalStart,
                        clock: executionRuntime.clock,
                        onDiscarded: { result in result.0.task.cancel() },
                        operation: {
                            try await session.bytes(for: transportRequest, context: context)
                        }
                    )
                } catch {
                    // Classify before the breaker judges it, as buffered
                    // requests do: a custom trust policy reports a raw
                    // `TrustEvaluationError` here, which only the mapped
                    // `.trustEvaluationFailed` lets the breaker recognize.
                    await executionRuntime.circuitBreakers.recordFailure(
                        request: transportRequest,
                        policy: circuitPolicy,
                        error: Self.mapTransportError(error, startedAt: attemptStartedAt),
                        probe: circuitProbe
                    )
                    throw StreamingAttemptFailure(
                        error: error,
                        startedAt: attemptStartedAt,
                        phase: Self.isExplicitStreamingDeadline(error) ? .terminalDeadline : .handshake,
                        request: retryRequest,
                        refreshGeneration: appliedRefreshGeneration
                    )
                }
                // Stop rejected handshakes and abandoned/erroring decoders too.
                // Receiving headers does not mean the response body has completed.
                defer { bytes.task.cancel() }
                guard let httpResponse = response as? HTTPURLResponse else {
                    await executionRuntime.circuitBreakers.abandon(circuitProbe)
                    throw NetworkError.policyRejected(.nonHTTPResponse)
                }
                await executionRuntime.circuitBreakers.recordStatus(
                    request: transportRequest,
                    policy: circuitPolicy,
                    statusCode: httpResponse.statusCode,
                    probe: circuitProbe
                )
                let responseReceivedAt = executionRuntime.clock.now()
                if let rateReservation = streamPermit.rateReservation {
                    await executionRuntime.rateLimit?.observe(
                        response: httpResponse,
                        for: transportRequest,
                        reservation: rateReservation
                    )
                }
                await eventHub.publish(
                    .responseReceived(
                        requestID: requestID,
                        statusCode: httpResponse.statusCode,
                        byteCount: 0
                    ),
                    requestID: requestID,
                    observers: configuration.eventObservers,
                    occurredAt: responseReceivedAt
                )

                var networkResponse = Response(
                    statusCode: httpResponse.statusCode,
                    data: Data(),
                    request: urlRequest,
                    response: httpResponse,
                    kind: .headersOnly
                )
                let interceptedRequest = urlRequest
                for interceptor in configuration.responseInterceptors {
                    let response = networkResponse
                    networkResponse = try await withStreamingTimeout(
                        phase: .total,
                        phaseBudget: nil,
                        totalBudget: timeoutPolicy.total,
                        logicalStart: logicalStart,
                        clock: executionRuntime.clock
                    ) {
                        try await interceptor.adapt(response, request: interceptedRequest)
                    }
                }

                let acceptable = request.acceptableStatusCodes ?? configuration.acceptableStatusCodes
                guard acceptable.contains(networkResponse.statusCode) else {
                    throw StreamingAttemptFailure(
                        error: NetworkError.statusCode(networkResponse),
                        startedAt: attemptStartedAt,
                        phase: .handshake,
                        request: urlRequest,
                        refreshGeneration: appliedRefreshGeneration
                    )
                }

                let streamingLineByteLimit = max(1, configuration.streamingLineByteLimit)
                let result = try await consumeAttemptBytes(
                    bytes,
                    request: request,
                    networkResponse: networkResponse,
                    httpResponse: httpResponse,
                    maxLineBytes: streamingLineByteLimit,
                    resumeState: &resumeState,
                    attemptStartedAt: attemptStartedAt,
                    timeoutPolicy: timeoutPolicy,
                    logicalStart: logicalStart,
                    clock: executionRuntime.clock,
                    sink: sink
                )
                if let streamGrant {
                    await executionRuntime.streamAdmission?.release(scope: streamGrant.scope)
                }
                return result
            } catch {
                if let streamGrant {
                    await executionRuntime.streamAdmission?.release(scope: streamGrant.scope)
                }
                if let rateReservation = streamPermit.rateReservation {
                    await executionRuntime.rateLimit?.finish(rateReservation)
                }
                throw error
            }
        } catch let failure as StreamingAttemptFailure {
            throw failure
        } catch {
            throw StreamingAttemptFailure(error: error, startedAt: attemptStartedAt)
        }
    }

    private struct StreamingTransportPermit {
        let admissionGrant: RequestAdmissionGrant?
        let rateReservation: RateLimitReservation?
    }

    private func acquireStreamingTransportPermit(
        request: URLRequest,
        requestID: UUID,
        retryIndex: Int,
        configuration: NetworkConfiguration,
        executionRuntime: RequestExecutionRuntime,
        totalBudget: Duration?,
        logicalStart: Duration
    ) async throws -> StreamingTransportPermit {
        let rateReservation: RateLimitReservation?
        do {
            rateReservation = try await withStreamingTimeout(
                phase: .total,
                phaseBudget: nil,
                totalBudget: totalBudget,
                logicalStart: logicalStart,
                clock: executionRuntime.clock,
                onDiscarded: { reservation in
                    if let reservation {
                        await executionRuntime.rateLimit?.refund(reservation)
                    }
                },
                operation: {
                    try await executionRuntime.rateLimit?.reserve(for: request)
                }
            )
        } catch RateLimitAdmissionFailure.queueFull {
            throw NetworkError.policyRejected(.rateLimitQueueFull)
        } catch RateLimitAdmissionFailure.scopeLimitReached {
            throw NetworkError.policyRejected(.rateLimitScopeLimitReached)
        } catch RateLimitAdmissionFailure.invalidConfiguration(let message) {
            throw NetworkError.configuration(reason: .invalidRequest(message))
        }

        if let rateReservation {
            await eventHub.publish(
                .decision(
                    NetworkDecision(
                        requestID: requestID,
                        attemptIndex: retryIndex,
                        kind: .rateLimit,
                        outcome: rateReservation.wasDelayed ? .delayed : .allowed,
                        reason: rateReservation.wasDelayed ? .localQuota : .policyAllowed
                    )
                ),
                requestID: requestID,
                observers: configuration.eventObservers
            )
        }

        var grant: RequestAdmissionGrant?
        do {
            while true {
                grant = try await withStreamingTimeout(
                    phase: .total,
                    phaseBudget: nil,
                    totalBudget: totalBudget,
                    logicalStart: logicalStart,
                    clock: executionRuntime.clock,
                    onDiscarded: { grant in
                        if let grant {
                            await executionRuntime.streamAdmission?.release(scope: grant.scope)
                        }
                    },
                    operation: {
                        try await executionRuntime.streamAdmission?.acquire(for: request)
                    }
                )
                if let grant {
                    await eventHub.publish(
                        .decision(
                            NetworkDecision(
                                requestID: requestID,
                                attemptIndex: retryIndex,
                                kind: .admission,
                                outcome: grant.wasQueued ? .delayed : .allowed,
                                reason: .policyAllowed
                            )
                        ),
                        requestID: requestID,
                        observers: configuration.eventObservers
                    )
                }

                guard let rateReservation,
                    let dispatchWait = await executionRuntime.rateLimit?.commit(rateReservation)
                else {
                    return StreamingTransportPermit(
                        admissionGrant: grant,
                        rateReservation: rateReservation
                    )
                }
                if let currentGrant = grant {
                    await executionRuntime.streamAdmission?.release(scope: currentGrant.scope)
                    grant = nil
                }
                await eventHub.publish(
                    .decision(
                        NetworkDecision(
                            requestID: requestID,
                            attemptIndex: retryIndex,
                            kind: .rateLimit,
                            outcome: .delayed,
                            reason: .localQuota
                        )
                    ),
                    requestID: requestID,
                    observers: configuration.eventObservers
                )
                try await withStreamingTimeout(
                    phase: .total,
                    phaseBudget: nil,
                    totalBudget: totalBudget,
                    logicalStart: logicalStart,
                    clock: executionRuntime.clock
                ) {
                    try await executionRuntime.clock.sleep(for: dispatchWait)
                }
            }
        } catch {
            if let grant {
                await executionRuntime.streamAdmission?.release(scope: grant.scope)
            }
            if let rateReservation {
                await executionRuntime.rateLimit?.refund(rateReservation)
            }
            switch error {
            case RequestAdmissionFailure.queueFull:
                throw NetworkError.policyRejected(.admissionQueueFull)
            case RequestAdmissionFailure.queueWaitExpired:
                throw NetworkError.policyRejected(.admissionWaitExpired)
            default:
                throw error
            }
        }
    }

    private func consumeAttemptBytes<T: StreamingAPIDefinition>(
        _ bytes: URLSession.AsyncBytes,
        request: T,
        networkResponse: Response,
        httpResponse: HTTPURLResponse,
        maxLineBytes: Int,
        resumeState: inout StreamingResumeState,
        attemptStartedAt: Date?,
        timeoutPolicy: StreamingTimeoutPolicy,
        logicalStart: Duration,
        clock: any InnoNetworkClock,
        sink: StreamingOutputSink<T.Output>
    ) async throws -> StreamingAttemptResult {
        var streamedByteCount = 0
        var iterator = bytes.makeAsyncIterator()
        var skipsLeadingLF = false
        let decode = request.makeFrameDecoder()
        let watchdog = StreamingTimeoutWatchdog(
            policy: timeoutPolicy,
            logicalStart: logicalStart,
            clock: clock,
            cancelTransport: { bytes.task.cancel() }
        )
        defer { watchdog.finish() }
        while true {
            let frame: BoundedStreamLine?
            do {
                frame = try await Self.nextBoundedLine(
                    from: &iterator,
                    skipsLeadingLF: &skipsLeadingLF,
                    maxBytes: maxLineBytes,
                    onActivity: { watchdog.recordNetworkActivity() }
                )
            } catch is CancellationError {
                if let timeoutPhase = watchdog.revalidateDeadline() {
                    switch timeoutPhase {
                    case .firstEvent, .idle:
                        return .transportFailure(
                            timeoutPhase.error,
                            attemptStartedAt,
                            networkResponse
                        )
                    case .firstResponse, .total:
                        throw timeoutPhase.error
                    }
                }
                throw NetworkError.cancelled
            } catch let error as StreamingLineTooLargeError {
                throw Self.streamFrameTooLargeError(
                    byteCount: error.byteCount,
                    maxBytes: maxLineBytes,
                    networkResponse: networkResponse,
                    fallbackResponse: httpResponse
                )
            } catch {
                if let timeoutPhase = watchdog.timeoutPhase {
                    switch timeoutPhase {
                    case .firstEvent, .idle:
                        return .transportFailure(
                            timeoutPhase.error,
                            attemptStartedAt,
                            networkResponse
                        )
                    case .firstResponse, .total:
                        throw timeoutPhase.error
                    }
                }
                return .transportFailure(error, attemptStartedAt, networkResponse)
            }

            if let timeoutPhase = watchdog.revalidateDeadline() {
                switch timeoutPhase {
                case .firstEvent, .idle:
                    return .transportFailure(
                        timeoutPhase.error,
                        attemptStartedAt,
                        networkResponse
                    )
                case .firstResponse, .total:
                    throw timeoutPhase.error
                }
            }

            guard let frame else {
                return .completed(networkResponse, streamedByteCount)
            }
            let line = frame.line
            try Task.checkCancellation()
            streamedByteCount += frame.byteCount
            let decoded: StreamingDecodedFrame<T.Output>
            do {
                decoded = try decode(line)
            } catch  where NetworkError.isCancellation(error) {
                throw NetworkError.cancelled
            } catch {
                throw NetworkError.decoding(
                    stage: .streamFrame,
                    underlying: SendableUnderlyingError(error),
                    response: Response(
                        statusCode: networkResponse.statusCode,
                        data: Data(line.utf8),
                        request: networkResponse.request,
                        response: networkResponse.response ?? httpResponse
                    )
                )
            }
            if let timeoutPhase = watchdog.admitDecodedFrame(
                deliversEvent: decoded.output != nil
            ) {
                switch timeoutPhase {
                case .firstEvent, .idle:
                    return .transportFailure(
                        timeoutPhase.error,
                        attemptStartedAt,
                        networkResponse
                    )
                case .firstResponse, .total:
                    throw timeoutPhase.error
                }
            }
            switch decoded.control.cursor {
            case .unchanged:
                break
            case .clear:
                resumeState.observe(eventID: "")
            case .set(let eventID):
                if Self.isValidLastEventIDCursor(eventID) {
                    resumeState.observe(eventID: eventID)
                } else {
                    resumeState.rejectEventID()
                }
            }
            resumeState.observe(retryDelay: decoded.control.retryDelay)

            if let output = decoded.output {
                // A consumer that takes its time holds the stream without it
                // being idle; only the total budget keeps running.
                watchdog.beginConsumerWait()
                defer { watchdog.endConsumerWait() }
                try await withStreamingTimeout(
                    phase: .total,
                    phaseBudget: nil,
                    totalBudget: timeoutPolicy.total,
                    logicalStart: logicalStart,
                    clock: clock
                ) {
                    try await sink.yield(output)
                }
            }
        }
    }

    package static func waitBeforeResume(
        delay: TimeInterval,
        executionRuntime: RequestExecutionRuntime
    ) async throws {
        guard delay > 0 else { return }
        try await executionRuntime.clock.sleep(for: .seconds(delay))
    }

    package static func isResumableTransportError(_ error: Error) -> Bool {
        switch NetworkError.mapTransportError(error) {
        case .timeout, .reachability: true
        default: false
        }
    }

    private func retryHandshakeIfNeeded(
        _ failure: StreamingAttemptFailure,
        state: inout StreamingHandshakeRetryState,
        configuration: NetworkConfiguration,
        executionRuntime: RequestExecutionRuntime,
        requestID: UUID,
        timeoutPolicy: StreamingTimeoutPolicy,
        logicalStart: Duration
    ) async throws -> Bool {
        guard failure.phase == .handshake || failure.phase == .preparation,
            let policy = configuration.retryPolicy
        else {
            return false
        }

        let networkError = Self.mapTransportError(failure.error, startedAt: failure.startedAt)
        // A preparation failure is judged against the stream's own request:
        // a response it carries came from another exchange, such as the
        // session refresh, and its request is not the one being retried.
        let request =
            failure.phase == .preparation
            ? failure.request
            : networkError.underlyingRequest ?? failure.request
        let decision = policy.shouldRetry(
            error: networkError,
            retryIndex: state.retryIndex,
            request: request,
            response: networkError.underlyingHTTPResponse
        )
        if case .noRetry = decision {
            return false
        }
        guard state.totalRetries < policy.maxTotalRetries else {
            return false
        }

        let computedDelay = policy.retryDelay(for: state.retryIndex)
        let delay = Self.retryDelay(
            for: decision,
            computedDelay: computedDelay,
            policy: policy
        )
        await eventHub.publish(
            .retryScheduled(
                requestID: requestID,
                retryIndex: state.retryIndex,
                delay: delay,
                reason: networkError.observabilityCategory
            ),
            requestID: requestID,
            observers: configuration.eventObservers
        )

        var nextRetryIndex = state.retryIndex + 1
        // Same rule as buffered requests: only a connectivity failure can be
        // cured by a path change, and it is judged against the path at the
        // failure.
        if policy.waitsForNetworkChanges,
            networkError.isConnectivityFailure,
            let monitor = configuration.networkMonitor
        {
            let requestSnapshot = state.snapshot
            let monitorTimeout = try boundedNetworkChangeTimeout(
                configuredTimeout: policy.networkChangeTimeout,
                totalBudget: timeoutPolicy.total,
                logicalStart: logicalStart,
                clock: executionRuntime.clock
            )
            let wait = try await withStreamingTimeout(
                phase: .total,
                phaseBudget: nil,
                totalBudget: timeoutPolicy.total,
                logicalStart: logicalStart,
                clock: executionRuntime.clock
            ) {
                await monitor.waitForConnectivityRecovery(
                    afterFailureOf: requestSnapshot,
                    timeout: monitorTimeout
                )
            }
            if policy.shouldResetAttempts(afterNetworkChangeFrom: wait.baseline, to: wait.changed) {
                nextRetryIndex = 0
            }
        }

        try await withStreamingTimeout(
            phase: .total,
            phaseBudget: nil,
            totalBudget: timeoutPolicy.total,
            logicalStart: logicalStart,
            clock: executionRuntime.clock
        ) {
            guard delay > 0 else { return }
            try await executionRuntime.clock.sleep(for: .seconds(delay))
        }

        // The path the next attempt starts on.
        if let monitor = configuration.networkMonitor {
            let previousSnapshot = state.snapshot
            state.snapshot = try await withStreamingTimeout(
                phase: .total,
                phaseBudget: nil,
                totalBudget: timeoutPolicy.total,
                logicalStart: logicalStart,
                clock: executionRuntime.clock
            ) {
                await monitor.currentSnapshot() ?? previousSnapshot
            }
        }
        state.retryIndex = nextRetryIndex
        state.totalRetries += 1
        try Task.checkCancellation()
        return true
    }

    private static func retryDelay(
        for decision: RetryDecision,
        computedDelay: TimeInterval,
        policy: RetryPolicy
    ) -> TimeInterval {
        switch decision {
        case .noRetry, .retry:
            return computedDelay
        case .retryAfter(let serverHint):
            let hintedDelay = max(serverHint, computedDelay)
            if let maxRetryAfterDelay = policy.maxRetryAfterDelay {
                return min(hintedDelay, max(maxRetryAfterDelay, computedDelay))
            }
            return hintedDelay
        }
    }

    private static func nextBoundedLine<Iterator: AsyncIteratorProtocol>(
        from iterator: inout Iterator,
        skipsLeadingLF: inout Bool,
        maxBytes: Int,
        onActivity: () -> Void = {}
    ) async throws -> BoundedStreamLine? where Iterator.Element == UInt8 {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(min(maxBytes, 4 * 1024))

        while let byte = try await iterator.next() {
            onActivity()
            if skipsLeadingLF {
                skipsLeadingLF = false
                if byte == 0x0A { continue }
            }
            if byte == 0x0A || byte == 0x0D {
                skipsLeadingLF = byte == 0x0D
                return BoundedStreamLine(
                    line: String(decoding: bytes, as: UTF8.self),
                    byteCount: bytes.count
                )
            }

            bytes.append(byte)
            if bytes.count > maxBytes {
                throw StreamingLineTooLargeError(byteCount: bytes.count)
            }
        }

        guard !bytes.isEmpty else { return nil }
        return BoundedStreamLine(
            line: String(decoding: bytes, as: UTF8.self),
            byteCount: bytes.count
        )
    }

    /// Runs one streaming step under the earlier of its phase and total
    /// deadlines. Internal rather than private so tests can run one step on
    /// its own.
    func withStreamingTimeout<Value: Sendable>(
        phase: StreamingTimeoutPhase,
        phaseBudget: Duration?,
        totalBudget: Duration?,
        logicalStart: Duration,
        clock: any InnoNetworkClock,
        onDiscarded: @escaping @Sendable (Value) async -> Void = { _ in },
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let startedAt = clock.monotonicNow()
        var deadlines: [(instant: Duration, phase: StreamingTimeoutPhase)] = []
        if let phaseBudget {
            deadlines.append((startedAt + phaseBudget, phase))
        }
        if let totalBudget {
            deadlines.append((logicalStart + totalBudget, .total))
        }
        guard let selected = deadlines.min(by: { $0.instant < $1.instant }) else {
            return try await operation()
        }
        guard selected.instant > startedAt else { throw selected.phase.error }

        // A structured task group cannot return until every child finishes,
        // even after cancelling the losing child. Interceptors and callback
        // bridges are allowed to observe cancellation without returning
        // immediately, so use an explicit single-result gate: the caller gets
        // the deadline promptly while the losing task is cancelled and any
        // resource it acquires late is discarded by the supplied cleanup.
        let gate = StreamingTimeoutResultGate<Value>()
        // The operation waits at the start gate until the handler below is
        // installed. Started before it, the operation ran while the caller's
        // cancellation had no way to reach it, so an interceptor chain could
        // run its next callback after the caller had cancelled. A cancellation
        // that lands first now stops the operation at the gate.
        let startGate = TaskStartGate()
        let operationTask = Task {
            guard await startGate.wait() else {
                _ = await gate.resolve(.failure(CancellationError()))
                return
            }
            do {
                let value = try await operation()
                if clock.monotonicNow() >= selected.instant {
                    _ = await gate.resolve(.failure(selected.phase.error))
                    await onDiscarded(value)
                } else if !(await gate.resolve(.success(value))) {
                    await onDiscarded(value)
                }
            } catch {
                let resolvedError =
                    clock.monotonicNow() >= selected.instant
                    ? selected.phase.error
                    : error
                _ = await gate.resolve(.failure(resolvedError))
            }
        }
        let timeoutTask = Task {
            while true {
                let remaining = selected.instant - clock.monotonicNow()
                guard remaining > .zero else { break }
                do {
                    try await clock.sleep(for: remaining)
                } catch {
                    return
                }
            }
            _ = await gate.resolve(.failure(selected.phase.error))
        }
        let result = await withTaskCancellationHandler {
            startGate.open()
            return await gate.wait()
        } onCancel: {
            operationTask.cancel()
            timeoutTask.cancel()
            Task {
                _ = await gate.resolve(.failure(CancellationError()))
            }
        }
        operationTask.cancel()
        timeoutTask.cancel()
        return try result.get()
    }

    private func boundedNetworkChangeTimeout(
        configuredTimeout: TimeInterval?,
        totalBudget: Duration?,
        logicalStart: Duration,
        clock: any InnoNetworkClock
    ) throws -> TimeInterval? {
        guard let totalBudget else { return configuredTimeout }
        let remaining = logicalStart + totalBudget - clock.monotonicNow()
        guard remaining > .zero else { throw StreamingTimeoutPhase.total.error }
        let remainingSeconds = remaining.timeInterval
        return configuredTimeout.map { min(max(0, $0), remainingSeconds) } ?? remainingSeconds
    }

    private static func streamFrameTooLargeError(
        byteCount: Int,
        maxBytes: Int,
        networkResponse: Response,
        fallbackResponse: HTTPURLResponse
    ) -> NetworkError {
        NetworkError.decoding(
            stage: .streamFrame,
            underlying: SendableUnderlyingError(
                domain: NetworkError.errorDomain,
                code: NetworkErrorCode.streamFrameTooLarge.rawValue,
                message:
                    "Streaming line exceeded \(maxBytes) bytes (saw \(byteCount))."
            ),
            response: Response(
                statusCode: networkResponse.statusCode,
                data: Data(),
                request: networkResponse.request,
                response: networkResponse.response ?? fallbackResponse,
                kind: .headersOnly
            )
        )
    }

    private static func makeURLRequest<T: StreamingAPIDefinition>(
        for request: T,
        configuration: NetworkConfiguration,
        lastSeenEventID: String?,
        resumeHeader: String?,
        isResuming: Bool
    ) throws -> URLRequest {
        let url = try EndpointPathBuilder.makeURL(
            baseURL: configuration.baseURL,
            endpointPath: request.path,
            allowsInsecureHTTP: configuration.allowsInsecureHTTP
        )
        var urlRequest = URLRequest(url: url)
        try RequestBuilder.assign(request.method, to: &urlRequest)
        urlRequest.headers = request.headers
        urlRequest.cachePolicy = configuration.cachePolicy
        urlRequest.timeoutInterval = configuration.timeout
        urlRequest.networkServiceType = configuration.requestPriority.networkServiceType
        urlRequest.allowsCellularAccess = configuration.allowsCellularAccess
        urlRequest.allowsExpensiveNetworkAccess = configuration.allowsExpensiveNetworkAccess
        urlRequest.allowsConstrainedNetworkAccess = configuration.allowsConstrainedNetworkAccess
        if isResuming, let resumeHeader {
            // Also removes a caller's initial header after an explicit reset.
            let value = lastSeenEventID.flatMap { Self.isValidLastEventIDHeaderValue($0) ? $0 : nil }
            urlRequest.setValue(value, forHTTPHeaderField: resumeHeader)
        }
        return urlRequest
    }

    private static func isValidLastEventIDCursor(_ value: String) -> Bool {
        value.utf8.count <= 4096
            && value.unicodeScalars.allSatisfy { scalar in
                (0x20...0x7E).contains(scalar.value)
            }
    }

    private static func isValidLastEventIDHeaderValue(_ value: String) -> Bool {
        guard value.isEmpty == false else { return false }
        return isValidLastEventIDCursor(value)
    }

    private func applyRequestInterceptors(
        _ urlRequest: URLRequest,
        sessionInterceptors: [RequestInterceptor],
        endpointInterceptors: [RequestInterceptor],
        sessionSigners: [RequestSigner],
        endpointSigners: [RequestSigner],
        sessionAuthentication: SessionAuthentication,
        refreshCoordinator: RefreshTokenCoordinator?,
        recoveringFromGeneration: UInt64?
    ) async throws -> (request: URLRequest, refreshGeneration: UInt64?) {
        var current = urlRequest
        var refreshGeneration: UInt64?
        for interceptor in sessionInterceptors {
            try Task.checkCancellation()
            current = try await interceptor.adapt(current)
            try Task.checkCancellation()
        }
        for interceptor in endpointInterceptors {
            try Task.checkCancellation()
            current = try await interceptor.adapt(current)
            try Task.checkCancellation()
        }
        try Task.checkCancellation()
        switch sessionAuthentication {
        case .anonymous:
            break
        case .optional:
            if let refreshCoordinator {
                let application = try await Self.applySessionToken(
                    refreshCoordinator,
                    to: current,
                    isRequired: false,
                    recoveringFromGeneration: recoveringFromGeneration
                )
                current = application.request
                refreshGeneration = application.generation
                try Task.checkCancellation()
            }
        case .required:
            guard let refreshCoordinator else {
                throw NetworkError.configuration(
                    reason: .invalidRequest(
                        "Session-auth-required endpoints require NetworkConfiguration.refreshTokenPolicy."
                    )
                )
            }
            let application = try await Self.applySessionToken(
                refreshCoordinator,
                to: current,
                isRequired: true,
                recoveringFromGeneration: recoveringFromGeneration
            )
            current = application.request
            refreshGeneration = application.generation
            try Task.checkCancellation()
        }
        guard !sessionSigners.isEmpty || !endpointSigners.isEmpty else {
            return (current, refreshGeneration)
        }
        current = current.preparingForSignedTransport()
        let body = try BodySource.inline.signingBody(for: current)
        for signer in sessionSigners {
            try Task.checkCancellation()
            let headers = try await signer.signatureHeaders(for: current, body: body)
            try Task.checkCancellation()
            Self.apply(headers: headers, to: &current)
        }
        for signer in endpointSigners {
            try Task.checkCancellation()
            let headers = try await signer.signatureHeaders(for: current, body: body)
            try Task.checkCancellation()
            Self.apply(headers: headers, to: &current)
        }
        try Task.checkCancellation()
        return (current, refreshGeneration)
    }

    /// Applies the session token for one handshake attempt.
    ///
    /// A first attempt sends the current token. An attempt that replays a
    /// rejected handshake asks the refresh coordinator to recover from the
    /// generation the rejected token belonged to, so it joins or starts
    /// exactly one refresh and sends the refreshed token. A refresh that
    /// fails is reported as an authentication failure, which the retry
    /// policy never replays.
    private static func applySessionToken(
        _ refreshCoordinator: RefreshTokenCoordinator,
        to request: URLRequest,
        isRequired: Bool,
        recoveringFromGeneration: UInt64?
    ) async throws -> RefreshTokenApplication {
        if let recoveringFromGeneration {
            do {
                return try await refreshCoordinator.recoverAfterAuthenticationFailure(
                    request: request,
                    observedGeneration: recoveringFromGeneration
                )
            } catch {
                throw NetworkError.sessionRefreshFailed(error)
            }
        }
        if isRequired {
            return try await refreshCoordinator.applyRequiredTokenWithGeneration(to: request)
        }
        return try await refreshCoordinator.applyCurrentTokenWithGeneration(to: request)
    }

    private static func apply(headers: HTTPHeaders, to request: inout URLRequest) {
        for header in headers {
            request.setValue(header.value, forHTTPHeaderField: header.name)
        }
    }

    private static func mapTransportError(
        _ error: Error,
        startedAt: Date?
    ) -> NetworkError {
        guard let startedAt else { return NetworkError.mapTransportError(error) }
        return NetworkError.mapTransportError(
            error,
            startedAt: startedAt,
            endedAt: Date(),
            resourceTimeoutInterval: nil
        )
    }

    private static func isExplicitStreamingDeadline(_ error: Error) -> Bool {
        guard case .timeout(_, let underlying) = error as? NetworkError else { return false }
        return underlying?.domain == NetworkError.errorDomain
            && underlying?.code == NetworkErrorCode.streamingPhaseTimeout.rawValue
    }
}

private struct BoundedStreamLine {
    let line: String
    let byteCount: Int
}

private struct StreamingHandshakeRetryState {
    var retryIndex = 0
    var totalRetries = 0
    var snapshot: NetworkSnapshot?
}

private enum StreamingAttemptResult {
    case completed(Response, Int)
    case transportFailure(Error, Date?, Response)
}

private struct StreamingAttemptFailure: Error {
    enum Phase {
        /// Failed before transport while adapting, authenticating, or signing
        /// the request. Nothing was sent, so the retry policy may replay it
        /// like a failed handshake, but it is never a handshake `401` to
        /// replay through the refresh coordinator.
        case preparation
        case handshake
        case body
        case terminalDeadline
    }

    let error: Error
    let startedAt: Date?
    let phase: Phase
    let request: URLRequest?
    /// Refresh generation of the session token the failed attempt sent, when
    /// one was applied. A handshake `401` replays through the refresh
    /// coordinator from this generation. For a preparation failure, it is
    /// the generation the attempt was recovering from, so a retry recovers
    /// again instead of sending the rejected token.
    let refreshGeneration: UInt64?

    init(
        error: Error,
        startedAt: Date?,
        phase: Phase,
        request: URLRequest?,
        refreshGeneration: UInt64? = nil
    ) {
        self.error = error
        self.startedAt = startedAt
        self.phase = phase
        self.request = request
        self.refreshGeneration = refreshGeneration
    }

    init(error: Error, startedAt: Date?) {
        self.init(error: error, startedAt: startedAt, phase: .body, request: nil)
    }
}

private struct StreamingLineTooLargeError: Error {
    let byteCount: Int
}
