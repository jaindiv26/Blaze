import Foundation

/// Cache revalidation policy for CDN binary downloads (`MP4`, `MP3`, `PDF`/Documents).
public enum BlazeCDNCachePolicy: Sendable, Equatable {
    /// Return cached file if present and younger than `maxAge` (or indefinitely when `maxAge == nil`).
    case returnCacheDataElseLoad(maxAge: TimeInterval? = nil)
    /// Bypass local cache and fetch fresh bytes from CDN, updating disk cache.
    case reloadIgnoringCache
    /// Send `If-None-Match` with stored `ETag` when available and reuse cached file on `304 Not Modified`.
    case revalidateETag
}

/// Preferred image format selected by Blaze CDN Image Layer based on OS capabilities.
public enum BlazeImageFormat: String, Sendable, Equatable, CaseIterable {
    case avif
    case webp

    /// Returns `.avif` on iOS 18+ and `.webp` on iOS versions below 18.
    public static var preferredForCurrentOS: BlazeImageFormat {
        preferred(forMajorOSVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
    }

    /// Deterministic OS major version selector (`>= 18` -> `.avif`, `< 18` -> `.webp`).
    public static func preferred(forMajorOSVersion majorVersion: Int) -> BlazeImageFormat {
        majorVersion >= 18 ? .avif : .webp
    }

    public var acceptHeader: String {
        switch self {
        case .avif:
            return "image/avif,image/webp,image/png,image/jpeg,image/*;q=0.8"
        case .webp:
            return "image/webp,image/png,image/jpeg,image/*;q=0.8"
        }
    }

    public var queryValue: String {
        rawValue
    }
}

/// CDN bucketing policy that snaps arbitrary view dimensions into deterministic bucket sizes
/// so CDN edge servers and local Nuke caches achieve maximum cache hit ratios.
public struct BlazeImageBucketPolicy: Sendable, Equatable {
    public var enabled: Bool
    /// Sorted ascending bucket widths/dimensions (in pixels or scaled points).
    public var buckets: [Int]
    public var widthQueryKey: String
    public var heightQueryKey: String
    public var formatQueryKey: String
    public var qualityQueryKey: String
    public var defaultQuality: Int

    public init(
        enabled: Bool = true,
        buckets: [Int] = [120, 240, 360, 480, 720, 1080, 1440],
        widthQueryKey: String = "w",
        heightQueryKey: String = "h",
        formatQueryKey: String = "fmt",
        qualityQueryKey: String = "q",
        defaultQuality: Int = 82
    ) {
        self.enabled = enabled
        self.buckets = buckets.filter { $0 > 0 }.sorted()
        self.widthQueryKey = widthQueryKey
        self.heightQueryKey = heightQueryKey
        self.formatQueryKey = formatQueryKey
        self.qualityQueryKey = qualityQueryKey
        self.defaultQuality = min(max(1, defaultQuality), 100)
    }

    public static let `default` = BlazeImageBucketPolicy(enabled: true)
    public static let disabled = BlazeImageBucketPolicy(enabled: false)

    /// Snaps a target pixel dimension up to the nearest bucket (or largest bucket if exceeding all).
    public func bucketedDimension(for targetPixels: CGFloat) -> Int? {
        guard enabled, targetPixels > 0, !buckets.isEmpty else {
            return targetPixels > 0 ? Int(ceil(targetPixels)) : nil
        }
        let target = Int(ceil(targetPixels))
        return buckets.first(where: { $0 >= target }) ?? buckets.last
    }
}

/// Concrete configuration struct conforming to `BlazeCDNClientConfiguring`.
///
/// Strictly isolated from API `BlazeClient` configuration and headers.
/// Only basic CDN transport is enabled by default; caching, bucketing, HTTP/3,
/// global User-Agent, metrics, and OOM purging are OFF unless explicitly opted into.
public struct BlazeCDNConfiguration: BlazeCDNClientConfiguring, Sendable {
    public var baseURL: URL
    /// Headers dedicated exclusively to CDN asset traffic (never shared with API `BlazeClient`).
    public var headers: BlazeHeaders
    public var bucketPolicy: BlazeImageBucketPolicy
    public var defaultCachePolicy: BlazeCDNCachePolicy
    public var diskCacheNamespace: String
    public var cacheKeyProvider: (@Sendable (URL) -> String)?
    public var enableHTTP3: Bool
    public var disableHTTP3OnSimulator: Bool
    public var enableGlobalUserAgent: Bool
    public var userAgentConfigurationSetting: BlazeUserAgentConfiguration
    public var requestTimeout: TimeInterval
    public var resourceTimeout: TimeInterval
    public var waitsForConnectivity: Bool
    public var allowsConstrainedNetworkAccess: Bool
    public var allowsUltraConstrainedNetworkAccess: Bool
    public var allowsExpensiveNetworkAccess: Bool
    public var allowsCellularAccess: Bool
    public var httpMaximumConnectionsPerHost: Int
    public var redirectPolicy: BlazeRedirectPolicy
    public var redirectHandler: BlazeRedirectHandler?
    public var additionalSensitiveRedirectHeaders: Set<String>
    public var authenticationChallengeHandler: BlazeAuthenticationChallengeHandler?
    public var memoryCacheSizeLimitBytes: Int
    public var diskCacheSizeLimitBytes: Int
    public var maxConcurrentPrefetches: Int
    public var defaultExecutionPriority: BlazeExecutionPriority
    /// Automatically purge all in-memory CDN assets when OS memory / OOM warnings fire.
    public var enableAutomaticMemoryWarningPurge: Bool
    /// Retry toggles & policies for CDN downloads (`Nuke` images/GIFs, `MP4`, `MP3`, `PDF`).
    public var enableExponentialBackoffRetry: Bool
    public var exponentialBackoffPolicySetting: BlazeExponentialBackoffPolicy
    public var enableNetworkAutoRetry: Bool
    public var networkRetryPolicySetting: BlazeNetworkRetryPolicy
    public var maxTotalRetries: Int?
    /// Optional CDN request adapters (e.g. signed CDN query/cookie injection) & single-flight refresh.
    public var requestAdapters: [any BlazeRequestAdapter]
    public var authRefreshHandler: (any BlazeAuthRefreshHandler)?
    public var sharedAuthCoordinator: BlazeAuthRefreshCoordinator?
    /// Optional CDN telemetry tracking.
    public var enableMetricsTracking: Bool
    public var metricSinks: [any BlazeMetricSink]
    /// Video codec query parameter name & value enforcing H.264 (`avc1`) on MP4 streams/downloads.
    public var mp4CodecQueryKey: String
    public var mp4CodecQueryValue: String
    /// Custom `URLProtocol` classes for CDN tests/mocking.
    public var protocolClasses: [AnyClass]?
    /// Optional escape hatch invoked on the configured `URLSessionConfiguration` immediately before `URLSession` creation.
    public var urlSessionConfigurationModifier: (@Sendable (URLSessionConfiguration) -> Void)?
    /// Cooldown duration (in seconds) applied per host after HTTP/3 QUIC transport fallback.
    public var http3FallbackCooldown: TimeInterval
    /// Structured event monitors notified of CDN request creation, task resume/cancel, metrics, and completion.
    public var eventMonitors: [any BlazeEventMonitor]
    /// Accepted HTTP status code range for CDN asset responses (defaults to `200...299`).
    public var acceptableStatusCodes: ClosedRange<Int>
    /// Immediately fails requests with `.notConnectedToInternet` when path monitor indicates offline state.
    public var offlineFastFail: Bool
    /// Automatically lowers image quality to `constrainedNetworkQuality` under Low Data Mode (`isConstrained`).
    public var adaptQualityForConstrainedNetwork: Bool
    /// Image quality (`1...100`) used when `adaptQualityForConstrainedNetwork` triggers under Low Data Mode.
    public var constrainedNetworkQuality: Int

    /// Guarantees no SSL pinning is enforced by Blaze CDN layer by default.
    public let sslPinningEnabled: Bool = false

    // MARK: - Protocol Bridging (`BlazeCDNClientConfiguring`)

    public var exponentialBackoffPolicy: BlazeExponentialBackoffPolicy? {
        enableExponentialBackoffRetry ? exponentialBackoffPolicySetting : nil
    }
    public var networkRetryPolicy: BlazeNetworkRetryPolicy? {
        enableNetworkAutoRetry ? networkRetryPolicySetting : nil
    }
    public var userAgentConfiguration: BlazeUserAgentConfiguration? {
        enableGlobalUserAgent ? userAgentConfigurationSetting : nil
    }

    public init(
        baseURL: URL,
        headers: BlazeHeaders = BlazeHeaders(),
        bucketPolicy: BlazeImageBucketPolicy = .disabled,
        defaultCachePolicy: BlazeCDNCachePolicy = .reloadIgnoringCache,
        diskCacheNamespace: String = "default",
        cacheKeyProvider: (@Sendable (URL) -> String)? = nil,
        enableHTTP3: Bool = false,
        disableHTTP3OnSimulator: Bool = true,
        enableGlobalUserAgent: Bool = false,
        userAgentConfiguration: BlazeUserAgentConfiguration = .default,
        requestTimeout: TimeInterval = 30,
        resourceTimeout: TimeInterval = 120,
        waitsForConnectivity: Bool = false,
        allowsConstrainedNetworkAccess: Bool = true,
        allowsUltraConstrainedNetworkAccess: Bool = true,
        allowsExpensiveNetworkAccess: Bool = true,
        allowsCellularAccess: Bool = true,
        httpMaximumConnectionsPerHost: Int = 6,
        redirectPolicy: BlazeRedirectPolicy = .followAll,
        redirectHandler: BlazeRedirectHandler? = nil,
        additionalSensitiveRedirectHeaders: Set<String> = [],
        authenticationChallengeHandler: BlazeAuthenticationChallengeHandler? = nil,
        memoryCacheSizeLimitBytes: Int = 0,
        diskCacheSizeLimitBytes: Int = 0,
        maxConcurrentPrefetches: Int = 4,
        defaultExecutionPriority: BlazeExecutionPriority = .utility,
        enableAutomaticMemoryWarningPurge: Bool = false,
        enableExponentialBackoffRetry: Bool = false,
        exponentialBackoffPolicy: BlazeExponentialBackoffPolicy = .default,
        enableNetworkAutoRetry: Bool = false,
        networkRetryPolicy: BlazeNetworkRetryPolicy = .default,
        maxTotalRetries: Int? = nil,
        requestAdapters: [any BlazeRequestAdapter] = [],
        authRefreshHandler: (any BlazeAuthRefreshHandler)? = nil,
        sharedAuthCoordinator: BlazeAuthRefreshCoordinator? = nil,
        enableMetricsTracking: Bool = false,
        metricSinks: [any BlazeMetricSink] = [],
        mp4CodecQueryKey: String = "codec",
        mp4CodecQueryValue: String = "h264",
        protocolClasses: [AnyClass]? = nil,
        urlSessionConfigurationModifier: (@Sendable (URLSessionConfiguration) -> Void)? = nil,
        http3FallbackCooldown: TimeInterval = 300,
        eventMonitors: [any BlazeEventMonitor] = [],
        acceptableStatusCodes: ClosedRange<Int> = 200...299,
        offlineFastFail: Bool = false,
        adaptQualityForConstrainedNetwork: Bool = false,
        constrainedNetworkQuality: Int = 60
    ) {
        self.baseURL = baseURL
        self.headers = headers
        self.bucketPolicy = bucketPolicy
        self.defaultCachePolicy = defaultCachePolicy
        self.diskCacheNamespace = diskCacheNamespace
        self.cacheKeyProvider = cacheKeyProvider
        self.enableHTTP3 = enableHTTP3
        self.disableHTTP3OnSimulator = disableHTTP3OnSimulator
        self.enableGlobalUserAgent = enableGlobalUserAgent
        self.userAgentConfigurationSetting = userAgentConfiguration
        self.requestTimeout = requestTimeout
        self.resourceTimeout = resourceTimeout
        self.waitsForConnectivity = waitsForConnectivity
        self.allowsConstrainedNetworkAccess = allowsConstrainedNetworkAccess
        self.allowsUltraConstrainedNetworkAccess = allowsUltraConstrainedNetworkAccess
        self.allowsExpensiveNetworkAccess = allowsExpensiveNetworkAccess
        self.allowsCellularAccess = allowsCellularAccess
        self.httpMaximumConnectionsPerHost = max(1, httpMaximumConnectionsPerHost)
        self.redirectPolicy = redirectPolicy
        self.redirectHandler = redirectHandler
        self.additionalSensitiveRedirectHeaders = additionalSensitiveRedirectHeaders
        self.authenticationChallengeHandler = authenticationChallengeHandler
        self.memoryCacheSizeLimitBytes = max(0, memoryCacheSizeLimitBytes)
        self.diskCacheSizeLimitBytes = max(0, diskCacheSizeLimitBytes)
        self.maxConcurrentPrefetches = max(1, maxConcurrentPrefetches)
        self.defaultExecutionPriority = defaultExecutionPriority
        self.enableAutomaticMemoryWarningPurge = enableAutomaticMemoryWarningPurge
        self.enableExponentialBackoffRetry = enableExponentialBackoffRetry
        self.exponentialBackoffPolicySetting = exponentialBackoffPolicy
        self.enableNetworkAutoRetry = enableNetworkAutoRetry
        self.networkRetryPolicySetting = networkRetryPolicy
        self.maxTotalRetries = maxTotalRetries.map { max(0, $0) }
        self.requestAdapters = requestAdapters
        self.authRefreshHandler = authRefreshHandler
        self.sharedAuthCoordinator = sharedAuthCoordinator
        self.enableMetricsTracking = enableMetricsTracking
        self.metricSinks = metricSinks
        self.mp4CodecQueryKey = mp4CodecQueryKey
        self.mp4CodecQueryValue = mp4CodecQueryValue
        self.protocolClasses = protocolClasses
        self.urlSessionConfigurationModifier = urlSessionConfigurationModifier
        self.http3FallbackCooldown = max(0, http3FallbackCooldown)
        self.eventMonitors = eventMonitors
        self.acceptableStatusCodes = acceptableStatusCodes
        self.offlineFastFail = offlineFastFail
        self.adaptQualityForConstrainedNetwork = adaptQualityForConstrainedNetwork
        self.constrainedNetworkQuality = min(max(1, constrainedNetworkQuality), 100)
    }
}
