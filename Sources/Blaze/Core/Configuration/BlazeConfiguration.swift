import CryptoKit
import Foundation

/// Central network initializer struct conforming to `BlazeClientConfiguring`.
///
/// Only basic transport settings are active by default; advanced capabilities
/// (Brotli, retries, caching, OOM purging, metrics, interceptor logging, User-Agent,
/// HTTP/3, circuit breaker, rate limiting, coalescing) are toggled OFF unless explicitly enabled.
/// JSON decoding defaults to native iOS 17+ `Foundation.JSONDecoder` unless `enableZippyJSON` is enabled.
public struct BlazeConfiguration: BlazeClientConfiguring, Sendable {
    /// Default base URL for API requests. Can be updated dynamically at runtime via `BlazeClient.updateHost` / `updateBaseURL`.
    public var baseURL: URL
    /// Common headers merged into every request without cross-request header mutation.
    public var commonHeaders: BlazeHeaders
    /// Toggles Brotli (`br`) response decompression and `Accept-Encoding: br, gzip, deflate`.
    public var enableBrotliCompression: Bool
    /// Toggles Brotli compression on outbound request payloads (`Content-Encoding: br`).
    public var enableRequestBodyCompression: Bool
    /// Toggles optional `ZippyJSONDecoder` vs native iOS 17+ `Foundation.JSONDecoder`.
    public var enableZippyJSON: Bool
    /// JSON key & date decoding options.
    public var jsonDecodingOptions: BlazeJSONDecodingOptions
    /// Optional upper bound (in bytes) on decoded/received API response bodies (`nil` = unlimited).
    public var maxResponseBodyBytes: Int?
    /// Toggles API metrics tracking (init, network, parsing, rendering, and transport metrics).
    public var enableMetricsTracking: Bool
    /// Toggles sanitized interceptor logging (success/failure + error type + metrics; zero bodies).
    public var enableInterceptorLogging: Bool
    /// Query parameter names whose values are replaced with `REDACTED` in interceptor logs.
    public var redactedQueryParameters: Set<String>
    /// Toggles exponential backoff retries for backend HTTP status failures.
    public var enableExponentialBackoffRetry: Bool
    /// Configuration for backend status-code exponential backoff retries.
    public var exponentialBackoffPolicySetting: BlazeExponentialBackoffPolicy
    /// Toggles automatic retries for transient network `URLError`s.
    public var enableNetworkAutoRetry: Bool
    /// Configuration for network-error retries.
    public var networkRetryPolicySetting: BlazeNetworkRetryPolicy
    /// Optional overall retry cap across backend, network, and credential refresh attempts.
    public var maxTotalRetries: Int?
    /// Toggles the automatic global `User-Agent` header injection.
    public var enableGlobalUserAgent: Bool
    /// Global User-Agent tokens and overrides.
    public var userAgentConfigurationSetting: BlazeUserAgentConfiguration
    /// Toggles HTTP/3 (`assumesHTTP3Capable = true`), falling back cleanly to HTTP/2.
    public var enableHTTP3: Bool
    /// Suppresses HTTP/3 QUIC probing on iOS Simulator targets when no custom `URLProtocol` is registered.
    public var disableHTTP3OnSimulator: Bool
    /// Toggles in-flight deduplication/coalescing for identical concurrent `GET` requests.
    public var enableRequestCoalescing: Bool
    /// Default debounce duration used when `sendDebounced` is called without an explicit interval.
    public var defaultDebounceInterval: Duration
    /// Default API response caching policy (`networkOnly`, `returnCacheDataElseLoad`, `revalidateETag`).
    public var defaultCachePolicy: BlazeAPICachePolicy
    /// Maximum size of in-memory API response cache (`0` disables in-memory caching).
    public var responseCacheMemoryLimitBytes: Int
    /// Persists cacheable API responses to disk so they survive OOM RAM purges and cold launches.
    public var enablePersistentResponseCache: Bool
    /// Maximum size of the persistent disk API response cache (`0` disables disk caching).
    public var responseCacheDiskLimitBytesSetting: Int
    /// Disk namespace separating API response caches across environments/tenants.
    public var responseCacheNamespace: String
    /// Optional AES-GCM symmetric encryption key applied to persistent disk API cache files.
    public var cacheEncryptionKey: SymmetricKey?
    /// Automatically purge all in-memory API caches when an OS memory / OOM warning fires.
    public var enableAutomaticMemoryWarningPurge: Bool
    /// HTTP redirect policy (`followAll`, `followSameHostOnly`, `deny`).
    public var redirectPolicy: BlazeRedirectPolicy
    /// Optional custom redirect handler invoked when evaluating `3xx` redirects.
    public var redirectHandler: BlazeRedirectHandler?
    /// Additional header names (case-insensitive) stripped when crossing origins on redirect.
    public var additionalSensitiveRedirectHeaders: Set<String>
    /// Optional authentication / TLS challenge hook (`nil` enforces default OS TLS validation without pinning).
    public var authenticationChallengeHandler: BlazeAuthenticationChallengeHandler?
    /// Optional per-host circuit breaker policy.
    public var circuitBreakerPolicy: BlazeCircuitBreakerPolicy?
    /// Optional per-host concurrency and rate limiter policy.
    public var rateLimiterPolicy: BlazeRateLimiterPolicy?
    /// Optional background `URLSession` identifier (plus shared App Group container identifier).
    public var backgroundSessionIdentifier: String?
    public var sharedContainerIdentifier: String?
    /// Invoked when a background download completes after app relaunch without an active in-memory handle.
    public var onBackgroundDownloadCompleted: (@Sendable (BlazeDownloadResult) -> Void)?
    /// When `true`, non-2xx body bytes are attached to `BlazeError.backendFailure` for caller decoding (still never logged).
    public var captureBackendErrorBody: Bool
    /// Default execution priority (background queue & `URLSessionTask.priority`).
    public var defaultPriority: BlazeExecutionPriority
    /// Per-request timeout interval in seconds.
    public var requestTimeout: TimeInterval
    /// Total resource timeout interval in seconds.
    public var resourceTimeout: TimeInterval
    /// Configures `URLSessionConfiguration.waitsForConnectivity`.
    public var waitsForConnectivity: Bool
    /// Configures `URLSessionConfiguration.allowsConstrainedNetworkAccess` (Low Data Mode).
    public var allowsConstrainedNetworkAccess: Bool
    /// Configures `URLSessionConfiguration.allowsUltraConstrainedNetworkAccess` on supported OS versions.
    public var allowsUltraConstrainedNetworkAccess: Bool
    /// Configures `URLSessionConfiguration.allowsExpensiveNetworkAccess`.
    public var allowsExpensiveNetworkAccess: Bool
    /// Configures `URLSessionConfiguration.allowsCellularAccess`.
    public var allowsCellularAccess: Bool
    /// Configures `URLSessionConfiguration.httpMaximumConnectionsPerHost`.
    public var httpMaximumConnectionsPerHost: Int
    /// Custom `URLProtocol` classes (e.g., for offline mocking & tests).
    public var protocolClasses: [AnyClass]?
    /// Optional escape hatch invoked on the configured `URLSessionConfiguration` immediately before `URLSession` creation.
    public var urlSessionConfigurationModifier: (@Sendable (URLSessionConfiguration) -> Void)?
    /// Asynchronous request adapters invoked before every attempt (e.g., Bearer injection).
    public var requestAdapters: [any BlazeRequestAdapter]
    /// Optional single-flight auth/credential refresh handler on `401` responses.
    public var authRefreshHandler: (any BlazeAuthRefreshHandler)?
    /// Optional shared auth refresh coordinator coordinating refreshes across API, CDN, and WebSocket clients.
    public var sharedAuthCoordinator: BlazeAuthRefreshCoordinator?
    /// Additional custom interceptors.
    public var interceptors: [any BlazeInterceptor]
    /// Granular `URLSession` task & metrics event monitors.
    public var eventMonitors: [any BlazeEventMonitor]
    /// Custom log outputs used when `enableInterceptorLogging` is enabled.
    public var logOutputs: [any BlazeLogOutput]
    /// Custom metric sinks used when `enableMetricsTracking` is enabled.
    public var metricSinks: [any BlazeMetricSink]
    /// Acceptable HTTP status code range for API responses (defaults to `200...299`).
    public var acceptableStatusCodes: ClosedRange<Int>
    /// Optional acceptable MIME content types for API responses (`nil` skips MIME checks).
    public var acceptableContentTypes: Set<String>?
    /// Threshold (in bytes) above which `.fileURL`/`.multipartParts` bodies automatically stream via temporary disk file in `send()`.
    public var encodingMemoryThreshold: Int
    /// Optional global body-aware response validator invoked before JSON decoding.
    public var responseValidator: BlazeResponseValidator?
    /// When `true`, requests fail fast with `.notConnectedToInternet` if the live `NWPathMonitor` reports offline (unless retrying/waiting).
    public var offlineFastFail: Bool
    /// Cooldown duration (seconds) after an HTTP/3 QUIC transport failure before re-enabling HTTP/3 for that host (`0` disables cooldown).
    public var http3FallbackCooldown: TimeInterval
    /// Lowercased header names excluded when computing API response cache keys.
    public var cacheIgnoredHeaders: Set<String>

    public static let defaultCacheIgnoredHeaders: Set<String> = [
        "user-agent",
        "accept-encoding",
        "x-request-id",
        "x-correlation-id",
        "x-trace-id",
        "traceparent",
        "tracestate",
        "if-none-match",
        "if-modified-since"
    ]

    /// Convenience cache-ignored header set excluding `Authorization` as well, suitable when
    /// rotating short-lived bearer tokens for a single signed-in user without fragmenting caches.
    /// Do not use in multi-user sessions unless per-user isolation is provided via `cacheScope`.
    public static let tokenRotationCacheIgnoredHeaders: Set<String> = defaultCacheIgnoredHeaders.union([
        "authorization"
    ])

    /// Explicitly guarantees NO SSL pinning is enforced by Blaze by default (standard OS TLS validation only).
    public let sslPinningEnabled: Bool = false

    // MARK: - Protocol Bridging (`BlazeClientConfiguring`)

    public var enableBrotliResponseDecompression: Bool { enableBrotliCompression }
    public var enableBrotliRequestBodyCompression: Bool { enableRequestBodyCompression }
    public var useZippyJSON: Bool { enableZippyJSON }
    public var exponentialBackoffPolicy: BlazeExponentialBackoffPolicy? {
        enableExponentialBackoffRetry ? exponentialBackoffPolicySetting : nil
    }
    public var networkRetryPolicy: BlazeNetworkRetryPolicy? {
        enableNetworkAutoRetry ? networkRetryPolicySetting : nil
    }
    public var userAgentConfiguration: BlazeUserAgentConfiguration? {
        enableGlobalUserAgent ? userAgentConfigurationSetting : nil
    }
    public var responseCacheDiskLimitBytes: Int {
        enablePersistentResponseCache ? responseCacheDiskLimitBytesSetting : 0
    }

    public init(
        baseURL: URL,
        commonHeaders: BlazeHeaders = BlazeHeaders(),
        enableBrotliCompression: Bool = false,
        enableRequestBodyCompression: Bool = false,
        enableZippyJSON: Bool = BlazeJSONParser.defaultUseZippyJSON,
        jsonDecodingOptions: BlazeJSONDecodingOptions = .default,
        maxResponseBodyBytes: Int? = nil,
        enableMetricsTracking: Bool = false,
        enableInterceptorLogging: Bool = false,
        redactedQueryParameters: Set<String> = BlazeInterceptorRequestContext.defaultRedactedQueryKeys,
        enableExponentialBackoffRetry: Bool = false,
        exponentialBackoffPolicy: BlazeExponentialBackoffPolicy = .default,
        enableNetworkAutoRetry: Bool = false,
        networkRetryPolicy: BlazeNetworkRetryPolicy = .default,
        maxTotalRetries: Int? = nil,
        enableGlobalUserAgent: Bool = false,
        userAgentConfiguration: BlazeUserAgentConfiguration = .default,
        enableHTTP3: Bool = false,
        disableHTTP3OnSimulator: Bool = true,
        enableRequestCoalescing: Bool = false,
        defaultDebounceInterval: Duration = .milliseconds(300),
        defaultCachePolicy: BlazeAPICachePolicy = .networkOnly,
        responseCacheMemoryLimitBytes: Int = 0,
        enablePersistentResponseCache: Bool = false,
        responseCacheDiskLimitBytes: Int = 0,
        responseCacheNamespace: String = "default",
        cacheEncryptionKey: SymmetricKey? = nil,
        enableAutomaticMemoryWarningPurge: Bool = false,
        redirectPolicy: BlazeRedirectPolicy = .followAll,
        redirectHandler: BlazeRedirectHandler? = nil,
        additionalSensitiveRedirectHeaders: Set<String> = [],
        authenticationChallengeHandler: BlazeAuthenticationChallengeHandler? = nil,
        circuitBreakerPolicy: BlazeCircuitBreakerPolicy? = nil,
        rateLimiterPolicy: BlazeRateLimiterPolicy? = nil,
        backgroundSessionIdentifier: String? = nil,
        sharedContainerIdentifier: String? = nil,
        onBackgroundDownloadCompleted: (@Sendable (BlazeDownloadResult) -> Void)? = nil,
        captureBackendErrorBody: Bool = false,
        defaultPriority: BlazeExecutionPriority = .utility,
        requestTimeout: TimeInterval = 30,
        resourceTimeout: TimeInterval = 60,
        waitsForConnectivity: Bool = false,
        allowsConstrainedNetworkAccess: Bool = true,
        allowsUltraConstrainedNetworkAccess: Bool = true,
        allowsExpensiveNetworkAccess: Bool = true,
        allowsCellularAccess: Bool = true,
        httpMaximumConnectionsPerHost: Int = 6,
        protocolClasses: [AnyClass]? = nil,
        urlSessionConfigurationModifier: (@Sendable (URLSessionConfiguration) -> Void)? = nil,
        requestAdapters: [any BlazeRequestAdapter] = [],
        authRefreshHandler: (any BlazeAuthRefreshHandler)? = nil,
        sharedAuthCoordinator: BlazeAuthRefreshCoordinator? = nil,
        interceptors: [any BlazeInterceptor] = [],
        eventMonitors: [any BlazeEventMonitor] = [],
        logOutputs: [any BlazeLogOutput] = [BlazeOSLogOutput()],
        metricSinks: [any BlazeMetricSink] = [],
        acceptableStatusCodes: ClosedRange<Int> = 200...299,
        acceptableContentTypes: Set<String>? = nil,
        encodingMemoryThreshold: Int = 10 * 1024 * 1024,
        responseValidator: BlazeResponseValidator? = nil,
        offlineFastFail: Bool = false,
        http3FallbackCooldown: TimeInterval = 300,
        cacheIgnoredHeaders: Set<String> = BlazeConfiguration.defaultCacheIgnoredHeaders
    ) {
        self.baseURL = baseURL
        self.commonHeaders = commonHeaders
        self.enableBrotliCompression = enableBrotliCompression
        self.enableRequestBodyCompression = enableRequestBodyCompression
        self.enableZippyJSON = enableZippyJSON
        self.jsonDecodingOptions = jsonDecodingOptions
        self.maxResponseBodyBytes = maxResponseBodyBytes.map { max(1, $0) }
        self.enableMetricsTracking = enableMetricsTracking
        self.enableInterceptorLogging = enableInterceptorLogging
        self.redactedQueryParameters = redactedQueryParameters
        self.enableExponentialBackoffRetry = enableExponentialBackoffRetry
        self.exponentialBackoffPolicySetting = exponentialBackoffPolicy
        self.enableNetworkAutoRetry = enableNetworkAutoRetry
        self.networkRetryPolicySetting = networkRetryPolicy
        self.maxTotalRetries = maxTotalRetries.map { max(0, $0) }
        self.enableGlobalUserAgent = enableGlobalUserAgent
        self.userAgentConfigurationSetting = userAgentConfiguration
        self.enableHTTP3 = enableHTTP3
        self.disableHTTP3OnSimulator = disableHTTP3OnSimulator
        self.enableRequestCoalescing = enableRequestCoalescing
        self.defaultDebounceInterval = defaultDebounceInterval
        self.defaultCachePolicy = defaultCachePolicy
        self.responseCacheMemoryLimitBytes = max(0, responseCacheMemoryLimitBytes)
        self.enablePersistentResponseCache = enablePersistentResponseCache
        self.responseCacheDiskLimitBytesSetting = max(0, responseCacheDiskLimitBytes)
        self.responseCacheNamespace = responseCacheNamespace
        self.cacheEncryptionKey = cacheEncryptionKey
        self.enableAutomaticMemoryWarningPurge = enableAutomaticMemoryWarningPurge
        self.redirectPolicy = redirectPolicy
        self.redirectHandler = redirectHandler
        self.additionalSensitiveRedirectHeaders = additionalSensitiveRedirectHeaders
        self.authenticationChallengeHandler = authenticationChallengeHandler
        self.circuitBreakerPolicy = circuitBreakerPolicy
        self.rateLimiterPolicy = rateLimiterPolicy
        self.backgroundSessionIdentifier = backgroundSessionIdentifier
        self.sharedContainerIdentifier = sharedContainerIdentifier
        self.onBackgroundDownloadCompleted = onBackgroundDownloadCompleted
        self.captureBackendErrorBody = captureBackendErrorBody
        self.defaultPriority = defaultPriority
        self.requestTimeout = requestTimeout
        self.resourceTimeout = resourceTimeout
        self.waitsForConnectivity = waitsForConnectivity
        self.allowsConstrainedNetworkAccess = allowsConstrainedNetworkAccess
        self.allowsUltraConstrainedNetworkAccess = allowsUltraConstrainedNetworkAccess
        self.allowsExpensiveNetworkAccess = allowsExpensiveNetworkAccess
        self.allowsCellularAccess = allowsCellularAccess
        self.httpMaximumConnectionsPerHost = max(1, httpMaximumConnectionsPerHost)
        self.protocolClasses = protocolClasses
        self.urlSessionConfigurationModifier = urlSessionConfigurationModifier
        self.requestAdapters = requestAdapters
        self.authRefreshHandler = authRefreshHandler
        self.sharedAuthCoordinator = sharedAuthCoordinator
        self.interceptors = interceptors
        self.eventMonitors = eventMonitors
        self.logOutputs = logOutputs
        self.metricSinks = metricSinks
        self.acceptableStatusCodes = acceptableStatusCodes
        self.acceptableContentTypes = acceptableContentTypes
        self.encodingMemoryThreshold = max(1024, encodingMemoryThreshold)
        self.responseValidator = responseValidator
        self.offlineFastFail = offlineFastFail
        self.http3FallbackCooldown = max(0, http3FallbackCooldown)
        self.cacheIgnoredHeaders = Set(cacheIgnoredHeaders.map { $0.lowercased() })
    }
}
