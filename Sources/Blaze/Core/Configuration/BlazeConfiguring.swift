import CryptoKit
import Foundation

// MARK: - Segregated Configuration Protocols (Interface Segregation & Default-Off Capabilities)

/// Basic transport configuration — only essential connection properties are enabled by default.
public protocol BlazeBaseConfiguring: Sendable {
    var baseURL: URL { get }
    var commonHeaders: BlazeHeaders { get }
    var requestTimeout: TimeInterval { get }
    var resourceTimeout: TimeInterval { get }
    var waitsForConnectivity: Bool { get }
    var allowsConstrainedNetworkAccess: Bool { get }
    var allowsUltraConstrainedNetworkAccess: Bool { get }
    var allowsExpensiveNetworkAccess: Bool { get }
    var allowsCellularAccess: Bool { get }
    var httpMaximumConnectionsPerHost: Int { get }
    var defaultPriority: BlazeExecutionPriority { get }
    var redirectPolicy: BlazeRedirectPolicy { get }
    var redirectHandler: BlazeRedirectHandler? { get }
    var additionalSensitiveRedirectHeaders: Set<String> { get }
    var authenticationChallengeHandler: BlazeAuthenticationChallengeHandler? { get }
    var protocolClasses: [AnyClass]? { get }
    var urlSessionConfigurationModifier: (@Sendable (URLSessionConfiguration) -> Void)? { get }
    var sslPinningEnabled: Bool { get }
    var acceptableStatusCodes: ClosedRange<Int> { get }
    var acceptableContentTypes: Set<String>? { get }
    var encodingMemoryThreshold: Int { get }
    var responseValidator: BlazeResponseValidator? { get }
    var offlineFastFail: Bool { get }
}

public extension BlazeBaseConfiguring {
    var commonHeaders: BlazeHeaders { BlazeHeaders() }
    var requestTimeout: TimeInterval { 30 }
    var resourceTimeout: TimeInterval { 60 }
    var waitsForConnectivity: Bool { false }
    var allowsConstrainedNetworkAccess: Bool { true }
    var allowsUltraConstrainedNetworkAccess: Bool { true }
    var allowsExpensiveNetworkAccess: Bool { true }
    var allowsCellularAccess: Bool { true }
    var httpMaximumConnectionsPerHost: Int { 6 }
    var defaultPriority: BlazeExecutionPriority { .utility }
    var redirectPolicy: BlazeRedirectPolicy { .followAll }
    var redirectHandler: BlazeRedirectHandler? { nil }
    var additionalSensitiveRedirectHeaders: Set<String> { [] }
    var authenticationChallengeHandler: BlazeAuthenticationChallengeHandler? { nil }
    var protocolClasses: [AnyClass]? { nil }
    var urlSessionConfigurationModifier: (@Sendable (URLSessionConfiguration) -> Void)? { nil }
    var sslPinningEnabled: Bool { false }
    var acceptableStatusCodes: ClosedRange<Int> { 200...299 }
    var acceptableContentTypes: Set<String>? { nil }
    var encodingMemoryThreshold: Int { 10 * 1024 * 1024 }
    var responseValidator: BlazeResponseValidator? { nil }
    var offlineFastFail: Bool { false }
}

/// Opt-in HTTP/3 protocol capability (`false` by default).
public protocol BlazeTransportProtocolConfiguring: Sendable {
    var enableHTTP3: Bool { get }
    var disableHTTP3OnSimulator: Bool { get }
    var http3FallbackCooldown: TimeInterval { get }
}

public extension BlazeTransportProtocolConfiguring {
    var enableHTTP3: Bool { false }
    var disableHTTP3OnSimulator: Bool { true }
    var http3FallbackCooldown: TimeInterval { 300 }
}

/// Opt-in Brotli response decompression & request body compression (`false` by default).
public protocol BlazeCompressionConfiguring: Sendable {
    var enableBrotliResponseDecompression: Bool { get }
    var enableBrotliRequestBodyCompression: Bool { get }
}

public extension BlazeCompressionConfiguring {
    var enableBrotliResponseDecompression: Bool { false }
    var enableBrotliRequestBodyCompression: Bool { false }
}

/// JSON decoding, response-size protection & error body capture configuration.
/// Uses native iOS 17+ `Foundation.JSONDecoder` (`useZippyJSON == false`) by default.
public protocol BlazeDecodingConfiguring: Sendable {
    var useZippyJSON: Bool { get }
    var jsonDecodingOptions: BlazeJSONDecodingOptions { get }
    var captureBackendErrorBody: Bool { get }
    var maxResponseBodyBytes: Int? { get }
}

public extension BlazeDecodingConfiguring {
    var useZippyJSON: Bool { false }
    var jsonDecodingOptions: BlazeJSONDecodingOptions { .default }
    var captureBackendErrorBody: Bool { false }
    var maxResponseBodyBytes: Int? { nil }
}

/// Opt-in backend exponential backoff and transient network retry policies (`nil` = disabled by default).
public protocol BlazeRetryConfiguring: Sendable {
    var exponentialBackoffPolicy: BlazeExponentialBackoffPolicy? { get }
    var networkRetryPolicy: BlazeNetworkRetryPolicy? { get }
    var maxTotalRetries: Int? { get }
}

public extension BlazeRetryConfiguring {
    var exponentialBackoffPolicy: BlazeExponentialBackoffPolicy? { nil }
    var networkRetryPolicy: BlazeNetworkRetryPolicy? { nil }
    var maxTotalRetries: Int? { nil }
}

/// Opt-in two-tier API response caching (disabled by default: `.networkOnly` with `0` byte limits).
public protocol BlazeCachingConfiguring: Sendable {
    var defaultCachePolicy: BlazeAPICachePolicy { get }
    var responseCacheMemoryLimitBytes: Int { get }
    var responseCacheDiskLimitBytes: Int { get }
    var responseCacheNamespace: String { get }
    var cacheEncryptionKey: SymmetricKey? { get }
    var cacheIgnoredHeaders: Set<String> { get }
}

public extension BlazeCachingConfiguring {
    var defaultCachePolicy: BlazeAPICachePolicy { .networkOnly }
    var responseCacheMemoryLimitBytes: Int { 0 }
    var responseCacheDiskLimitBytes: Int { 0 }
    var responseCacheNamespace: String { "default" }
    var cacheEncryptionKey: SymmetricKey? { nil }
    var cacheIgnoredHeaders: Set<String> {
        [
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
    }
}

/// Opt-in resilience capabilities (`nil` / `false` by default).
public protocol BlazeResilienceConfiguring: Sendable {
    var circuitBreakerPolicy: BlazeCircuitBreakerPolicy? { get }
    var rateLimiterPolicy: BlazeRateLimiterPolicy? { get }
    var enableRequestCoalescing: Bool { get }
    var defaultDebounceInterval: Duration { get }
    var enableAutomaticMemoryWarningPurge: Bool { get }
}

public extension BlazeResilienceConfiguring {
    var circuitBreakerPolicy: BlazeCircuitBreakerPolicy? { nil }
    var rateLimiterPolicy: BlazeRateLimiterPolicy? { nil }
    var enableRequestCoalescing: Bool { false }
    var defaultDebounceInterval: Duration { .milliseconds(300) }
    var enableAutomaticMemoryWarningPurge: Bool { false }
}

/// Opt-in request adaptation & single-flight `401` credential refresh (`[]` / `nil` by default).
public protocol BlazeAuthConfiguring: Sendable {
    var requestAdapters: [any BlazeRequestAdapter] { get }
    var authRefreshHandler: (any BlazeAuthRefreshHandler)? { get }
    /// Optional shared `BlazeAuthRefreshCoordinator` coordinating single-flight credential refresh
    /// across multiple clients (e.g., `BlazeClient`, `BlazeCDNClient`, and `BlazeWebSocketClient`).
    var sharedAuthCoordinator: BlazeAuthRefreshCoordinator? { get }
}

public extension BlazeAuthConfiguring {
    var requestAdapters: [any BlazeRequestAdapter] { [] }
    var authRefreshHandler: (any BlazeAuthRefreshHandler)? { nil }
    var sharedAuthCoordinator: BlazeAuthRefreshCoordinator? { nil }
}

/// Opt-in lifecycle metrics & sanitized interceptor logging (disabled by default).
public protocol BlazeObservabilityConfiguring: Sendable {
    var enableMetricsTracking: Bool { get }
    var metricSinks: [any BlazeMetricSink] { get }
    var enableInterceptorLogging: Bool { get }
    var interceptors: [any BlazeInterceptor] { get }
    var eventMonitors: [any BlazeEventMonitor] { get }
    var logOutputs: [any BlazeLogOutput] { get }
    var redactedQueryParameters: Set<String> { get }
}

public extension BlazeObservabilityConfiguring {
    var enableMetricsTracking: Bool { false }
    var metricSinks: [any BlazeMetricSink] { [] }
    var enableInterceptorLogging: Bool { false }
    var interceptors: [any BlazeInterceptor] { [] }
    var eventMonitors: [any BlazeEventMonitor] { [] }
    var logOutputs: [any BlazeLogOutput] { [] }
    var redactedQueryParameters: Set<String> { BlazeInterceptorRequestContext.defaultRedactedQueryKeys }
}

/// Opt-in dynamic global `User-Agent` injection (`nil` = disabled by default).
public protocol BlazeUserAgentConfiguring: Sendable {
    var userAgentConfiguration: BlazeUserAgentConfiguration? { get }
}

public extension BlazeUserAgentConfiguring {
    var userAgentConfiguration: BlazeUserAgentConfiguration? { nil }
}

/// Opt-in background `URLSession` identifier (`nil` = ephemeral session by default).
public protocol BlazeBackgroundSessionConfiguring: Sendable {
    var backgroundSessionIdentifier: String? { get }
    var sharedContainerIdentifier: String? { get }
    var onBackgroundDownloadCompleted: (@Sendable (BlazeDownloadResult) -> Void)? { get }
}

public extension BlazeBackgroundSessionConfiguring {
    var backgroundSessionIdentifier: String? { nil }
    var sharedContainerIdentifier: String? { nil }
    var onBackgroundDownloadCompleted: (@Sendable (BlazeDownloadResult) -> Void)? { nil }
}

/// Composed configuration protocol for `BlazeClient`.
///
/// Minimal adopters only need to provide `baseURL`; every advanced capability defaults to OFF,
/// while JSON decoding defaults to native iOS 17+ `Foundation.JSONDecoder`.
public protocol BlazeClientConfiguring:
    BlazeBaseConfiguring,
    BlazeTransportProtocolConfiguring,
    BlazeCompressionConfiguring,
    BlazeDecodingConfiguring,
    BlazeRetryConfiguring,
    BlazeCachingConfiguring,
    BlazeResilienceConfiguring,
    BlazeAuthConfiguring,
    BlazeObservabilityConfiguring,
    BlazeUserAgentConfiguring,
    BlazeBackgroundSessionConfiguring {}
