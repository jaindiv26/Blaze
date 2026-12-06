import Foundation

/// Central network initializer used to configure and toggle every capability in `BlazeClient`.
public struct BlazeConfiguration: Sendable {
    /// Default base URL for API requests. Can be updated dynamically at runtime via `BlazeClient.updateHost` / `updateBaseURL`.
    public var baseURL: URL
    /// Common headers merged into every request without cross-request header mutation.
    public var commonHeaders: BlazeHeaders
    /// Toggles Brotli (`br`) response decompression and `Accept-Encoding: br, gzip, deflate`.
    public var enableBrotliCompression: Bool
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
