import Foundation

// MARK: - Segregated CDN Configuration Protocols (Interface Segregation & Default-Off Capabilities)

/// Basic CDN transport configuration — only essential connection properties are active by default.
public protocol BlazeCDNBaseConfiguring: Sendable {
    var baseURL: URL { get }
    var headers: BlazeHeaders { get }
    var requestTimeout: TimeInterval { get }
    var resourceTimeout: TimeInterval { get }
    var waitsForConnectivity: Bool { get }
    var allowsConstrainedNetworkAccess: Bool { get }
    var allowsUltraConstrainedNetworkAccess: Bool { get }
    var allowsExpensiveNetworkAccess: Bool { get }
    var allowsCellularAccess: Bool { get }
    var httpMaximumConnectionsPerHost: Int { get }
    var redirectPolicy: BlazeRedirectPolicy { get }
    var redirectHandler: BlazeRedirectHandler? { get }
    var additionalSensitiveRedirectHeaders: Set<String> { get }
    var authenticationChallengeHandler: BlazeAuthenticationChallengeHandler? { get }
    var defaultExecutionPriority: BlazeExecutionPriority { get }
    var protocolClasses: [AnyClass]? { get }
    var urlSessionConfigurationModifier: (@Sendable (URLSessionConfiguration) -> Void)? { get }
    var sslPinningEnabled: Bool { get }
    var acceptableStatusCodes: ClosedRange<Int> { get }
    var offlineFastFail: Bool { get }
}

public extension BlazeCDNBaseConfiguring {
    var headers: BlazeHeaders { BlazeHeaders() }
    var requestTimeout: TimeInterval { 30 }
    var resourceTimeout: TimeInterval { 120 }
    var waitsForConnectivity: Bool { false }
    var allowsConstrainedNetworkAccess: Bool { true }
    var allowsUltraConstrainedNetworkAccess: Bool { true }
    var allowsExpensiveNetworkAccess: Bool { true }
    var allowsCellularAccess: Bool { true }
    var httpMaximumConnectionsPerHost: Int { 6 }
    var redirectPolicy: BlazeRedirectPolicy { .followAll }
    var redirectHandler: BlazeRedirectHandler? { nil }
    var additionalSensitiveRedirectHeaders: Set<String> { [] }
    var authenticationChallengeHandler: BlazeAuthenticationChallengeHandler? { nil }
    var defaultExecutionPriority: BlazeExecutionPriority { .utility }
    var protocolClasses: [AnyClass]? { nil }
    var urlSessionConfigurationModifier: (@Sendable (URLSessionConfiguration) -> Void)? { nil }
    var sslPinningEnabled: Bool { false }
    var acceptableStatusCodes: ClosedRange<Int> { 200...299 }
    var offlineFastFail: Bool { false }
}

/// Opt-in CDN image dimension bucketing (disabled by default).
public protocol BlazeCDNImageBucketConfiguring: Sendable {
    var bucketPolicy: BlazeImageBucketPolicy { get }
    var adaptQualityForConstrainedNetwork: Bool { get }
    var constrainedNetworkQuality: Int { get }
}

public extension BlazeCDNImageBucketConfiguring {
    var bucketPolicy: BlazeImageBucketPolicy { .disabled }
    var adaptQualityForConstrainedNetwork: Bool { false }
    var constrainedNetworkQuality: Int { 60 }
}

/// Opt-in CDN memory and disk caching (`0` bytes and `.reloadIgnoringCache` by default).
public protocol BlazeCDNCachingConfiguring: Sendable {
    var defaultCachePolicy: BlazeCDNCachePolicy { get }
    var diskCacheNamespace: String { get }
    var memoryCacheSizeLimitBytes: Int { get }
    var diskCacheSizeLimitBytes: Int { get }
    var maxConcurrentPrefetches: Int { get }
    /// Optional cache key mapper (e.g. stripping ephemeral signed query params `?token=...`)
    /// so identical CDN assets share the same Nuke and binary disk cache entries.
    var cacheKeyProvider: (@Sendable (URL) -> String)? { get }
}

public extension BlazeCDNCachingConfiguring {
    var defaultCachePolicy: BlazeCDNCachePolicy { .reloadIgnoringCache }
    var diskCacheNamespace: String { "default" }
    var memoryCacheSizeLimitBytes: Int { 0 }
    var diskCacheSizeLimitBytes: Int { 0 }
    var maxConcurrentPrefetches: Int { 4 }
    var cacheKeyProvider: (@Sendable (URL) -> String)? { nil }
}

/// Video codec query parameterization for MP4 delivery.
public protocol BlazeCDNVideoConfiguring: Sendable {
    var mp4CodecQueryKey: String { get }
    var mp4CodecQueryValue: String { get }
}

public extension BlazeCDNVideoConfiguring {
    var mp4CodecQueryKey: String { "codec" }
    var mp4CodecQueryValue: String { "h264" }
}

/// Opt-in CDN memory-warning purge (`false` by default).
public protocol BlazeCDNResilienceConfiguring: Sendable {
    var enableAutomaticMemoryWarningPurge: Bool { get }
}

public extension BlazeCDNResilienceConfiguring {
    var enableAutomaticMemoryWarningPurge: Bool { false }
}

/// Composed configuration protocol for `BlazeCDNClient`.
///
/// Minimal adopters only need to provide `baseURL`; caching, retries, bucketing, HTTP/3,
/// metrics, global User-Agent, and OOM memory-warning purging default to OFF.
public protocol BlazeCDNClientConfiguring:
    BlazeCDNBaseConfiguring,
    BlazeCDNImageBucketConfiguring,
    BlazeCDNCachingConfiguring,
    BlazeCDNVideoConfiguring,
    BlazeCDNResilienceConfiguring,
    BlazeTransportProtocolConfiguring,
    BlazeRetryConfiguring,
    BlazeAuthConfiguring,
    BlazeObservabilityConfiguring,
    BlazeUserAgentConfiguring {}
