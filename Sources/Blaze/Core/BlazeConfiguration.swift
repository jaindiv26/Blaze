import Foundation

/// Central network initializer used to configure and toggle every capability in `BlazeClient`.
public struct BlazeConfiguration: Sendable {
    /// Default base URL for API requests. Can be updated dynamically at runtime via `BlazeClient.updateHost` / `updateBaseURL`.
    public var baseURL: URL
    /// Common headers merged into every request without cross-request header mutation.
    public var commonHeaders: BlazeHeaders
    /// Toggles Brotli (`br`) response decompression and `Accept-Encoding: br, gzip, deflate`.
    public var enableBrotliCompression: Bool
    /// Toggles Brotli compression on outbound request payloads (`Content-Encoding: br`).
    public var enableRequestBodyCompression: Bool
    /// Toggles high-speed `ZippyJSONDecoder` vs standard `Foundation.JSONDecoder`.
    public var enableZippyJSON: Bool
    /// JSON key & date decoding options.
    public var jsonDecodingOptions: BlazeJSONDecodingOptions
    /// Toggles API metrics tracking (init, network, parsing, rendering, and transport metrics).
    public var enableMetricsTracking: Bool
    /// Toggles sanitized interceptor logging (success/failure + error type + metrics; zero bodies).
    public var enableInterceptorLogging: Bool
    /// Query parameter names whose values are replaced with `REDACTED` in interceptor logs.
    public var redactedQueryParameters: Set<String>
    /// Toggles exponential backoff retries for backend HTTP status failures.
    public var enableExponentialBackoffRetry: Bool
    /// Configuration for backend status-code exponential backoff retries.
    public var exponentialBackoffPolicy: BlazeExponentialBackoffPolicy
    /// Toggles automatic retries for transient network `URLError`s.
    public var enableNetworkAutoRetry: Bool
    /// Configuration for network-error retries.
    public var networkRetryPolicy: BlazeNetworkRetryPolicy
    /// Toggles the automatic global `User-Agent` header injection.
    public var enableGlobalUserAgent: Bool
    /// Global User-Agent tokens and overrides.
    public var userAgentConfiguration: BlazeUserAgentConfiguration
    /// Toggles HTTP/3 (`assumesHTTP3Capable = true`), falling back cleanly to HTTP/2.
    public var enableHTTP3: Bool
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
    public var responseCacheDiskLimitBytes: Int
    /// Disk namespace separating API response caches across environments/tenants.
    public var responseCacheNamespace: String
    /// Automatically purge all in-memory API caches when an OS memory / OOM warning fires.
    public var enableAutomaticMemoryWarningPurge: Bool
    /// HTTP redirect policy (`followAll`, `followSameHostOnly`, `deny`).
    public var redirectPolicy: BlazeRedirectPolicy
    /// Optional per-host circuit breaker policy.
    public var circuitBreakerPolicy: BlazeCircuitBreakerPolicy?
    /// Optional per-host concurrency and rate limiter policy.
    public var rateLimiterPolicy: BlazeRateLimiterPolicy?
    /// Optional background `URLSession` identifier (plus shared App Group container identifier).
    public var backgroundSessionIdentifier: String?
    public var sharedContainerIdentifier: String?
    /// When `true`, non-2xx body bytes are attached to `BlazeError.backendFailure` for caller decoding (still never logged).
    public var captureBackendErrorBody: Bool
    /// Default execution priority (background queue & `URLSessionTask.priority`).
    public var defaultPriority: BlazeExecutionPriority
    /// Per-request timeout interval in seconds.
    public var requestTimeout: TimeInterval
    /// Total resource timeout interval in seconds.
    public var resourceTimeout: TimeInterval
    /// Custom `URLProtocol` classes (e.g., for offline mocking & tests).
    public var protocolClasses: [AnyClass]?
    /// Asynchronous request adapters invoked before every attempt (e.g., Bearer injection).
    public var requestAdapters: [any BlazeRequestAdapter]
    /// Optional single-flight auth/credential refresh handler on `401` responses.
    public var authRefreshHandler: (any BlazeAuthRefreshHandler)?
    /// Additional custom interceptors.
    public var interceptors: [any BlazeInterceptor]
    /// Custom log outputs used when `enableInterceptorLogging` is enabled.
    public var logOutputs: [any BlazeLogOutput]
    /// Custom metric sinks used when `enableMetricsTracking` is enabled.
    public var metricSinks: [any BlazeMetricSink]

    /// Explicitly guarantees NO SSL pinning is enforced by Blaze (standard OS TLS validation only).
    public let sslPinningEnabled: Bool = false

    public init(
        baseURL: URL,
        commonHeaders: BlazeHeaders = BlazeHeaders(),
        enableBrotliCompression: Bool = true,
        enableRequestBodyCompression: Bool = false,
        enableZippyJSON: Bool = true,
        jsonDecodingOptions: BlazeJSONDecodingOptions = .default,
        enableMetricsTracking: Bool = true,
        enableInterceptorLogging: Bool = true,
        redactedQueryParameters: Set<String> = BlazeInterceptorRequestContext.defaultRedactedQueryKeys,
        enableExponentialBackoffRetry: Bool = true,
        exponentialBackoffPolicy: BlazeExponentialBackoffPolicy = .default,
        enableNetworkAutoRetry: Bool = true,
        networkRetryPolicy: BlazeNetworkRetryPolicy = .default,
        enableGlobalUserAgent: Bool = true,
        userAgentConfiguration: BlazeUserAgentConfiguration = .default,
        enableHTTP3: Bool = true,
        enableRequestCoalescing: Bool = false,
        defaultDebounceInterval: Duration = .milliseconds(300),
        defaultCachePolicy: BlazeAPICachePolicy = .networkOnly,
        responseCacheMemoryLimitBytes: Int = 16 * 1024 * 1024,
        enablePersistentResponseCache: Bool = false,
        responseCacheDiskLimitBytes: Int = 50 * 1024 * 1024,
        responseCacheNamespace: String = "default",
        enableAutomaticMemoryWarningPurge: Bool = true,
        redirectPolicy: BlazeRedirectPolicy = .followAll,
        circuitBreakerPolicy: BlazeCircuitBreakerPolicy? = nil,
        rateLimiterPolicy: BlazeRateLimiterPolicy? = nil,
        backgroundSessionIdentifier: String? = nil,
        sharedContainerIdentifier: String? = nil,
        captureBackendErrorBody: Bool = true,
        defaultPriority: BlazeExecutionPriority = .utility,
        requestTimeout: TimeInterval = 30,
        resourceTimeout: TimeInterval = 60,
        protocolClasses: [AnyClass]? = nil,
        requestAdapters: [any BlazeRequestAdapter] = [],
        authRefreshHandler: (any BlazeAuthRefreshHandler)? = nil,
        interceptors: [any BlazeInterceptor] = [],
        logOutputs: [any BlazeLogOutput] = [BlazeOSLogOutput()],
        metricSinks: [any BlazeMetricSink] = []
    ) {
        self.baseURL = baseURL
        self.commonHeaders = commonHeaders
        self.enableBrotliCompression = enableBrotliCompression
        self.enableRequestBodyCompression = enableRequestBodyCompression
        self.enableZippyJSON = enableZippyJSON
        self.jsonDecodingOptions = jsonDecodingOptions
        self.enableMetricsTracking = enableMetricsTracking
        self.enableInterceptorLogging = enableInterceptorLogging
        self.redactedQueryParameters = redactedQueryParameters
        self.enableExponentialBackoffRetry = enableExponentialBackoffRetry
        self.exponentialBackoffPolicy = exponentialBackoffPolicy
        self.enableNetworkAutoRetry = enableNetworkAutoRetry
        self.networkRetryPolicy = networkRetryPolicy
        self.enableGlobalUserAgent = enableGlobalUserAgent
        self.userAgentConfiguration = userAgentConfiguration
        self.enableHTTP3 = enableHTTP3
        self.enableRequestCoalescing = enableRequestCoalescing
        self.defaultDebounceInterval = defaultDebounceInterval
        self.defaultCachePolicy = defaultCachePolicy
        self.responseCacheMemoryLimitBytes = max(0, responseCacheMemoryLimitBytes)
        self.enablePersistentResponseCache = enablePersistentResponseCache
        self.responseCacheDiskLimitBytes = max(0, responseCacheDiskLimitBytes)
        self.responseCacheNamespace = responseCacheNamespace
        self.enableAutomaticMemoryWarningPurge = enableAutomaticMemoryWarningPurge
        self.redirectPolicy = redirectPolicy
        self.circuitBreakerPolicy = circuitBreakerPolicy
        self.rateLimiterPolicy = rateLimiterPolicy
        self.backgroundSessionIdentifier = backgroundSessionIdentifier
        self.sharedContainerIdentifier = sharedContainerIdentifier
        self.captureBackendErrorBody = captureBackendErrorBody
        self.defaultPriority = defaultPriority
        self.requestTimeout = requestTimeout
        self.resourceTimeout = resourceTimeout
        self.protocolClasses = protocolClasses
        self.requestAdapters = requestAdapters
        self.authRefreshHandler = authRefreshHandler
        self.interceptors = interceptors
        self.logOutputs = logOutputs
        self.metricSinks = metricSinks
    }
}
