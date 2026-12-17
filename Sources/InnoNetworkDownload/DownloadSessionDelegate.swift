import Foundation
import InnoNetwork
import os

package final class DownloadSessionDelegate: NSObject, URLSessionDownloadDelegate {
    private let callbacks: DownloadSessionDelegateCallbacks
    private let backgroundCompletionStore: BackgroundCompletionStore
    private let completionStager: DownloadCompletionStager
    package let completionAdmissionGate: DownloadCompletionAdmissionGate
    private let allowsInsecureHTTP: Bool
    private let acceptableStatusCodes: Set<Int>
    private let rejectedRedirectTaskIdentifiers = OSAllocatedUnfairLock<Set<Int>>(initialState: [])

    package init(
        callbacks: DownloadSessionDelegateCallbacks,
        backgroundCompletionStore: BackgroundCompletionStore,
        completionStager: DownloadCompletionStager = DownloadCompletionStager(),
        completionAdmissionGate: DownloadCompletionAdmissionGate = DownloadCompletionAdmissionGate(),
        allowsInsecureHTTP: Bool = false,
        acceptableStatusCodes: Set<Int> = DownloadHTTPStatusFailure.defaultAcceptableStatusCodes
    ) {
        self.callbacks = callbacks
        self.backgroundCompletionStore = backgroundCompletionStore
        self.completionStager = completionStager
        self.completionAdmissionGate = completionAdmissionGate
        self.allowsInsecureHTTP = allowsInsecureHTTP
        self.acceptableStatusCodes = acceptableStatusCodes
        super.init()
    }

    package func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let originalRequest =
            task.originalRequest.flatMap { $0.url == nil ? nil : $0 }
            ?? task.currentRequest.flatMap { $0.url == nil ? nil : $0 }
        guard let originalRequest else {
            rejectRedirect(
                task: task,
                targetRequest: newRequest,
                reason: "The download task did not retain its original request.",
                completionHandler: completionHandler
            )
            return
        }
        guard
            let admittedByPolicy = DefaultRedirectPolicy().redirect(
                request: newRequest,
                response: response,
                originalRequest: originalRequest
            )
        else {
            rejectRedirect(
                task: task,
                targetRequest: newRequest,
                reason: "The default redirect policy rejected this redirect.",
                completionHandler: completionHandler
            )
            return
        }

        do {
            try NetworkURLAdmission.validate(
                admittedByPolicy,
                policy: .http(allowsInsecure: allowsInsecureHTTP)
            )
            completionHandler(admittedByPolicy)
        } catch {
            rejectRedirect(
                task: task,
                targetRequest: admittedByPolicy,
                reason: "The redirect target failed network URL admission.",
                completionHandler: completionHandler
            )
        }
    }

    package func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        callbacks.handleProgress(
            taskIdentifier: downloadTask.taskIdentifier,
            bytesWritten: bytesWritten,
            totalBytesWritten: totalBytesWritten,
            totalBytesExpectedToWrite: totalBytesExpectedToWrite
        )
    }

    package func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        handleFinishedDownload(downloadTask, location: location)
    }

    /// Whether `statusCode` shows that the resume point `downloadTask`
    /// continued from is stale rather than that the server is failing.
    ///
    /// Only an attempt rebuilt from resume data asks for a range: a download
    /// takes no request headers, so a `Range` header is Foundation's own. Such
    /// an attempt is stale when the server rejects its range (`416`), or when
    /// it continued at a redirect target, which keeps the source as its
    /// original request, and the target refuses it with anything but a busy
    /// status. A target taken from resume data can stop answering while the
    /// transfer waits, as a signed URL that expires does. A busy target
    /// (`408`, `429`, or a transient `5xx`) is retried under the ordinary
    /// rules instead.
    private static func isStaleResume(statusCode: Int, downloadTask: any DownloadURLTask) -> Bool {
        guard let currentRequest = downloadTask.currentRequest,
            currentRequest.value(forHTTPHeaderField: "Range") != nil
        else {
            return false
        }
        if statusCode == 416 {
            return true
        }
        guard let currentURL = currentRequest.url,
            let originalURL = downloadTask.originalRequest?.url,
            currentURL != originalURL
        else {
            return false
        }
        return !DownloadHTTPStatusFailure.reportsBusyServer(statusCode: statusCode)
    }

    /// Transport-independent body of `didFinishDownloadingTo`. Foreground
    /// attempts and background-session attempts redelivered after a relaunch
    /// both arrive here, so admission decisions made in this method apply to
    /// restored tasks as well. Package tests drive it with a stub task.
    package func handleFinishedDownload(
        _ downloadTask: any DownloadURLTask,
        location: URL
    ) {
        guard !isRejectedRedirectTask(downloadTask.taskIdentifier) else {
            return
        }
        if let statusCode = (downloadTask.response as? HTTPURLResponse)?.statusCode,
            !admitsStatusCode(statusCode, for: downloadTask)
        {
            // A download task does not fail on 4xx/5xx: Foundation hands over
            // the error body as if it were the requested file. Never stage
            // it. Foundation removes its temporary file once this callback
            // returns; a non-HTTP response keeps the unvalidated behavior.
            callbacks.handleCompletion(
                taskIdentifier: downloadTask.taskIdentifier,
                taskDescription: downloadTask.taskDescription,
                originalRequestURL: downloadTask.originalRequest?.url,
                currentRequestURL: downloadTask.currentRequest?.url,
                location: nil,
                error: DownloadHTTPStatusFailure.make(
                    statusCode: statusCode,
                    url: downloadTask.currentRequest?.url,
                    staleResume: Self.isStaleResume(statusCode: statusCode, downloadTask: downloadTask)
                )
            )
            return
        }
        let taskDescription = downloadTask.taskDescription ?? ""
        guard !taskDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            callbacks.handleCompletion(
                taskIdentifier: downloadTask.taskIdentifier,
                taskDescription: downloadTask.taskDescription,
                originalRequestURL: downloadTask.originalRequest?.url,
                currentRequestURL: downloadTask.currentRequest?.url,
                location: nil,
                error: SendableUnderlyingError(
                    DownloadCompletionStagingError.invalidTaskID
                )
            )
            return
        }
        guard
            completionAdmissionGate.beginStaging(
                taskID: taskDescription,
                taskIdentifier: downloadTask.taskIdentifier
            )
        else {
            return
        }
        do {
            let originalRequestURL = downloadTask.originalRequest?.url
            let currentRequestURL = downloadTask.currentRequest?.url
            let stagedCompletion = try completionStager.stage(
                location,
                taskID: taskDescription,
                originalRequestURL: originalRequestURL,
                currentRequestURL: currentRequestURL
            )
            completionAdmissionGate.finishStaging(
                taskID: taskDescription,
                taskIdentifier: downloadTask.taskIdentifier,
                journaled: true
            )
            callbacks.handleCompletion(
                taskIdentifier: downloadTask.taskIdentifier,
                taskDescription: downloadTask.taskDescription,
                originalRequestURL: originalRequestURL,
                currentRequestURL: currentRequestURL,
                payload: .journaled(stagedCompletion),
                error: nil
            )
        } catch {
            completionAdmissionGate.finishStaging(
                taskID: taskDescription,
                taskIdentifier: downloadTask.taskIdentifier,
                journaled: false
            )
            callbacks.handleCompletion(
                taskIdentifier: downloadTask.taskIdentifier,
                taskDescription: downloadTask.taskDescription,
                originalRequestURL: downloadTask.originalRequest?.url,
                currentRequestURL: downloadTask.currentRequest?.url,
                location: nil,
                error: SendableUnderlyingError(error)
            )
        }
    }

    package func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        handleCompletedAttempt(
            taskIdentifier: task.taskIdentifier,
            taskDescription: task.taskDescription,
            originalRequestURL: task.originalRequest?.url,
            currentRequestURL: task.currentRequest?.url,
            error: error
        )
    }

    /// Transport-independent body of `didCompleteWithError`. Package tests
    /// drive it with the values a stub attempt would report.
    package func handleCompletedAttempt(
        taskIdentifier: Int,
        taskDescription: String?,
        originalRequestURL: URL?,
        currentRequestURL: URL?,
        error: Error?
    ) {
        if rejectedRedirectTaskIdentifiers.withLock({ $0.remove(taskIdentifier) != nil }) {
            return
        }
        if let error = error {
            callbacks.handleCompletion(
                taskIdentifier: taskIdentifier,
                taskDescription: taskDescription,
                originalRequestURL: originalRequestURL,
                currentRequestURL: currentRequestURL,
                payload: nil,
                error: SendableUnderlyingError(error),
                // `SendableUnderlyingError` is a value projection of the
                // NSError and drops its userInfo, so the resume blob has to
                // be lifted out here, before the error is wrapped.
                resumeData: DownloadAttemptResumeData.extract(from: error)
            )
        }
    }

    package func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        callbacks.handleBackgroundEventsFinished(
            completion: backgroundCompletionStore.take()
        )
    }

    package func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        callbacks.handleInvalidation(error.map(SendableUnderlyingError.init))
    }

    private func rejectRedirect(
        task: URLSessionTask,
        targetRequest: URLRequest,
        reason: String,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let shouldReport = rejectedRedirectTaskIdentifiers.withLock { identifiers in
            identifiers.insert(task.taskIdentifier).inserted
        }
        if shouldReport {
            callbacks.handleCompletion(
                taskIdentifier: task.taskIdentifier,
                taskDescription: task.taskDescription,
                originalRequestURL: task.originalRequest?.url,
                currentRequestURL: targetRequest.url,
                location: nil,
                error: DownloadRedirectAdmissionFailure.make(
                    targetURL: targetRequest.url,
                    reason: reason
                )
            )
        }
        completionHandler(nil)
        task.cancel()
    }

    private func isRejectedRedirectTask(_ taskIdentifier: Int) -> Bool {
        rejectedRedirectTaskIdentifiers.withLock { $0.contains(taskIdentifier) }
    }

    /// The configured set governs every status except a `206 Partial
    /// Content` that answers the byte range a resumed attempt asked for.
    /// Automatic retries resume from resume data, so a set without `206`
    /// would otherwise turn each resumed transfer into a terminal failure.
    private func admitsStatusCode(_ statusCode: Int, for downloadTask: any DownloadURLTask) -> Bool {
        if acceptableStatusCodes.contains(statusCode) { return true }
        guard statusCode == 206 else { return false }
        return downloadTask.currentRequest?.value(forHTTPHeaderField: "Range") != nil
            || downloadTask.originalRequest?.value(forHTTPHeaderField: "Range") != nil
    }
}


package enum DownloadRedirectAdmissionFailure {
    package static let domain = "InnoNetworkDownload.RedirectAdmission"
    package static let code = 1

    package static func make(targetURL: URL?, reason: String) -> SendableUnderlyingError {
        let target = NetworkError.diagnosticURLString(for: targetURL)
        return SendableUnderlyingError(
            domain: domain,
            code: code,
            message: "Rejected redirect target \(target): \(reason)"
        )
    }

    package static func invalidURLDescription(from error: SendableUnderlyingError) -> String? {
        guard error.domain == domain, error.code == code else { return nil }
        return error.message
    }
}


/// Resume data Foundation attaches to a failed download attempt.
package enum DownloadAttemptResumeData {
    /// Returns the blob stored under `NSURLSessionDownloadTaskResumeData`,
    /// or `nil` when the failure carries none (the server does not support
    /// range requests, nothing was received yet, the status was rejected).
    package static func extract(from error: Error) -> Data? {
        let userInfo = (error as NSError).userInfo
        guard let resumeData = userInfo[NSURLSessionDownloadTaskResumeData] as? Data,
            !resumeData.isEmpty
        else {
            return nil
        }
        return resumeData
    }

    /// Whether `resumeData` is safe to hand to
    /// `URLSession.downloadTask(withResumeData:)`.
    ///
    /// Foundation's blob is a property list whose root is a dictionary. It
    /// tolerates a malformed dictionary by returning a task without a URL,
    /// which resumed-task admission rejects, but raises an Objective-C
    /// exception for any other property-list root. A blob read back from
    /// persistence is untrusted, so reject that shape before Foundation
    /// sees it and let the caller restart from the source URL instead.
    package static func isStructurallyUsable(_ resumeData: Data) -> Bool {
        guard !resumeData.isEmpty,
            let propertyList = try? PropertyListSerialization.propertyList(
                from: resumeData,
                options: [],
                format: nil
            )
        else {
            return false
        }
        return propertyList is [String: Any]
    }

    /// Whether a task Foundation rebuilt from opaque resume data still
    /// belongs to the admitted logical source. Shared by `resume(_:)` and the
    /// automatic retry so both apply one admission rule.
    ///
    /// The rebuilt task's original request must be the source. Its current
    /// request is the source too, unless the transfer followed a redirect:
    /// Foundation then restores the redirect target, with the range it asks
    /// for, as the current request. A target is admitted only where a live
    /// redirect from the source could have led under the policy the session
    /// applies, and only when that policy would not have had to strip
    /// anything from it; anything else restarts from the source.
    package static func admits(
        _ urlTask: any DownloadURLTask,
        expectedURL: URL,
        allowsInsecureHTTP: Bool
    ) -> Bool {
        guard
            let originalURL = urlTask.originalRequest?.url,
            let currentRequest = urlTask.currentRequest,
            let currentURL = currentRequest.url,
            originalURL == expectedURL,
            admitsURL(expectedURL, allowsInsecureHTTP: allowsInsecureHTTP)
        else {
            return false
        }
        guard currentURL != expectedURL else { return true }
        return admitsRedirectTarget(currentRequest, from: expectedURL, allowsInsecureHTTP: allowsInsecureHTTP)
    }

    /// Replays the live redirect decision for `target`. The source request is
    /// rebuilt bare, as the manager creates every download from a URL alone.
    /// The target keeps the headers Foundation restored with it — `Range`,
    /// `If-Range`, and its default `Accept` fields — which the policy never
    /// strips, so only a credential the live redirect would have removed
    /// makes the two differ.
    private static func admitsRedirectTarget(
        _ target: URLRequest,
        from sourceURL: URL,
        allowsInsecureHTTP: Bool
    ) -> Bool {
        guard let targetURL = target.url,
            let redirect = HTTPURLResponse(
                url: sourceURL,
                statusCode: 302,
                httpVersion: nil,
                headerFields: ["Location": targetURL.absoluteString]
            ),
            let admitted = DefaultRedirectPolicy().redirect(
                request: target,
                response: redirect,
                originalRequest: URLRequest(url: sourceURL)
            ),
            (admitted.allHTTPHeaderFields ?? [:]) == (target.allHTTPHeaderFields ?? [:])
        else {
            return false
        }
        return admitsURL(targetURL, allowsInsecureHTTP: allowsInsecureHTTP)
    }

    private static func admitsURL(_ url: URL, allowsInsecureHTTP: Bool) -> Bool {
        do {
            try NetworkURLAdmission.validate(url, policy: .http(allowsInsecure: allowsInsecureHTTP))
            return true
        } catch {
            return false
        }
    }
}


/// Typed failure for a finished attempt whose HTTP status is outside the
/// configured acceptable set. `code` is the HTTP status code itself, so the
/// classification survives the value projection carried by
/// ``DownloadError/networkError(_:)``.
package enum DownloadHTTPStatusFailure {
    package static let domain = "InnoNetworkDownload.HTTPStatus"
    /// Domain of a status that refused a resumed attempt because its resume
    /// point is stale: the server rejected the range (`416`), or the redirect
    /// target the resumed attempt reached refused it, as an expired signed
    /// URL does. Neither says anything about the server, so the task restarts
    /// from the source at once, without resume data and without spending
    /// retry budget. The restarted attempt sends no range, so it cannot be
    /// stale in turn.
    package static let staleResumeDomain = "InnoNetworkDownload.HTTPStatus.StaleResume"
    /// Successful responses, including the 206 a resumed transfer returns.
    package static let defaultAcceptableStatusCodes = Set(200..<300)

    package static func make(
        statusCode: Int,
        url: URL?,
        staleResume: Bool = false
    ) -> SendableUnderlyingError {
        let target = NetworkError.diagnosticURLString(for: url)
        return SendableUnderlyingError(
            domain: staleResume ? staleResumeDomain : domain,
            code: statusCode,
            message: "Download from \(target) finished with unacceptable HTTP status \(statusCode)."
        )
    }

    package static func statusCode(from error: SendableUnderlyingError) -> Int? {
        guard error.domain == domain || error.domain == staleResumeDomain else { return nil }
        return error.code
    }

    /// Whether `error` refused a resumed attempt whose resume point is stale.
    package static func isStaleResume(_ error: SendableUnderlyingError) -> Bool {
        error.domain == staleResumeDomain
    }

    /// The status of a failure no other attempt can clear, or `nil`.
    package static func terminalStatusCode(from error: SendableUnderlyingError) -> Int? {
        guard error.domain == domain, !isRetryable(statusCode: error.code) else { return nil }
        return error.code
    }

    /// Statuses another attempt can clear. Every other unacceptable status
    /// is deterministic for the same request and fails the task at once.
    ///
    /// - `408`, `429`, and `5xx` except `501`, `505`, `506`, `508`, `510`
    ///   and `511`: request timeout, throttling, and server-side failures,
    ///   by the same rule the core request retry applies.
    /// - `416`: only a range request can be answered this way, and only an
    ///   attempt rebuilt from resume data sends one. Such a refusal arrives
    ///   in ``staleResumeDomain`` and restarts at once; a `416` to a request
    ///   without a range is retried like a busy status, from the source URL.
    package static func isRetryable(statusCode: Int) -> Bool {
        statusCode == 416 || reportsBusyServer(statusCode: statusCode)
    }

    /// Statuses that report a busy or failing server: `408`, `429`, and a
    /// `5xx` that another attempt can clear. A permanent server failure such
    /// as `501 Not Implemented` is reproduced by every attempt.
    package static func reportsBusyServer(statusCode: Int) -> Bool {
        NetworkError.isTransientStatusCode(statusCode)
    }
}


package final class DownloadSessionDelegateCallbacks: Sendable {
    package typealias ProgressHandler = @Sendable (Int, Int64, Int64, Int64) -> Void
    /// The trailing `Data?` is the resume data Foundation attached to a
    /// failed attempt, when it produced any.
    package typealias CompletionHandler =
        @Sendable (Int, String?, URL?, URL?, DownloadCompletionPayload?, SendableUnderlyingError?, Data?) -> Void
    package typealias BackgroundEventsFinishedHandler =
        @Sendable ((@Sendable () -> Void)?) -> Void
    package typealias InvalidationHandler = @Sendable (SendableUnderlyingError?) -> Void

    private enum PendingLifecycleEvent {
        case completion(Int, String?, URL?, URL?, DownloadCompletionPayload?, SendableUnderlyingError?, Data?)
        case backgroundEventsFinished((@Sendable () -> Void)?)
    }

    private struct Handlers {
        var progress: ProgressHandler?
        var completion: CompletionHandler?
        var backgroundEventsFinished: BackgroundEventsFinishedHandler?
        var invalidation: InvalidationHandler?
        var isDrainingPendingLifecycleEvents = false
        var pendingLifecycleEvents: [PendingLifecycleEvent] = []
    }

    private let handlersLock = OSAllocatedUnfairLock<Handlers>(initialState: .init())

    package init() {}

    package func setHandlers(
        onProgress: @escaping ProgressHandler,
        onCompletion: @escaping CompletionHandler,
        onBackgroundEventsFinished: @escaping BackgroundEventsFinishedHandler = { _ in }
    ) {
        var pending = handlersLock.withLock { state -> [PendingLifecycleEvent] in
            state.progress = onProgress
            state.completion = onCompletion
            state.backgroundEventsFinished = onBackgroundEventsFinished
            state.isDrainingPendingLifecycleEvents = true
            let pending = state.pendingLifecycleEvents
            state.pendingLifecycleEvents.removeAll(keepingCapacity: true)
            return pending
        }

        // Preserve delegate order across the installation boundary. New
        // completions keep buffering while this loop drains, then switch to
        // direct delivery only after every earlier completion was delivered.
        while true {
            for event in pending {
                switch event {
                case .completion(
                    let taskIdentifier,
                    let taskDescription,
                    let originalRequestURL,
                    let currentRequestURL,
                    let payload,
                    let error,
                    let resumeData
                ):
                    onCompletion(
                        taskIdentifier,
                        taskDescription,
                        originalRequestURL,
                        currentRequestURL,
                        payload,
                        error,
                        resumeData
                    )
                case .backgroundEventsFinished(let completion):
                    onBackgroundEventsFinished(completion)
                }
            }
            pending = handlersLock.withLock { state in
                guard !state.pendingLifecycleEvents.isEmpty else {
                    state.isDrainingPendingLifecycleEvents = false
                    return []
                }
                let next = state.pendingLifecycleEvents
                state.pendingLifecycleEvents.removeAll(keepingCapacity: true)
                return next
            }
            if pending.isEmpty { break }
        }
    }

    deinit {
        let pending = handlersLock.withLock {
            state -> ([DownloadCompletionPayload], [@Sendable () -> Void]) in
            let payloads = state.pendingLifecycleEvents.compactMap {
                event -> DownloadCompletionPayload? in
                guard case .completion(_, _, _, _, let payload, _, _) = event else { return nil }
                return payload
            }
            let completions = state.pendingLifecycleEvents.compactMap {
                event -> (@Sendable () -> Void)? in
                guard case .backgroundEventsFinished(let completion) = event else { return nil }
                return completion
            }
            state.pendingLifecycleEvents.removeAll()
            return (payloads, completions)
        }
        for payload in pending.0 {
            Self.cleanup(payload)
        }
        for completion in pending.1 {
            Task { @MainActor in
                completion()
            }
        }
    }

    package func setInvalidationHandler(_ callback: @escaping InvalidationHandler) {
        handlersLock.withLock {
            $0.invalidation = callback
        }
    }

    package func handleProgress(
        taskIdentifier: Int,
        bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        handlersLock.withLock { $0.progress }?(
            taskIdentifier,
            bytesWritten,
            totalBytesWritten,
            totalBytesExpectedToWrite
        )
    }

    package func handleCompletion(
        taskIdentifier: Int,
        taskDescription: String? = nil,
        originalRequestURL: URL? = nil,
        currentRequestURL: URL? = nil,
        payload: DownloadCompletionPayload?,
        error: SendableUnderlyingError?,
        resumeData: Data? = nil
    ) {
        let handler = handlersLock.withLock { state -> CompletionHandler? in
            guard let completion = state.completion, !state.isDrainingPendingLifecycleEvents else {
                state.pendingLifecycleEvents.append(
                    .completion(
                        taskIdentifier,
                        taskDescription,
                        originalRequestURL,
                        currentRequestURL,
                        payload,
                        error,
                        resumeData
                    )
                )
                return nil
            }
            return completion
        }
        handler?(
            taskIdentifier,
            taskDescription,
            originalRequestURL,
            currentRequestURL,
            payload,
            error,
            resumeData
        )
    }

    /// Package-test compatibility path. Production URLSession delegate
    /// completions use the journal-backed payload overload.
    package func handleCompletion(
        taskIdentifier: Int,
        taskDescription: String? = nil,
        originalRequestURL: URL? = nil,
        currentRequestURL: URL? = nil,
        location: URL?,
        error: SendableUnderlyingError?,
        resumeData: Data? = nil
    ) {
        handleCompletion(
            taskIdentifier: taskIdentifier,
            taskDescription: taskDescription,
            originalRequestURL: originalRequestURL,
            currentRequestURL: currentRequestURL,
            payload: location.map(DownloadCompletionPayload.legacy),
            error: error,
            resumeData: resumeData
        )
    }

    private static func cleanup(_ payload: DownloadCompletionPayload) {
        switch payload {
        case .journaled:
            // A synchronous delegate already transferred ownership into the
            // deterministic journal. Manager restoration, not callback-holder
            // deinitialization, decides whether to commit or discard it.
            break
        case .legacy(let location):
            DownloadCompletionStager.removeIfPresent(location)
        }
    }

    package func handleBackgroundEventsFinished(
        completion: (@Sendable () -> Void)? = nil
    ) {
        let handler = handlersLock.withLock { state -> BackgroundEventsFinishedHandler? in
            guard let handler = state.backgroundEventsFinished,
                !state.isDrainingPendingLifecycleEvents
            else {
                state.pendingLifecycleEvents.append(
                    .backgroundEventsFinished(completion)
                )
                return nil
            }
            return handler
        }
        handler?(completion)
    }

    package func handleInvalidation(_ error: SendableUnderlyingError?) {
        handlersLock.withLock { $0.invalidation }?(error)
    }
}


package final class BackgroundCompletionStore: Sendable {
    private struct State {
        var completions: [@Sendable () -> Void] = []
        var isClosed = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    package init() {}

    /// Registers the UIKit completion handler synchronously with the public
    /// nonisolated entry point. A `didFinishEvents` observed without a handler
    /// is intentionally not latched into a later, unrelated background batch.
    ///
    /// Returns `false` without storing the handler once ``close()`` has run:
    /// the session is invalidated and will never claim it, so the caller
    /// must call it.
    package func set(_ newCompletion: @escaping @Sendable () -> Void) -> Bool {
        state.withLock { state in
            guard !state.isClosed else { return false }
            state.completions.append(newCompletion)
            return true
        }
    }

    package func take() -> (@Sendable () -> Void)? {
        state.withLock { state in
            guard !state.completions.isEmpty else { return nil }
            return state.completions.removeFirst()
        }
    }

    /// Refuses later handlers and returns every stored one that no
    /// `urlSessionDidFinishEvents` claimed. Shutdown calls this once the
    /// session is invalidated, because Foundation reports no more events.
    package func close() -> [@Sendable () -> Void] {
        state.withLock { state in
            state.isClosed = true
            let unclaimed = state.completions
            state.completions.removeAll()
            return unclaimed
        }
    }
}
