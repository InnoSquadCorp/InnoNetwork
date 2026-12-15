import Foundation
import InnoNetwork

/// Groups connection limits, transfer timeouts, and network access policy for
/// ``DownloadConfiguration/advanced(sessionIdentifier:transfer:retry:observability:persistence:)``.
public struct DownloadTransferPack: Sendable {
    private let maxConnectionsPerHost: Int
    private let timeoutForRequest: TimeInterval
    private let timeoutForResource: TimeInterval
    private let taskInactivityTimeout: Duration?
    private let allowsCellularAccess: Bool
    private let allowsInsecureHTTP: Bool
    private let acceptableStatusCodes: Set<Int>

    /// Creates a transfer pack.
    ///
    /// - Parameters:
    ///   - maxConnectionsPerHost: Maximum simultaneous connections the session
    ///     opens to one host.
    ///   - timeoutForRequest: Seconds a transfer may wait for more data before
    ///     the request times out.
    ///   - timeoutForResource: Seconds the whole transfer may take. Defaults
    ///     to 24 hours.
    ///   - taskInactivityTimeout: Per-task watchdog that cancels a transfer
    ///     reporting no progress for this long; the task ends `.cancelled`.
    ///     The time by which a suspension of the app delays the watchdog's
    ///     next check does not count, since a background session reports no
    ///     progress to a suspended app; up to half the timeout of a
    ///     suspension can still count. Values below 100
    ///     milliseconds are raised to that floor; `nil` disables the
    ///     watchdog.
    ///   - allowsCellularAccess: Whether transfers may use cellular
    ///     connectivity. Defaults to `false`; opt in when the product accepts
    ///     the cellular transfer cost.
    ///   - allowsInsecureHTTP: Whether plain `http` download sources are
    ///     accepted. Defaults to `false`.
    ///   - acceptableStatusCodes: HTTP status codes that count as a
    ///     successfully finished transfer. Defaults to `200..<300`. The set
    ///     can narrow that range but must be a non-empty subset of
    ///     `200...299`: ``DownloadManager/init(configuration:)`` throws
    ///     `NetworkError.configuration(reason: .invalidRequest(_:))`
    ///     otherwise, because the body of any other status is an error page,
    ///     a redirect, or empty, never the file. The
    ///     `206 Partial Content` that answers a resumed download's range
    ///     request is accepted even when the set omits it. A
    ///     response with any other status is never saved to the destination:
    ///     `408`, `416`, `429`, and `500...599` except `501`, `505`, `506`,
    ///     `508`, `510`, and `511` are retried under the retry pack's budget.
    ///     A resumed transfer whose range the server rejects
    ///     with `416`, or whose redirect target refuses it, restarts from the
    ///     source URL at once without spending that budget. Every other status
    ///     fails the task immediately with
    ///     ``DownloadError/unacceptableStatusCode(_:)``. A retried status that
    ///     outlasts the budget fails with
    ///     ``DownloadError/maxRetriesExceeded(lastError:)``; read the status
    ///     from ``DownloadError/httpStatusCode`` in both cases. Responses that
    ///     are not HTTP are not validated.
    public init(
        maxConnectionsPerHost: Int = 6,
        timeoutForRequest: TimeInterval = 60,
        timeoutForResource: TimeInterval = 60 * 60 * 24,
        taskInactivityTimeout: Duration? = nil,
        allowsCellularAccess: Bool = false,
        allowsInsecureHTTP: Bool = false,
        acceptableStatusCodes: Set<Int> = Set(200..<300)
    ) {
        self.maxConnectionsPerHost = maxConnectionsPerHost
        self.timeoutForRequest = timeoutForRequest
        self.timeoutForResource = timeoutForResource
        self.taskInactivityTimeout = taskInactivityTimeout
        self.allowsCellularAccess = allowsCellularAccess
        self.allowsInsecureHTTP = allowsInsecureHTTP
        self.acceptableStatusCodes = acceptableStatusCodes
    }

    package func apply(to builder: inout DownloadConfiguration.AdvancedBuilder) {
        builder.maxConnectionsPerHost = maxConnectionsPerHost
        builder.timeoutForRequest = timeoutForRequest
        builder.timeoutForResource = timeoutForResource
        builder.taskInactivityTimeout = taskInactivityTimeout
        builder.allowsCellularAccess = allowsCellularAccess
        builder.allowsInsecureHTTP = allowsInsecureHTTP
        builder.acceptableStatusCodes = acceptableStatusCodes
    }
}

/// Groups retry limits, backoff, and reachability coordination.
///
/// A resumed transfer whose resume point went stale, because the server
/// rejected its range with `416` or its redirect target refused it, restarts
/// from the source URL at once. That restart neither waits for backoff nor
/// spends this budget, so it happens even with `maxRetryCount: 0`.
public struct DownloadRetryPack: Sendable {
    private let maxRetryCount: Int
    private let maxTotalRetries: Int
    private let retryDelay: TimeInterval
    private let exponentialBackoff: Bool
    private let retryJitterRatio: Double
    private let maxRetryDelay: TimeInterval
    private let networkMonitor: (any NetworkMonitoring)?
    private let waitsForNetworkChanges: Bool
    private let networkChangeTimeout: TimeInterval?

    public init(
        maxRetryCount: Int = 5,
        maxTotalRetries: Int = 8,
        retryDelay: TimeInterval = 0.5,
        exponentialBackoff: Bool = false,
        retryJitterRatio: Double = 0.2,
        maxRetryDelay: TimeInterval = 30,
        networkMonitor: (any NetworkMonitoring)? = NetworkMonitor.shared,
        waitsForNetworkChanges: Bool = true,
        networkChangeTimeout: TimeInterval? = 20
    ) {
        self.maxRetryCount = maxRetryCount
        self.maxTotalRetries = maxTotalRetries
        self.retryDelay = retryDelay
        self.exponentialBackoff = exponentialBackoff
        self.retryJitterRatio = retryJitterRatio
        self.maxRetryDelay = maxRetryDelay
        self.networkMonitor = networkMonitor
        self.waitsForNetworkChanges = waitsForNetworkChanges
        self.networkChangeTimeout = networkChangeTimeout
    }

    package func apply(to builder: inout DownloadConfiguration.AdvancedBuilder) {
        builder.maxRetryCount = maxRetryCount
        builder.maxTotalRetries = maxTotalRetries
        builder.retryDelay = retryDelay
        builder.exponentialBackoff = exponentialBackoff
        builder.retryJitterRatio = retryJitterRatio
        builder.maxRetryDelay = maxRetryDelay
        builder.networkMonitor = networkMonitor
        builder.waitsForNetworkChanges = waitsForNetworkChanges
        builder.networkChangeTimeout = networkChangeTimeout
    }
}

/// Groups listener buffering and event-pipeline metrics.
public struct DownloadObservabilityPack: Sendable {
    private let eventDeliveryPolicy: EventDeliveryPolicy
    private let eventMetricsReporter: (any EventPipelineMetricsReporting)?

    public init(
        eventDeliveryPolicy: EventDeliveryPolicy = EventDeliveryPolicy(
            maxBufferedEventsPerPartition: 512,
            maxBufferedEventsPerConsumer: 512,
            overflowPolicy: .dropOldest
        ),
        eventMetricsReporter: (any EventPipelineMetricsReporting)? = nil
    ) {
        self.eventDeliveryPolicy = eventDeliveryPolicy
        self.eventMetricsReporter = eventMetricsReporter
    }

    package func apply(to builder: inout DownloadConfiguration.AdvancedBuilder) {
        builder.eventDeliveryPolicy = eventDeliveryPolicy
        builder.eventMetricsReporter = eventMetricsReporter
    }
}

/// Groups App Group session storage and append-log durability policy.
public struct DownloadPersistencePack: Sendable {
    private let sharedContainerIdentifier: String?
    private let fsyncPolicy: DownloadConfiguration.PersistenceFsyncPolicy
    private let compactionPolicy: DownloadConfiguration.PersistenceCompactionPolicy
    private let baseDirectoryURL: URL?

    public init(
        sharedContainerIdentifier: String? = nil,
        fsyncPolicy: DownloadConfiguration.PersistenceFsyncPolicy = .onCheckpoint,
        compactionPolicy: DownloadConfiguration.PersistenceCompactionPolicy = .default,
        baseDirectoryURL: URL? = nil
    ) {
        self.sharedContainerIdentifier = sharedContainerIdentifier
        self.fsyncPolicy = fsyncPolicy
        self.compactionPolicy = compactionPolicy
        self.baseDirectoryURL = baseDirectoryURL
    }

    package func apply(to builder: inout DownloadConfiguration.AdvancedBuilder) {
        builder.sharedContainerIdentifier = sharedContainerIdentifier
        builder.persistenceFsyncPolicy = fsyncPolicy
        builder.persistenceCompactionPolicy = compactionPolicy
        builder.persistenceBaseDirectoryURL = baseDirectoryURL
    }
}
