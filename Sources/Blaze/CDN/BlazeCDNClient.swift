import Foundation
import Nuke

/// Dedicated, completely separate network layer for CDN media assets:
/// - Configured via segregated `BlazeCDNClientConfiguring` with all optional features OFF by default
/// - Own ephemeral `URLSession` and own isolated headers (zero header bleed from API `BlazeClient`)
/// - Shares `BlazeResilientExecutor` (DRY retry, `401` single-flight refresh, adapters, metrics, interceptors, event monitors)
/// - Nuke `ImagePipeline` for images (AVIF on iOS 18+, WebP below iOS 18, optional bucketing, downsampling & `DataCache`)
/// - Animated `.gif` support via Nuke (`ImageContainer.data`)
/// - `.mp4` (H.264 `avc1`), `.mp3`, `.pdf`/docs streamed directly to disk via `URLSessionDownloadTask` with single-flight coalescing
public final class BlazeCDNClient: @unchecked Sendable {
    public static let didPurgeMemoryNotification = Notification.Name("BlazeCDNClientDidPurgeMemoryNotification")

    public let configuration: any BlazeCDNClientConfiguring
    public let hostManager: BlazeHostManager
    public let userAgentProvider: BlazeUserAgentProvider?
    public let imageCache: ImageCache
    public let imagePipeline: ImagePipeline
    public let imagePrefetcher: ImagePrefetcher
    public let metrics: any BlazeMetricsTracking

    internal let instanceID = UUID()
    internal let session: URLSession
    internal let trustDelegate: BlazeDefaultTrustDelegate
    internal let executor: BlazeResilientExecutor
    internal let diskCacheDirectory: URL
    internal let fileManager = FileManager.default
    internal let ioQueue: DispatchQueue
    internal let binaryCoalescer = BlazeInFlightCoalescer()
    internal let purgeCountLock = BlazeLock(0)
    internal let http3CooldownStore: BlazeHTTP3CooldownStore
    internal let eventMonitor: (any BlazeEventMonitor)?
    internal let isConstrainedNetworkProviderLock = BlazeLock<@Sendable () -> Bool>({
        BlazeSharedPathMonitor.shared.currentStatus.isConstrained
    })
    private var memoryPressureMonitor: BlazeMemoryPressureMonitor?

    internal struct BinaryIndexEntry: Sendable {
        let fileURL: URL
        var totalSize: Int
        var modifiedAt: Date
    }

    internal struct BinaryIndexState: Sendable {
        var isPopulated = false
        var entries: [String: BinaryIndexEntry] = [:]
        var totalBytes: Int = 0
        var generation: UInt64 = 0
    }

    internal let binaryIndexLock = BlazeLock<BinaryIndexState>(BinaryIndexState())
    internal let binaryWriteEpochLock = BlazeLock<[String: UInt64]>([:])

    internal struct CacheMetadata: Codable {
        let cachedAt: Date
        let etag: String?
        let isCacheable: Bool?
        let mustRevalidate: Bool?
        let freshUntil: Date?
        let initialAge: TimeInterval?

        init(
            cachedAt: Date,
            etag: String?,
            isCacheable: Bool? = nil,
            mustRevalidate: Bool? = nil,
            freshUntil: Date? = nil,
            initialAge: TimeInterval? = nil
        ) {
            self.cachedAt = cachedAt
            self.etag = etag
            self.isCacheable = isCacheable
            self.mustRevalidate = mustRevalidate
            self.freshUntil = freshUntil
            self.initialAge = initialAge
        }

        func isFresh(clientMaxAge: TimeInterval?, now: Date = Date()) -> Bool {
            if isCacheable == false {
                return false
            }
            let effectiveAge = (initialAge ?? 0) + max(0, now.timeIntervalSince(cachedAt))
            if let clientMaxAge, effectiveAge > clientMaxAge {
                return false
            }
            if let freshUntil {
                return now < freshUntil
            }
            if mustRevalidate == true {
                return false
            }
            return true
        }
    }

    internal struct DownloadOutcome: Sendable {
        let wasNotModified: Bool
        let statusCode: Int
        let headers: BlazeHeaders
    }

    public init(
        configuration: any BlazeCDNClientConfiguring,
        circuitBreaker: (any BlazeCircuitBreaking)? = nil,
        rateLimiter: (any BlazeRateLimiting)? = nil,
        metricsTracker: (any BlazeMetricsTracking)? = nil,
        userAgentProvider: BlazeUserAgentProvider? = nil,
        startNetworkMonitor: Bool = false
    ) {
        self.configuration = configuration
        self.hostManager = BlazeHostManager(baseURL: configuration.baseURL)

        if let userAgentProvider {
            self.userAgentProvider = userAgentProvider
        } else if let uaConfig = configuration.userAgentConfiguration {
            self.userAgentProvider = BlazeUserAgentProvider(
                configuration: uaConfig,
                startMonitoring: startNetworkMonitor
            )
        } else {
            self.userAgentProvider = nil
        }

        let resolvedMetrics: any BlazeMetricsTracking = metricsTracker ?? BlazeMetricTracker(
            isEnabled: configuration.enableMetricsTracking,
            sinks: configuration.metricSinks
        )
        self.metrics = resolvedMetrics

        let monitors = configuration.eventMonitors
        let resolvedEventMonitor: (any BlazeEventMonitor)?
        if monitors.isEmpty {
            resolvedEventMonitor = nil
        } else if monitors.count == 1 {
            resolvedEventMonitor = monitors[0]
        } else {
            resolvedEventMonitor = BlazeCompositeEventMonitor(monitors: monitors)
        }
        self.eventMonitor = resolvedEventMonitor

        let customModifier = configuration.urlSessionConfigurationModifier
        let sessionConfig = BlazeURLSessionFactory.makeConfiguration(
            requestTimeout: configuration.requestTimeout,
            resourceTimeout: configuration.resourceTimeout,
            waitsForConnectivity: configuration.waitsForConnectivity,
            allowsConstrainedNetworkAccess: configuration.allowsConstrainedNetworkAccess,
            allowsUltraConstrainedNetworkAccess: configuration.allowsUltraConstrainedNetworkAccess,
            allowsExpensiveNetworkAccess: configuration.allowsExpensiveNetworkAccess,
            allowsCellularAccess: configuration.allowsCellularAccess,
            httpMaximumConnectionsPerHost: configuration.httpMaximumConnectionsPerHost,
            protocolClasses: configuration.protocolClasses,
            modifier: { cfg in
                cfg.httpAdditionalHeaders = nil
                cfg.httpShouldSetCookies = false
                cfg.httpCookieStorage = nil
                // Disable URLCache so image/asset bytes are never double-cached on disk.
                cfg.urlCache = nil
                customModifier?(cfg)
            }
        )

        let delegate = BlazeDefaultTrustDelegate(
            redirectPolicy: configuration.redirectPolicy,
            redirectHandler: configuration.redirectHandler,
            additionalSensitiveRedirectHeaders: configuration.additionalSensitiveRedirectHeaders,
            authenticationChallengeHandler: configuration.authenticationChallengeHandler,
            captureBackendErrorBody: false,
            eventMonitor: resolvedEventMonitor
        )
        let queue = OperationQueue()
        queue.name = "com.blaze.cdn.urlsession"
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = 1
        self.trustDelegate = delegate
        let cdnSession = URLSession(configuration: sessionConfig, delegate: delegate, delegateQueue: queue)
        self.session = cdnSession

        var resolvedInterceptors: [any BlazeInterceptor] = []
        if configuration.enableInterceptorLogging {
            let outputs = configuration.logOutputs.isEmpty ? [BlazeOSLogOutput()] : configuration.logOutputs
            resolvedInterceptors.append(BlazeNetworkLogger(isEnabled: true, outputs: outputs))
        }
        resolvedInterceptors.append(contentsOf: configuration.interceptors)

        let resilientExecutor = BlazeResilientExecutor(
            baseURL: configuration.baseURL,
            exponentialBackoffPolicy: configuration.exponentialBackoffPolicy,
            networkRetryPolicy: configuration.networkRetryPolicy,
            overallTimeout: configuration.resourceTimeout,
            maxTotalRetries: configuration.maxTotalRetries,
            requestAdapters: configuration.requestAdapters,
            authRefreshHandler: configuration.authRefreshHandler,
            authCoordinator: configuration.sharedAuthCoordinator ?? BlazeAuthRefreshCoordinator(),
            circuitBreaker: circuitBreaker,
            rateLimiter: rateLimiter,
            interceptors: resolvedInterceptors,
            eventMonitor: resolvedEventMonitor,
            offlineFastFail: configuration.offlineFastFail,
            redactedQueryParameters: configuration.redactedQueryParameters,
            metricsTracker: resolvedMetrics
        )
        self.executor = resilientExecutor

        let cooldownStore = BlazeHTTP3CooldownStore(cooldownDuration: configuration.http3FallbackCooldown)
        self.http3CooldownStore = cooldownStore

        let namespace = BlazeFileOperations.sanitizeNamespace(configuration.diskCacheNamespace)
        let cdnIOQueue = DispatchQueue(label: "com.blaze.cdn.diskio.\(namespace)")
        self.ioQueue = cdnIOQueue

        let imgCache = ImageCache()
        imgCache.costLimit = configuration.memoryCacheSizeLimitBytes
        self.imageCache = imgCache

        let cacheRoot = BlazeFileOperations.resolveDomainRootDirectory(
            sharedContainerIdentifier: nil,
            preferredDirectory: .cachesDirectory,
            fallbackDirectory: .cachesDirectory,
            fileManager: fileManager
        )
        let cdnCacheRoot = cacheRoot.appendingPathComponent("BlazeCDNAssets", isDirectory: true)
        let dir = cdnCacheRoot.appendingPathComponent(namespace, isDirectory: true)
        self.diskCacheDirectory = dir
        let initialGeneration = binaryIndexLock.value.generation
        cdnIOQueue.async {
            let fm = FileManager.default
            try? BlazeFileOperations.ensureDirectory(dir, excludingFromBackup: true, fileManager: fm)
            Self.cleanupOrphanedEntries(in: dir, parentDirectory: cdnCacheRoot, fileManager: fm)
        }

        let allowedStatuses = configuration.acceptableStatusCodes
        let nukeExecutor: @Sendable (URLRequest, BlazeExecutionPriority) async throws -> (Data, HTTPURLResponse) = { req, reqPriority in
            let requestID = UUID()
            let endpoint = BlazeRuntimeSupport.targetEndpoint(for: req, fallbackBaseURL: configuration.baseURL)
            do {
                let result = try await resilientExecutor.execute(
                    requestID: requestID,
                    method: .get,
                    baseRequest: req,
                    allowsRetry: true,
                    allow304: false,
                    captureBackendErrorBody: false
                ) { adapted in
                    let (data, response, rawMetrics) = try await cooldownStore.performWithFallback(adapted) { wireRequest in
                        try await Self.executeSingleDataTask(
                            wireRequest,
                            requestID: requestID,
                            priority: reqPriority,
                            session: cdnSession,
                            delegate: delegate
                        )
                    }
                    let headers = BlazeHeaderExtractor.extract(from: response)
                    if allowedStatuses.contains(response.statusCode) {
                        return .success(
                            (data, response),
                            statusCode: response.statusCode,
                            headers: headers,
                            metrics: rawMetrics
                        )
                    }
                    return .httpStatus(
                        statusCode: response.statusCode,
                        headers: headers,
                        bodyData: data,
                        metrics: rawMetrics
                    )
                }

                let pair = try result.unwrappedSuccess()
                _ = await resilientExecutor.recordSuccess(
                    requestID: requestID,
                    method: .get,
                    host: endpoint.host,
                    path: endpoint.path,
                    statusCode: result.statusCode,
                    initMs: 0,
                    networkMs: result.networkTimeMs,
                    backoffWaitMs: result.backoffWaitTimeMs,
                    parsingMs: 0,
                    retryCount: result.retryCount,
                    transport: result.transport,
                    attemptMetrics: result.attemptMetrics,
                    context: result.lastContext
                )
                return pair
            } catch let failure as BlazeResilientFailure {
                await resilientExecutor.recordFailure(
                    context: failure.context,
                    error: failure.error,
                    underlyingErrorInfo: failure.underlyingErrorInfo,
                    initMs: 0,
                    networkMs: failure.networkTimeMs,
                    backoffWaitMs: failure.backoffWaitTimeMs,
                    parsingMs: 0,
                    retryCount: failure.retryCount,
                    transport: failure.transport,
                    attemptMetrics: failure.attemptMetrics,
                    host: failure.host,
                    path: failure.path,
                    method: .get
                )
                throw failure.error
            }
        }

        let dataLoader = BlazeNukeDataLoader(
            defaultPriority: configuration.defaultExecutionPriority,
            executor: nukeExecutor
        )
        var pipelineConfig = ImagePipeline.Configuration(dataLoader: dataLoader)
        pipelineConfig.makeImageDecoder = { context in
            if let avifDecoder = BlazeAVIFImageDecoder(context: context) {
                return avifDecoder
            }
            return ImageDecoderRegistry.shared.decoder(for: context)
        }
        pipelineConfig.imageCache = configuration.memoryCacheSizeLimitBytes > 0 ? imgCache : nil
        pipelineConfig.dataCachePolicy = .storeOriginalData
        // Cap concurrent image decoding operations to prevent RAM spikes on multi-core devices
        pipelineConfig.dataLoadingQueue.maxConcurrentOperationCount = 4
        pipelineConfig.imageDecodingQueue.maxConcurrentOperationCount = 2
        if configuration.diskCacheSizeLimitBytes > 0,
           let dataCache = try? DataCache(name: "com.blaze.cdn.nukecache.\(namespace)") {
            dataCache.sizeLimit = configuration.diskCacheSizeLimitBytes
            pipelineConfig.dataCache = dataCache
        } else {
            pipelineConfig.dataCache = nil
        }

        let pipelineDelegate: (any ImagePipeline.Delegate)? = BlazeNukePipelineDelegate(
            cacheKeyProvider: configuration.cacheKeyProvider
        )
        let pipeline = ImagePipeline(configuration: pipelineConfig, delegate: pipelineDelegate)
        self.imagePipeline = pipeline
        self.imagePrefetcher = ImagePrefetcher(
            pipeline: pipeline,
            destination: .diskCache,
            maxConcurrentRequestCount: configuration.maxConcurrentPrefetches
        )

        if configuration.enableAutomaticMemoryWarningPurge {
            self.memoryPressureMonitor = BlazeMemoryPressureMonitor(enabled: true) { [weak self] reason in
                self?.purgeInMemoryAssets(reason: reason)
            }
        } else {
            self.memoryPressureMonitor = nil
        }

        cdnIOQueue.async { [weak self] in
            self?.populateBinaryIndexFromDisk(expectedGeneration: initialGeneration)
        }
    }

    deinit {
        memoryPressureMonitor = nil
        session.invalidateAndCancel()
    }

    // MARK: - Testing Hooks

    internal func setConstrainedNetworkProviderForTesting(_ provider: @escaping @Sendable () -> Bool) {
        isConstrainedNetworkProviderLock.setValue(provider)
    }

    // MARK: - OOM Memory Purging

    /// Purges all in-memory cached assets (Nuke decoded `ImageCache`, active prefetcher tasks,
    /// `URLCache`, metric history, and offscreen `BlazeImage` bitmaps) without deleting disk caches.
    /// Automatically called when `UIApplication.didReceiveMemoryWarningNotification` or OS memory pressure fires.
    public func purgeInMemoryAssets(reason: BlazeMemoryPurgeReason = .manual) {
        imagePrefetcher.stopPrefetching()
        imageCache.removeAll()
        let metricTracker = metrics
        Task(priority: .utility) {
            await metricTracker.clear()
        }
        purgeCountLock.withLock { $0 += 1 }
        NotificationCenter.default.post(
            name: Self.didPurgeMemoryNotification,
            object: self,
            userInfo: ["reason": reason.rawValue]
        )
    }

    public var memoryPurgeCount: Int {
        purgeCountLock.value
    }

    // MARK: - Host Switching

    public var currentBaseURL: URL {
        hostManager.currentBaseURL
    }

    public func updateHost(_ host: String, scheme: String? = nil, port: Int? = nil) throws {
        try hostManager.updateHost(host, scheme: scheme, port: port)
    }

    public func updateBaseURL(_ url: URL) {
        hostManager.updateBaseURL(url)
    }

    // MARK: - URL & Header Resolution

    /// Builds a resolved CDN `URLRequest` with CDN-only isolated headers (never API headers).
    public func buildCDNURLRequest(
        url: URL,
        extraHeaders: BlazeHeaders = BlazeHeaders(),
        acceptHeader: String? = nil,
        priority: BlazeExecutionPriority? = nil
    ) -> URLRequest {
        var urlRequest = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: configuration.requestTimeout
        )
        urlRequest.httpMethod = BlazeHTTPMethod.get.rawValue
        let wantsHTTP3 = BlazeRuntimeSupport.resolvesHTTP3Capable(
            enableHTTP3: configuration.enableHTTP3,
            disableHTTP3OnSimulator: configuration.disableHTTP3OnSimulator,
            protocolClasses: configuration.protocolClasses
        )
        urlRequest.assumesHTTP3Capable = wantsHTTP3 && http3CooldownStore.isHTTP3Allowed(forHost: url.host)

        var isolated = configuration.headers
        if let userAgentProvider, isolated["User-Agent"] == nil {
            isolated.set("User-Agent", value: userAgentProvider.userAgentString())
        }
        if let acceptHeader, isolated["Accept"] == nil, extraHeaders["Accept"] == nil {
            isolated.set("Accept", value: acceptHeader)
        }
        isolated = isolated.merging(extraHeaders)
        isolated.apply(to: &urlRequest)

        if let priority,
           let mutable = (urlRequest as NSURLRequest).mutableCopy() as? NSMutableURLRequest {
            URLProtocol.setProperty(priority.wireTag, forKey: BlazeCDNRequestPropertyKey.executionPriority, in: mutable)
            return mutable as URLRequest
        }
        return urlRequest
    }

    internal static func httpHeaderFields(from request: URLRequest) -> [String: String] {
        request.allHTTPHeaderFields ?? [:]
    }

    // MARK: - HTTP/3 Cooldown Helpers (Test & Diagnostics Compatibility)

    internal static func isHTTP3Allowed(
        forHost host: String?,
        cooldownLock: BlazeLock<[String: ContinuousClock.Instant]>
    ) -> Bool {
        guard let host = host?.lowercased(), !host.isEmpty else { return true }
        let now = ContinuousClock.now
        return cooldownLock.withLock { map in
            guard let expiry = map[host] else { return true }
            if now >= expiry {
                map.removeValue(forKey: host)
                return true
            }
            return false
        }
    }

    internal static func recordHTTP3FallbackCooldown(
        forHost host: String?,
        cooldownLock: BlazeLock<[String: ContinuousClock.Instant]>,
        cooldownDuration: TimeInterval
    ) {
        guard cooldownDuration > 0, let host = host?.lowercased(), !host.isEmpty else { return }
        let now = ContinuousClock.now
        let expiry = now + .seconds(cooldownDuration)
        cooldownLock.withLock { map in
            if map.count >= 64 {
                map = map.filter { now < $0.value }
            }
            map[host] = expiry
        }
    }

    internal static func shouldTriggerHTTP3Fallback(_ error: Error) -> Bool {
        BlazeHTTP3CooldownStore.shouldTriggerFallback(error)
    }
}
