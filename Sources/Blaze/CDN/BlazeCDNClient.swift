import AVFoundation
import CryptoKit
import Foundation
import Nuke
import ObjectiveC
import UniformTypeIdentifiers

private enum BlazeCDNRequestPropertyKey {
    static let executionPriority = "com.blaze.cdn.executionPriority"
}

private extension BlazeExecutionPriority {
    var wireTag: String {
        switch self {
        case .background: return "background"
        case .utility: return "utility"
        case .userInitiated: return "userInitiated"
        case .high: return "high"
        }
    }

    init?(wireTag: String) {
        switch wireTag {
        case "background": self = .background
        case "utility": self = .utility
        case "userInitiated": self = .userInitiated
        case "high": self = .high
        default: return nil
        }
    }
}

/// Nuke pipeline delegate forwarding `cacheKeyProvider` overrides while preserving header and processor cache separation.
internal final class BlazeNukePipelineDelegate: ImagePipeline.Delegate, @unchecked Sendable {
    private let cacheKeyProvider: (@Sendable (URL) -> String)?

    init(cacheKeyProvider: (@Sendable (URL) -> String)? = nil) {
        self.cacheKeyProvider = cacheKeyProvider
    }

    func cacheKey(for request: ImageRequest, pipeline: ImagePipeline) -> String? {
        guard let url = request.url ?? request.urlRequest?.url else {
            return nil
        }
        let baseKey = cacheKeyProvider?(url) ?? url.absoluteString
        let headerSuffix = Self.headerCacheKeySuffix(from: request.urlRequest?.allHTTPHeaderFields)
        let processorSuffix = ImageProcessors.Composition(request.processors).identifier
        return "\(baseKey)\(headerSuffix)\(processorSuffix)"
    }

    private static func headerCacheKeySuffix(from headerFields: [String: String]?) -> String {
        guard let headerFields, !headerFields.isEmpty else { return "" }
        let ignoredHeaders: Set<String> = ["if-none-match", "if-modified-since", "accept", "user-agent"]
        let filtered = headerFields
            .filter { !ignoredHeaders.contains($0.key.lowercased()) }
            .sorted { $0.key.lowercased() < $1.key.lowercased() }
        guard !filtered.isEmpty else { return "" }
        let serialized = filtered.map { "\($0.key.lowercased())=\($0.value)" }.joined(separator: "\n")
        let digest = SHA256.hash(data: Data(serialized.utf8))
        return "|h:" + BlazeRuntimeSupport.sha256Hex(digest)
    }
}

/// Custom Nuke `DataLoading` adapter bridging `BlazeCDNClient`'s isolated `URLSession`,
/// per-request execution priority, and shared `BlazeResilientExecutor` into Nuke's `ImagePipeline`.
internal final class BlazeNukeDataLoader: DataLoading, @unchecked Sendable {
    private let defaultPriority: BlazeExecutionPriority
    private let executor: @Sendable (URLRequest, BlazeExecutionPriority) async throws -> (Data, HTTPURLResponse)

    init(
        defaultPriority: BlazeExecutionPriority,
        executor: @escaping @Sendable (URLRequest, BlazeExecutionPriority) async throws -> (Data, HTTPURLResponse)
    ) {
        self.defaultPriority = defaultPriority
        self.executor = executor
    }

    func loadData(
        with request: URLRequest,
        didReceiveData: @escaping @Sendable (Data, URLResponse) -> Void,
        completion: @escaping @Sendable ((any Error)?) -> Void
    ) -> any Nuke.Cancellable {
        let resolvedPriority: BlazeExecutionPriority
        if let raw = URLProtocol.property(forKey: BlazeCDNRequestPropertyKey.executionPriority, in: request) as? String,
           let parsed = BlazeExecutionPriority(wireTag: raw) {
            resolvedPriority = parsed
        } else {
            resolvedPriority = defaultPriority
        }

        let gate = CompletionGate(completion: completion)
        let task = Task(priority: resolvedPriority.taskPriority) { [executor] in
            do {
                try Task.checkCancellation()
                let (data, response) = try await executor(request, resolvedPriority)
                try Task.checkCancellation()
                if let completionHandler = gate.claimForSuccess() {
                    didReceiveData(data, response)
                    completionHandler(nil)
                }
            } catch is CancellationError {
                gate.finish(with: URLError(.cancelled))
            } catch {
                gate.finish(with: error)
            }
        }
        return TaskCancellable(task: task, gate: gate)
    }

    private final class CompletionGate: @unchecked Sendable {
        private struct State {
            var isFinished = false
            var completion: (@Sendable ((any Error)?) -> Void)?
        }

        private let stateLock: BlazeLock<State>

        init(completion: @escaping @Sendable ((any Error)?) -> Void) {
            self.stateLock = BlazeLock(State(isFinished: false, completion: completion))
        }

        func claimForSuccess() -> (@Sendable ((any Error)?) -> Void)? {
            stateLock.withLock { state in
                guard !state.isFinished else { return nil }
                state.isFinished = true
                let block = state.completion
                state.completion = nil
                return block
            }
        }

        func finish(with error: (any Error)?) {
            let block = stateLock.withLock { state -> (@Sendable ((any Error)?) -> Void)? in
                guard !state.isFinished else { return nil }
                state.isFinished = true
                let completion = state.completion
                state.completion = nil
                return completion
            }
            block?(error)
        }
    }

    private final class TaskCancellable: Nuke.Cancellable, @unchecked Sendable {
        private let task: Task<Void, Never>
        private let gate: CompletionGate

        init(task: Task<Void, Never>, gate: CompletionGate) {
            self.task = task
            self.gate = gate
        }

        func cancel() {
            task.cancel()
            gate.finish(with: URLError(.cancelled))
        }
    }
}

/// Dedicated, completely separate network layer for CDN media assets:
/// - Configured via segregated `BlazeCDNClientConfiguring` with all optional features OFF by default
/// - Own ephemeral `URLSession` and own isolated headers (zero header bleed from API `BlazeClient`)
/// - Shares `BlazeResilientExecutor` (DRY retry, `401` single-flight refresh, adapters, metrics, interceptors)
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

    internal let session: URLSession
    internal let trustDelegate: BlazeDefaultTrustDelegate
    private let executor: BlazeResilientExecutor
    internal let diskCacheDirectory: URL
    private let fileManager = FileManager.default
    private let ioQueue: DispatchQueue
    private let binaryCoalescer = BlazeInFlightCoalescer()
    private let purgeCountLock = BlazeLock(0)
    private let http3CooldownUntilByHost = BlazeLock<[String: ContinuousClock.Instant]>([:])
    private var memoryPressureMonitor: BlazeMemoryPressureMonitor?

    private struct BinaryIndexEntry: Sendable {
        let fileURL: URL
        var totalSize: Int
        var modifiedAt: Date
    }

    private struct BinaryIndexState: Sendable {
        var isPopulated = false
        var entries: [String: BinaryIndexEntry] = [:]
        var totalBytes: Int = 0
        var generation: UInt64 = 0
    }

    private let binaryIndexLock = BlazeLock<BinaryIndexState>(BinaryIndexState())
    private let binaryWriteEpochLock = BlazeLock<[String: UInt64]>([:])

    private struct CacheMetadata: Codable {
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

    private struct DownloadOutcome: Sendable {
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

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = configuration.requestTimeout
        sessionConfig.timeoutIntervalForResource = configuration.resourceTimeout
        sessionConfig.waitsForConnectivity = configuration.waitsForConnectivity
        sessionConfig.allowsConstrainedNetworkAccess = configuration.allowsConstrainedNetworkAccess
        if #available(iOS 26.1, *) {
            sessionConfig.allowsUltraConstrainedNetworkAccess = configuration.allowsUltraConstrainedNetworkAccess
        }
        sessionConfig.allowsExpensiveNetworkAccess = configuration.allowsExpensiveNetworkAccess
        sessionConfig.allowsCellularAccess = configuration.allowsCellularAccess
        sessionConfig.httpMaximumConnectionsPerHost = max(1, configuration.httpMaximumConnectionsPerHost)
        sessionConfig.httpAdditionalHeaders = nil
        sessionConfig.httpShouldSetCookies = false
        sessionConfig.httpCookieStorage = nil
        // Disable URLCache so image bytes are never double-cached on disk.
        sessionConfig.urlCache = nil
        if let protocolClasses = configuration.protocolClasses {
            sessionConfig.protocolClasses = protocolClasses
        }
        configuration.urlSessionConfigurationModifier?(sessionConfig)

        let delegate = BlazeDefaultTrustDelegate(
            redirectPolicy: configuration.redirectPolicy,
            redirectHandler: configuration.redirectHandler,
            additionalSensitiveRedirectHeaders: configuration.additionalSensitiveRedirectHeaders,
            authenticationChallengeHandler: configuration.authenticationChallengeHandler,
            captureBackendErrorBody: false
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
            redactedQueryParameters: configuration.redactedQueryParameters,
            metricsTracker: resolvedMetrics
        )
        self.executor = resilientExecutor

        let namespace = Self.sanitizedNamespace(configuration.diskCacheNamespace)
        let cdnIOQueue = DispatchQueue(label: "com.blaze.cdn.diskio.\(namespace)")
        self.ioQueue = cdnIOQueue

        let imgCache = ImageCache()
        imgCache.costLimit = configuration.memoryCacheSizeLimitBytes
        self.imageCache = imgCache

        let cacheRoot = BlazeAPIDiskCache.resolveCacheRoot(
            preferred: fileManager.urls(for: .cachesDirectory, in: .userDomainMask),
            fallback: fileManager.temporaryDirectory
        )
        let cdnCacheRoot = cacheRoot.appendingPathComponent("BlazeCDNAssets", isDirectory: true)
        let dir = cdnCacheRoot.appendingPathComponent(namespace, isDirectory: true)
        self.diskCacheDirectory = dir
        let initialGeneration = binaryIndexLock.value.generation
        cdnIOQueue.async {
            let fm = FileManager.default
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            Self.excludeDirectoryFromBackup(dir)
            Self.cleanupOrphanedEntries(in: dir, parentDirectory: cdnCacheRoot, fileManager: fm)
        }

        let cooldownLock = self.http3CooldownUntilByHost
        let http3CooldownDuration = configuration.http3FallbackCooldown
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
                    let (data, response, rawMetrics) = try await Self.performWithHTTP3Fallback(
                        adapted,
                        cooldownLock: cooldownLock,
                        cooldownDuration: http3CooldownDuration
                    ) { wireRequest in
                        try await Self.executeSingleDataTask(
                            wireRequest,
                            priority: reqPriority,
                            session: cdnSession,
                            delegate: delegate
                        )
                    }
                    let headers = BlazeHeaderExtractor.extract(from: response)
                    if (200..<300).contains(response.statusCode) {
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

    /// Builds a resolved CDN image URL incorporating OS-dependent format (`avif` on iOS 18+, `webp` below),
    /// size bucketing, quality bucket, and sorted query params (dropping empty key/value pairs).
    public func resolvedImageURLAndBucket(
        for request: BlazeCDNImageRequest
    ) throws -> (url: URL, format: BlazeImageFormat, bucketedWidth: Int?, bucketedHeight: Int?) {
        let baseURL = try hostManager.resolveBaseURL(
            baseURLOverride: nil,
            hostOverride: request.hostOverride
        )
        let format = request.formatOverride ?? BlazeImageFormat.preferredForCurrentOS
        let policy = configuration.bucketPolicy

        let bucketW = request.targetPixelSize.flatMap { policy.bucketedDimension(for: $0.width) }
        let bucketH = request.targetPixelSize.flatMap { policy.bucketedDimension(for: $0.height) }

        var builder = request.query
            .setting(policy.formatQueryKey, format.queryValue)
            .setting(policy.qualityQueryKey, String(request.qualityOverride ?? policy.defaultQuality))

        if let bucketW {
            builder = builder.setting(policy.widthQueryKey, String(bucketW))
        }
        if let bucketH {
            builder = builder.setting(policy.heightQueryKey, String(bucketH))
        }

        let url = try builder.buildURL(baseURL: baseURL, relativePath: request.path)
        return (url, format, bucketW, bucketH)
    }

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
        urlRequest.assumesHTTP3Capable = wantsHTTP3 && Self.isHTTP3Allowed(
            forHost: url.host,
            cooldownLock: http3CooldownUntilByHost
        )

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

    public func makeNukeImageRequest(for request: BlazeCDNImageRequest) throws -> (
        nukeRequest: ImageRequest,
        format: BlazeImageFormat,
        bucketedWidth: Int?,
        bucketedHeight: Int?
    ) {
        let resolved = try resolvedImageURLAndBucket(for: request)
        let resolvedPriority = request.priority ?? configuration.defaultExecutionPriority
        let urlRequest = buildCDNURLRequest(
            url: resolved.url,
            extraHeaders: request.headers,
            acceptHeader: resolved.format.acceptHeader,
            priority: resolvedPriority
        )
        let processors: [any ImageProcessing]
        if request.downsampleToTargetSize,
           let targetSize = request.targetPixelSize,
           targetSize.width > 0,
           targetSize.height > 0 {
            let resizeTarget: CGSize
            if configuration.bucketPolicy.enabled,
               let bucketW = resolved.bucketedWidth,
               let bucketH = resolved.bucketedHeight {
                resizeTarget = CGSize(width: CGFloat(bucketW), height: CGFloat(bucketH))
            } else {
                resizeTarget = targetSize
            }
            processors = [ImageProcessors.Resize(size: resizeTarget, unit: .pixels, upscale: false)]
        } else {
            processors = []
        }
        let nukeRequest = ImageRequest(
            urlRequest: urlRequest,
            processors: processors,
            priority: resolvedPriority.nukePriority
        )
        return (nukeRequest, resolved.format, resolved.bucketedWidth, resolved.bucketedHeight)
    }

    // MARK: - Image & GIF Layer (Nuke)

    /// Loads an image through Nuke using AVIF on iOS 18+ and WebP below iOS 18, with bucketing and query params.
    public func loadImage(_ request: BlazeCDNImageRequest) async throws -> BlazeImageResult {
        let priority = request.priority ?? configuration.defaultExecutionPriority
        return try await Self.runDetached(priority: priority) { [self] in
            let prepared = try self.makeNukeImageRequest(for: request)
            let endpoint = BlazeRuntimeSupport.targetEndpoint(
                for: prepared.nukeRequest.urlRequest,
                fallbackBaseURL: self.configuration.baseURL
            )
            do {
                let imageResponse = try await self.imagePipeline.imageTask(with: prepared.nukeRequest).response
                return BlazeImageResult(
                    image: imageResponse.container.image,
                    resolvedURL: endpoint.url,
                    selectedFormat: prepared.format,
                    bucketedSize: (prepared.bucketedWidth, prepared.bucketedHeight),
                    assetType: imageResponse.container.type,
                    data: imageResponse.container.data,
                    isCacheHit: imageResponse.cacheType != nil
                )
            } catch {
                throw BlazeError.classify(error)
            }
        }
    }

    /// Loads an animated `.gif` via Nuke's `ImagePipeline`, returning both preview `PlatformImage` and full GIF `Data`.
    public func loadGIF(
        path: String,
        query: BlazeQueryBuilder = BlazeQueryBuilder(),
        headers: BlazeHeaders = BlazeHeaders(),
        hostOverride: String? = nil,
        priority: BlazeExecutionPriority? = nil
    ) async throws -> BlazeGIFResult {
        let resolvedPriority = priority ?? configuration.defaultExecutionPriority
        return try await Self.runDetached(priority: resolvedPriority) { [self] in
            let baseURL = try self.hostManager.resolveBaseURL(baseURLOverride: nil, hostOverride: hostOverride)
            let url = try query.buildURL(baseURL: baseURL, relativePath: path)
            let urlRequest = self.buildCDNURLRequest(
                url: url,
                extraHeaders: headers,
                acceptHeader: "image/gif,image/*;q=0.8",
                priority: resolvedPriority
            )
            let nukeRequest = ImageRequest(urlRequest: urlRequest, priority: resolvedPriority.nukePriority)
            do {
                let imageResponse = try await self.imagePipeline.imageTask(with: nukeRequest).response
                let resolvedData: Data
                if let attached = imageResponse.container.data {
                    resolvedData = attached
                } else {
                    resolvedData = try await self.imagePipeline.data(for: nukeRequest).0
                }
                return BlazeGIFResult(
                    previewImage: imageResponse.container.image,
                    gifData: resolvedData,
                    resolvedURL: url,
                    isCacheHit: imageResponse.cacheType != nil
                )
            } catch {
                throw BlazeError.classify(error)
            }
        }
    }

    // MARK: - MP4 (H.264 / avc1), MP3 & Document Layer (Disk-Streamed)

    /// Resolves the H.264 MP4 URL and creates a header-isolated `AVURLAsset`.
    public func makeMP4AVURLAsset(for request: BlazeMP4AssetRequest) throws -> (url: URL, asset: AVURLAsset) {
        let baseURL = try hostManager.resolveBaseURL(baseURLOverride: nil, hostOverride: request.hostOverride)
        let query = request.query.setting(configuration.mp4CodecQueryKey, request.codec.queryValue)
        let url = try query.buildURL(baseURL: baseURL, relativePath: request.path)
        let urlRequest = buildCDNURLRequest(
            url: url,
            extraHeaders: request.headers,
            acceptHeader: "video/mp4",
            priority: request.priority ?? configuration.defaultExecutionPriority
        )
        let headerFields = Self.httpHeaderFields(from: urlRequest)
        let avAsset = AVURLAsset(url: url, options: [
            "AVURLAssetHTTPHeaderFieldsKey": headerFields
        ])
        return (url, avAsset)
    }

    /// Creates a streaming `AVURLAsset` whose network/byte-range fetches flow through `BlazeCDNClient`'s
    /// `URLSession` (`BlazeDefaultTrustDelegate`), `requestAdapters`, `401` single-flight refresh, and HTTP/3 fallback.
    public func makePinningAwareMP4Asset(for request: BlazeMP4AssetRequest) throws -> BlazePinningAwareMP4Asset {
        let baseURL = try hostManager.resolveBaseURL(baseURLOverride: nil, hostOverride: request.hostOverride)
        let query = request.query.setting(configuration.mp4CodecQueryKey, request.codec.queryValue)
        let url = try query.buildURL(baseURL: baseURL, relativePath: request.path)
        let priority = request.priority ?? configuration.defaultExecutionPriority
        guard let rewrittenURL = Self.rewrittenStreamingSchemeURL(for: url) else {
            let fallback = try makeMP4AVURLAsset(for: request)
            let noop = BlazeAVAssetResourceLoaderDelegate(
                executor: executor,
                session: session,
                trustDelegate: trustDelegate,
                cooldownLock: http3CooldownUntilByHost,
                http3CooldownDuration: configuration.http3FallbackCooldown,
                defaultPriority: priority,
                enableHTTP3: configuration.enableHTTP3,
                disableHTTP3OnSimulator: configuration.disableHTTP3OnSimulator,
                protocolClasses: configuration.protocolClasses,
                baseHeaders: configuration.headers,
                extraHeaders: request.headers,
                userAgentProvider: userAgentProvider
            )
            return BlazePinningAwareMP4Asset(resolvedURL: fallback.url, asset: fallback.asset, resourceLoaderDelegate: noop)
        }
        let resourceDelegate = BlazeAVAssetResourceLoaderDelegate(
            executor: executor,
            session: session,
            trustDelegate: trustDelegate,
            cooldownLock: http3CooldownUntilByHost,
            http3CooldownDuration: configuration.http3FallbackCooldown,
            defaultPriority: priority,
            enableHTTP3: configuration.enableHTTP3,
            disableHTTP3OnSimulator: configuration.disableHTTP3OnSimulator,
            protocolClasses: configuration.protocolClasses,
            baseHeaders: configuration.headers,
            extraHeaders: request.headers,
            userAgentProvider: userAgentProvider
        )
        let avAsset = AVURLAsset(url: rewrittenURL)
        avAsset.resourceLoader.setDelegate(resourceDelegate, queue: resourceDelegate.loaderQueue)
        objc_setAssociatedObject(
            avAsset,
            &BlazeAVAssetResourceLoaderAssociationKey.key,
            resourceDelegate,
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )
        return BlazePinningAwareMP4Asset(
            resolvedURL: url,
            asset: avAsset,
            resourceLoaderDelegate: resourceDelegate
        )
    }

    /// Downloads/caches an `.mp4` asset directly to disk via `URLSessionDownloadTask` (zero heap buffering),
    /// enforcing H.264 (`avc1`) codec selection and optionally reading cached bytes into memory (`nil` when `loadDataIntoMemory == false`).
    public func loadMP4(
        _ request: BlazeMP4AssetRequest,
        downloadToDisk: Bool = true
    ) async throws -> BlazeMP4AssetResult {
        let priority = request.priority ?? configuration.defaultExecutionPriority
        return try await Self.runDetached(priority: priority) { [self] in
            let prepared = try self.makeMP4AVURLAsset(for: request)
            let baseRequest = self.buildCDNURLRequest(
                url: prepared.url,
                extraHeaders: request.headers,
                acceptHeader: "video/mp4",
                priority: priority
            )
            guard downloadToDisk else {
                let adapted = try await self.executor.adaptRequest(
                    baseRequest,
                    requestID: UUID(),
                    method: .get,
                    attempt: 0
                )
                let endpoint = BlazeRuntimeSupport.targetEndpoint(for: adapted, fallbackBaseURL: prepared.url)
                let streamAsset = AVURLAsset(url: endpoint.url, options: [
                    "AVURLAssetHTTPHeaderFieldsKey": Self.httpHeaderFields(from: adapted)
                ])
                let hasH264 = request.inspectCodec
                    ? await BlazeMP4AssetResult.inspectH264Codec(in: streamAsset)
                    : false
                return BlazeMP4AssetResult(
                    resolvedURL: endpoint.url,
                    localURL: nil,
                    avAsset: streamAsset,
                    usesH264Codec: hasH264,
                    data: nil,
                    isCacheHit: false
                )
            }

            let isolationHeaders = self.configuration.headers.merging(request.headers)
            let (localURL, cacheHit) = try await self.fetchAndCacheBinaryToDisk(
                urlRequest: baseRequest,
                isolationHeaders: isolationHeaders,
                fileExtension: "mp4",
                cachePolicy: request.cachePolicy ?? self.configuration.defaultCachePolicy,
                priority: priority
            )
            let localAsset = AVURLAsset(url: localURL)
            let hasH264 = request.inspectCodec
                ? await BlazeMP4AssetResult.inspectH264Codec(in: localAsset)
                : false
            let loadedData = request.loadDataIntoMemory
                ? await Self.readOptionalDiskDataAsync(at: localURL, loadIntoMemory: true)
                : nil
            return BlazeMP4AssetResult(
                resolvedURL: prepared.url,
                localURL: localURL,
                avAsset: localAsset,
                usesH264Codec: hasH264,
                data: loadedData,
                isCacheHit: cacheHit
            )
        }
    }

    /// Streams an `.mp3` audio asset directly to disk via `URLSessionDownloadTask` and optionally loads cached bytes into memory.
    public func loadMP3(_ request: BlazeMP3AssetRequest) async throws -> BlazeMP3AssetResult {
        let priority = request.priority ?? configuration.defaultExecutionPriority
        return try await Self.runDetached(priority: priority) { [self] in
            let baseURL = try self.hostManager.resolveBaseURL(baseURLOverride: nil, hostOverride: request.hostOverride)
            let url = try request.query.buildURL(baseURL: baseURL, relativePath: request.path)
            let urlRequest = self.buildCDNURLRequest(
                url: url,
                extraHeaders: request.headers,
                acceptHeader: "audio/mpeg,audio/*;q=0.8",
                priority: priority
            )
            let isolationHeaders = self.configuration.headers.merging(request.headers)
            let (localURL, cacheHit) = try await self.fetchAndCacheBinaryToDisk(
                urlRequest: urlRequest,
                isolationHeaders: isolationHeaders,
                fileExtension: "mp3",
                cachePolicy: request.cachePolicy ?? self.configuration.defaultCachePolicy,
                priority: priority
            )
            let loadedData = await Self.readOptionalDiskDataAsync(at: localURL, loadIntoMemory: request.loadDataIntoMemory)
            return BlazeMP3AssetResult(
                resolvedURL: url,
                localURL: localURL,
                avAsset: AVURLAsset(url: localURL),
                data: loadedData,
                isCacheHit: cacheHit
            )
        }
    }

    /// Streams a `.pdf` or document asset (`BlazeDocumentType`) directly to disk via `URLSessionDownloadTask`.
    public func loadDocument(_ request: BlazeDocumentRequest) async throws -> BlazeDocumentResult {
        let priority = request.priority ?? configuration.defaultExecutionPriority
        return try await Self.runDetached(priority: priority) { [self] in
            let baseURL = try self.hostManager.resolveBaseURL(baseURLOverride: nil, hostOverride: request.hostOverride)
            let url = try request.query.buildURL(baseURL: baseURL, relativePath: request.path)
            let urlRequest = self.buildCDNURLRequest(
                url: url,
                extraHeaders: request.headers,
                acceptHeader: "\(request.documentType.mimeType),application/octet-stream;q=0.8",
                priority: priority
            )
            let isolationHeaders = self.configuration.headers.merging(request.headers)
            let (localURL, cacheHit) = try await self.fetchAndCacheBinaryToDisk(
                urlRequest: urlRequest,
                isolationHeaders: isolationHeaders,
                fileExtension: request.documentType.fileExtension,
                cachePolicy: request.cachePolicy ?? self.configuration.defaultCachePolicy,
                priority: priority
            )
            let loadedData = await Self.readOptionalDiskDataAsync(at: localURL, loadIntoMemory: request.loadDataIntoMemory)
            return BlazeDocumentResult(
                resolvedURL: url,
                localURL: localURL,
                documentType: request.documentType,
                data: loadedData,
                isCacheHit: cacheHit
            )
        }
    }

    // MARK: - Cache Helpers & LRU Pruning

    public func clearCaches() {
        purgeInMemoryAssets(reason: .manual)
        imagePipeline.cache.removeAll()
        binaryIndexLock.withLock { state in
            state.entries.removeAll()
            state.totalBytes = 0
            state.isPopulated = true
            state.generation &+= 1
        }
        ioQueue.async {
            self.performClearBinaryCacheOnIOQueue()
        }
    }

    public func clearCachesAsync() async {
        purgeInMemoryAssets(reason: .manual)
        imagePipeline.cache.removeAll()
        binaryIndexLock.withLock { state in
            state.entries.removeAll()
            state.totalBytes = 0
            state.isPopulated = true
            state.generation &+= 1
        }
        await withCheckedContinuation { continuation in
            ioQueue.async {
                self.performClearBinaryCacheOnIOQueue()
                continuation.resume()
            }
        }
    }

    private func performClearBinaryCacheOnIOQueue() {
        let dir = diskCacheDirectory
        let fm = fileManager
        let trashURL = dir.deletingLastPathComponent()
            .appendingPathComponent(".trash-\(UUID().uuidString)", isDirectory: true)
        if fm.fileExists(atPath: dir.path) {
            if (try? fm.moveItem(at: dir, to: trashURL)) == nil {
                for item in diskCacheEntries(includingPropertiesForKeys: nil) {
                    try? fm.removeItem(at: item)
                }
            }
        }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        Self.excludeDirectoryFromBackup(dir)
        DispatchQueue.global(qos: .utility).async {
            let backgroundFM = FileManager.default
            if backgroundFM.fileExists(atPath: trashURL.path) {
                try? backgroundFM.removeItem(at: trashURL)
            }
        }
    }

    public func binaryDiskCacheUsageBytes() -> Int {
        guard fileManager.fileExists(atPath: diskCacheDirectory.path) else {
            binaryIndexLock.withLock { state in
                state.entries.removeAll()
                state.totalBytes = 0
                state.isPopulated = true
            }
            return 0
        }
        let snapshot = binaryIndexLock.value
        if snapshot.isPopulated {
            return snapshot.totalBytes
        }
        return ioQueue.sync {
            let gen = binaryIndexLock.value.generation
            if !binaryIndexLock.value.isPopulated {
                populateBinaryIndexFromDisk(expectedGeneration: gen)
            }
            return binaryIndexLock.value.totalBytes
        }
    }

    public func binaryDiskCacheUsageBytesAsync() async -> Int {
        guard fileManager.fileExists(atPath: diskCacheDirectory.path) else {
            binaryIndexLock.withLock { state in
                state.entries.removeAll()
                state.totalBytes = 0
                state.isPopulated = true
            }
            return 0
        }
        let snapshot = binaryIndexLock.value
        if snapshot.isPopulated {
            return snapshot.totalBytes
        }
        return await withCheckedContinuation { continuation in
            ioQueue.async {
                let gen = self.binaryIndexLock.value.generation
                if !self.binaryIndexLock.value.isPopulated {
                    self.populateBinaryIndexFromDisk(expectedGeneration: gen)
                }
                continuation.resume(returning: self.binaryIndexLock.value.totalBytes)
            }
        }
    }

    private func populateBinaryIndexFromDisk(expectedGeneration: UInt64) {
        let items = diskCacheEntries(includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])
        var grouped: [String: (fileURL: URL?, size: Int, modifiedAt: Date)] = [:]
        for item in items {
            let name = item.lastPathComponent
            if name.hasPrefix(".staging-") || name.hasPrefix(".trash-") { continue }
            let attrs = BlazeRuntimeSupport.diskEntryAttributes(for: item)
            if item.pathExtension == "meta" {
                let assetKey = item.deletingPathExtension().lastPathComponent
                var current = grouped[assetKey] ?? (nil, 0, .distantPast)
                current.size += attrs.size
                grouped[assetKey] = current
            } else {
                let assetKey = name
                var current = grouped[assetKey] ?? (item, 0, attrs.modifiedAt)
                current.fileURL = item
                current.size += attrs.size
                current.modifiedAt = attrs.modifiedAt
                grouped[assetKey] = current
            }
        }

        var built: [String: BinaryIndexEntry] = [:]
        var total = 0
        for (key, info) in grouped {
            guard let fileURL = info.fileURL else { continue }
            built[key] = BinaryIndexEntry(fileURL: fileURL, totalSize: info.size, modifiedAt: info.modifiedAt)
            total += info.size
        }

        binaryIndexLock.withLock { state in
            guard state.generation == expectedGeneration else { return }
            for (key, entry) in built where state.entries[key] == nil {
                state.entries[key] = entry
                state.totalBytes += entry.totalSize
            }
            state.isPopulated = true
        }
    }

    private func diskCacheEntries(includingPropertiesForKeys keys: [URLResourceKey]?) -> [URL] {
        (try? fileManager.contentsOfDirectory(
            at: diskCacheDirectory,
            includingPropertiesForKeys: keys
        )) ?? []
    }

    internal func cachedFileURL(
        for url: URL,
        headers: BlazeHeaders = BlazeHeaders(),
        fileExtension: String
    ) -> URL {
        var keySource = configuration.cacheKeyProvider?(url) ?? url.absoluteString
        let sortedHeaders = headers.dictionary
            .sorted { $0.key.lowercased() < $1.key.lowercased() }
        if !sortedHeaders.isEmpty {
            let serialized = sortedHeaders
                .map { "\($0.key.lowercased())=\($0.value)" }
                .joined(separator: "\n")
            keySource += "|headers:\(serialized)"
        }
        let digest = SHA256.hash(data: Data(keySource.utf8))
        let hex = BlazeRuntimeSupport.sha256Hex(digest)
        return diskCacheDirectory.appendingPathComponent("\(hex).\(fileExtension)")
    }

    private func metadataFileURL(for assetURL: URL) -> URL {
        assetURL.appendingPathExtension("meta")
    }

    private func readMetadata(for assetURL: URL) -> CacheMetadata? {
        guard let data = try? Data(contentsOf: metadataFileURL(for: assetURL)) else { return nil }
        return try? JSONDecoder().decode(CacheMetadata.self, from: data)
    }

    private func writeMetadata(_ metadata: CacheMetadata, for assetURL: URL) {
        if let data = try? JSONEncoder().encode(metadata) {
            try? data.write(to: metadataFileURL(for: assetURL), options: [.atomic])
        }
    }

    private func touchFile(_ url: URL) {
        try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    private func performIO<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            ioQueue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func excludeDirectoryFromBackup(_ directory: URL) {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableDir = directory
        try? mutableDir.setResourceValues(values)
    }

    private static func cleanupOrphanedEntries(
        in directory: URL,
        parentDirectory: URL,
        fileManager: FileManager
    ) {
        if let dirItems = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for item in dirItems {
                let name = item.lastPathComponent
                if name.hasPrefix(".staging-") || name.hasPrefix(".trash-") {
                    try? fileManager.removeItem(at: item)
                }
            }
        }
        if let parentItems = try? fileManager.contentsOfDirectory(at: parentDirectory, includingPropertiesForKeys: nil) {
            for item in parentItems where item.lastPathComponent.hasPrefix(".trash-") {
                try? fileManager.removeItem(at: item)
            }
        }
    }

    /// Evicts least-recently-used binary files and `.meta` sidecars so disk usage stays within `diskCacheSizeLimitBytes`.
    internal func pruneBinaryDiskCacheIfNeeded(excluding keepFile: URL) {
        let limit = configuration.diskCacheSizeLimitBytes
        guard limit > 0 else { return }

        if !binaryIndexLock.value.isPopulated {
            populateBinaryIndexFromDisk(expectedGeneration: binaryIndexLock.value.generation)
        }

        let sortedCandidates: [BinaryIndexEntry]? = binaryIndexLock.withLock { state in
            guard state.totalBytes > limit else { return nil }
            return state.entries.values.sorted { $0.modifiedAt < $1.modifiedAt }
        }
        guard let sortedCandidates else { return }

        var remainingBytes = binaryIndexLock.value.totalBytes
        var evictedKeys: [String] = []
        for entry in sortedCandidates where remainingBytes > limit {
            if entry.fileURL == keepFile { continue }
            let metaURL = metadataFileURL(for: entry.fileURL)
            try? fileManager.removeItem(at: entry.fileURL)
            try? fileManager.removeItem(at: metaURL)
            remainingBytes = max(0, remainingBytes - entry.totalSize)
            evictedKeys.append(entry.fileURL.lastPathComponent)
        }

        if !evictedKeys.isEmpty {
            binaryIndexLock.withLock { state in
                for key in evictedKeys {
                    if let removed = state.entries.removeValue(forKey: key) {
                        state.totalBytes = max(0, state.totalBytes - removed.totalSize)
                    }
                }
            }
        }
    }

    private func recordBinaryIndexUpdate(for targetFile: URL, modifiedAt: Date) {
        let key = targetFile.lastPathComponent
        let fileSize = BlazeRuntimeSupport.diskEntrySize(for: targetFile)
        let metaSize = BlazeRuntimeSupport.diskEntrySize(for: metadataFileURL(for: targetFile))
        let combined = fileSize + metaSize
        binaryIndexLock.withLock { state in
            if let existing = state.entries[key] {
                state.totalBytes = max(0, state.totalBytes - existing.totalSize)
            }
            state.entries[key] = BinaryIndexEntry(fileURL: targetFile, totalSize: combined, modifiedAt: modifiedAt)
            state.totalBytes += combined
            state.isPopulated = true
        }
    }

    internal func fetchAndCacheBinaryToDisk(
        urlRequest: URLRequest,
        isolationHeaders: BlazeHeaders = BlazeHeaders(),
        fileExtension: String,
        cachePolicy: BlazeCDNCachePolicy,
        priority: BlazeExecutionPriority
    ) async throws -> (URL, Bool) {
        guard let url = urlRequest.url else {
            throw BlazeError.invalidURL("Missing CDN request URL")
        }

        let cachingEnabled = configuration.diskCacheSizeLimitBytes > 0
        let targetFile = cachedFileURL(for: url, headers: isolationHeaders, fileExtension: fileExtension)
        let cachedMetadata: CacheMetadata?
        if cachingEnabled {
            let key = targetFile.lastPathComponent
            let fastMiss = binaryIndexLock.withLock { state in
                state.isPopulated && state.entries[key] == nil
            }
            if fastMiss {
                cachedMetadata = nil
            } else {
                cachedMetadata = try await performIO { [self] in
                    guard self.fileManager.fileExists(atPath: targetFile.path) else {
                        return nil
                    }
                    let meta = self.readMetadata(for: targetFile) ?? CacheMetadata(cachedAt: Date.distantPast, etag: nil)
                    guard meta.isCacheable != false else {
                        return nil
                    }
                    let touchDate = Date()
                    let shouldTouchDisk = self.binaryIndexLock.withLock { state -> Bool in
                        let previous = state.entries[key]?.modifiedAt
                        state.entries[key]?.modifiedAt = touchDate
                        return previous.map { touchDate.timeIntervalSince($0) >= 60 } ?? true
                    }
                    if shouldTouchDisk {
                        self.ioQueue.async {
                            self.touchFile(targetFile)
                        }
                    }
                    return meta
                }
            }
        } else {
            cachedMetadata = nil
        }

        var outboundRequest = urlRequest
        if cachingEnabled {
            switch cachePolicy {
            case .returnCacheDataElseLoad(let maxAge):
                if let metadata = cachedMetadata, metadata.isFresh(clientMaxAge: maxAge) {
                    return (targetFile, true)
                }
            case .reloadIgnoringCache:
                break
            case .revalidateETag:
                if let metadata = cachedMetadata,
                   let etag = metadata.etag,
                   !etag.isEmpty {
                    outboundRequest.setValue(etag, forHTTPHeaderField: "If-None-Match")
                }
            }
        }

        let isReloadIgnoringCache = (cachePolicy == .reloadIgnoringCache)
        let requestSnapshot = outboundRequest
        let allow304 = cachingEnabled && cachePolicy == .revalidateETag && cachedMetadata != nil
        let performDownload: @Sendable () async throws -> (URL, Bool) = { [self] in
            let targetKey = targetFile.path
            let startEpoch = self.binaryWriteEpochLock.withLock { epochs -> UInt64 in
                if isReloadIgnoringCache {
                    let next = (epochs[targetKey] ?? 0) &+ 1
                    epochs[targetKey] = next
                    return next
                }
                return epochs[targetKey] ?? 0
            }

            let stagingURL = self.diskCacheDirectory.appendingPathComponent(".staging-\(UUID().uuidString).\(fileExtension)")
            defer {
                if self.fileManager.fileExists(atPath: stagingURL.path) {
                    try? self.fileManager.removeItem(at: stagingURL)
                }
            }

            let downloadOutcome = try await self.executeResilientDownload(
                requestSnapshot,
                destinationURL: stagingURL,
                priority: priority,
                allow304: allow304
            )

            if downloadOutcome.wasNotModified, let previous = cachedMetadata {
                let revalidatedAt = Date()
                let has304Directives = downloadOutcome.headers["Cache-Control"] != nil
                    || downloadOutcome.headers["Expires"] != nil
                    || downloadOutcome.headers["Age"] != nil
                    || downloadOutcome.headers["Pragma"] != nil
                let refreshedPolicy = has304Directives
                    ? BlazeHTTPCacheEvaluator.evaluateStoragePolicy(
                        headers: downloadOutcome.headers,
                        statusCode: 200,
                        allowConditionalRevalidation: true,
                        now: revalidatedAt
                    )
                    : nil
                try await self.performIO { [self] in
                    let latestEpoch = self.binaryWriteEpochLock.value[targetKey] ?? 0
                    if !isReloadIgnoringCache,
                       latestEpoch != startEpoch,
                       self.fileManager.fileExists(atPath: targetFile.path) {
                        return
                    }
                    let newETag = downloadOutcome.headers["ETag"] ?? previous.etag
                    let meta = CacheMetadata(
                        cachedAt: revalidatedAt,
                        etag: newETag,
                        isCacheable: nil,
                        mustRevalidate: (refreshedPolicy?.mustRevalidate ?? previous.mustRevalidate) == true ? true : nil,
                        freshUntil: refreshedPolicy?.freshUntil ?? previous.freshUntil,
                        initialAge: refreshedPolicy?.initialAge
                    )
                    self.writeMetadata(meta, for: targetFile)
                    self.recordBinaryIndexUpdate(for: targetFile, modifiedAt: revalidatedAt)
                    self.ioQueue.async {
                        self.touchFile(targetFile)
                    }
                }
                return (targetFile, true)
            }

            let now = Date()
            let storagePolicy = BlazeHTTPCacheEvaluator.evaluateStoragePolicy(
                headers: downloadOutcome.headers,
                statusCode: downloadOutcome.statusCode,
                allowConditionalRevalidation: cachePolicy == .revalidateETag,
                now: now
            )

            try await self.performIO { [self] in
                let latestEpoch = self.binaryWriteEpochLock.value[targetKey] ?? 0
                if !isReloadIgnoringCache,
                   latestEpoch != startEpoch,
                   self.fileManager.fileExists(atPath: targetFile.path) {
                    return
                }
                try self.fileManager.createDirectory(at: self.diskCacheDirectory, withIntermediateDirectories: true)
                Self.excludeDirectoryFromBackup(self.diskCacheDirectory)
                try BlazeDefaultTrustDelegate.moveDownloadedFile(from: stagingURL, to: targetFile)
                if cachingEnabled {
                    if !storagePolicy.isCacheable {
                        self.writeMetadata(
                            CacheMetadata(
                                cachedAt: Date.distantPast,
                                etag: nil,
                                isCacheable: false
                            ),
                            for: targetFile
                        )
                    } else {
                        let etag = downloadOutcome.headers["ETag"]
                        self.writeMetadata(
                            CacheMetadata(
                                cachedAt: now,
                                etag: etag,
                                isCacheable: nil,
                                mustRevalidate: storagePolicy.mustRevalidate ? true : nil,
                                freshUntil: storagePolicy.freshUntil,
                                initialAge: storagePolicy.initialAge
                            ),
                            for: targetFile
                        )
                    }
                    self.recordBinaryIndexUpdate(for: targetFile, modifiedAt: now)
                    self.pruneBinaryDiskCacheIfNeeded(excluding: targetFile)
                } else {
                    self.recordBinaryIndexUpdate(for: targetFile, modifiedAt: now)
                }
            }
            return (targetFile, false)
        }

        let coalescerKey = isReloadIgnoringCache ? "\(targetFile.path)#reload" : targetFile.path
        return try await binaryCoalescer.run(
            key: coalescerKey,
            priority: priority.taskPriority,
            operation: performDownload
        )
    }

    // MARK: - Resilient CDN Execution (Shared Executor)

    private func executeResilientDownload(
        _ baseRequest: URLRequest,
        destinationURL: URL,
        priority: BlazeExecutionPriority,
        allow304: Bool
    ) async throws -> DownloadOutcome {
        let requestID = UUID()
        let endpoint = BlazeRuntimeSupport.targetEndpoint(for: baseRequest, fallbackBaseURL: configuration.baseURL)
        let cdnSession = self.session
        let delegate = self.trustDelegate
        let cooldownLock = self.http3CooldownUntilByHost
        let http3CooldownDuration = configuration.http3FallbackCooldown

        do {
            let result = try await executor.execute(
                requestID: requestID,
                method: .get,
                baseRequest: baseRequest,
                allowsRetry: true,
                allow304: allow304,
                captureBackendErrorBody: false
            ) { adapted in
                do {
                    let dlResult = try await Self.performWithHTTP3Fallback(
                        adapted,
                        cooldownLock: cooldownLock,
                        cooldownDuration: http3CooldownDuration
                    ) { wireRequest in
                        try await Self.executeSingleDownloadTask(
                            wireRequest,
                            requestID: requestID,
                            destinationURL: destinationURL,
                            priority: priority,
                            session: cdnSession,
                            delegate: delegate
                        )
                    }
                    return .success(
                        dlResult.headers,
                        statusCode: dlResult.statusCode,
                        headers: dlResult.headers,
                        metrics: nil
                    )
                } catch BlazeError.backendFailure(let statusCode, let responseHeaders, let bodyData) {
                    return .httpStatus(
                        statusCode: statusCode,
                        headers: responseHeaders,
                        bodyData: bodyData,
                        metrics: nil
                    )
                }
            }

            _ = await executor.recordSuccess(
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
                context: result.lastContext
            )

            switch result.resolution {
            case .notModified:
                return DownloadOutcome(wasNotModified: true, statusCode: result.statusCode, headers: result.headers)
            case .success(let headers):
                return DownloadOutcome(wasNotModified: false, statusCode: result.statusCode, headers: headers)
            }
        } catch let failure as BlazeResilientFailure {
            await executor.recordFailure(
                context: failure.context,
                error: failure.error,
                underlyingErrorInfo: failure.underlyingErrorInfo,
                initMs: 0,
                networkMs: failure.networkTimeMs,
                backoffWaitMs: failure.backoffWaitTimeMs,
                parsingMs: 0,
                retryCount: failure.retryCount,
                transport: failure.transport,
                host: failure.host,
                path: failure.path,
                method: .get
            )
            throw failure.error
        } catch {
            throw BlazeError.classify(error)
        }
    }

    private static func executeSingleDownloadTask(
        _ urlRequest: URLRequest,
        requestID: UUID,
        destinationURL: URL,
        priority: BlazeExecutionPriority,
        session: URLSession,
        delegate: BlazeDefaultTrustDelegate
    ) async throws -> BlazeDownloadResult {
        let taskHolder = BlazeTaskHolder<URLSessionDownloadTask>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let dlTask = session.downloadTask(with: urlRequest)
                dlTask.priority = priority.urlSessionTaskPriority
                let reg = BlazeDefaultTrustDelegate.DownloadRegistration(
                    requestID: requestID,
                    destinationURL: destinationURL,
                    progress: { _ in },
                    continuation: continuation
                )
                delegate.registerDownload(forTaskIdentifier: dlTask.taskIdentifier, registration: reg)
                taskHolder.register(dlTask)
                dlTask.resume()
            }
        } onCancel: {
            if let dlTask = taskHolder.cancel() {
                _ = delegate.consumeMetrics(forTaskIdentifier: dlTask.taskIdentifier)
                if let reg = delegate.removeDownload(forTaskIdentifier: dlTask.taskIdentifier) {
                    reg.cancelAndResume()
                }
            }
        }
    }

    fileprivate static func executeSingleDataTask(
        _ urlRequest: URLRequest,
        priority: BlazeExecutionPriority,
        session: URLSession,
        delegate: BlazeDefaultTrustDelegate
    ) async throws -> (data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?) {
        let taskHolder = BlazeTaskHolder<URLSessionDataTask>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: urlRequest)
                task.priority = priority.urlSessionTaskPriority
                let reg = BlazeDefaultTrustDelegate.UploadRegistration(continuation: continuation)
                delegate.registerDataTask(forTaskIdentifier: task.taskIdentifier, registration: reg)
                taskHolder.register(task)
                task.resume()
            }
        } onCancel: {
            if let task = taskHolder.cancel() {
                let reg = delegate.removeDataTask(forTaskIdentifier: task.taskIdentifier)
                _ = delegate.consumeMetrics(forTaskIdentifier: task.taskIdentifier)
                reg?.resume(with: .failure(BlazeError.cancelled))
            }
        }
    }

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
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .timedOut,
             .cannotFindHost,
             .cannotConnectToHost,
             .networkConnectionLost,
             .dnsLookupFailed,
             .secureConnectionFailed,
             .cannotLoadFromNetwork:
            return true
        default:
            return false
        }
    }

    fileprivate static func performWithHTTP3Fallback<T: Sendable>(
        _ adapted: URLRequest,
        cooldownLock: BlazeLock<[String: ContinuousClock.Instant]>,
        cooldownDuration: TimeInterval,
        operation: @escaping @Sendable (URLRequest) async throws -> T
    ) async throws -> T {
        do {
            return try await operation(adapted)
        } catch {
            guard adapted.assumesHTTP3Capable,
                  shouldTriggerHTTP3Fallback(error) else {
                throw error
            }
            recordHTTP3FallbackCooldown(
                forHost: adapted.url?.host,
                cooldownLock: cooldownLock,
                cooldownDuration: cooldownDuration
            )
            var fallbackRequest = adapted
            fallbackRequest.assumesHTTP3Capable = false
            return try await operation(fallbackRequest)
        }
    }

    private static func rewrittenStreamingSchemeURL(for url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased() else {
            return nil
        }
        switch scheme {
        case "https":
            components.scheme = "blaze-https"
        case "http":
            components.scheme = "blaze-http"
        default:
            return nil
        }
        return components.url
    }

    private static func runDetached<T: Sendable>(
        priority: BlazeExecutionPriority,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let task = Task(priority: priority.taskPriority) {
            try await operation()
        }
        do {
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch {
            throw BlazeError.classify(error)
        }
    }

    internal static func httpHeaderFields(from request: URLRequest) -> [String: String] {
        request.allHTTPHeaderFields ?? [:]
    }

    internal static func readOptionalDiskData(at url: URL, loadIntoMemory: Bool) -> Data {
        loadIntoMemory ? ((try? Data(contentsOf: url)) ?? Data()) : Data()
    }

    internal static func readOptionalDiskDataAsync(at url: URL, loadIntoMemory: Bool) async -> Data {
        guard loadIntoMemory else { return Data() }
        return (try? await BlazeRuntimeSupport.offloadIO {
            (try? Data(contentsOf: url)) ?? Data()
        }) ?? Data()
    }

    private static func sanitizedNamespace(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let cleaned = raw.unicodeScalars
            .map { allowed.contains($0) ? Character($0) : "_" }
        let result = String(cleaned)
        return result.isEmpty ? "default" : result
    }
}

private enum BlazeAVAssetResourceLoaderAssociationKey {
    nonisolated(unsafe) static var key: UInt8 = 0
}

private final class BlazeAVAssetResourceLoaderDelegate: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private struct LoadingRequestBox: @unchecked Sendable {
        let value: AVAssetResourceLoadingRequest
    }

    let loaderQueue = DispatchQueue(label: "com.blaze.cdn.avresourceloader", qos: .userInitiated)
    private let executor: BlazeResilientExecutor
    private let session: URLSession
    private let trustDelegate: BlazeDefaultTrustDelegate
    private let cooldownLock: BlazeLock<[String: ContinuousClock.Instant]>
    private let http3CooldownDuration: TimeInterval
    private let defaultPriority: BlazeExecutionPriority
    private let enableHTTP3: Bool
    private let disableHTTP3OnSimulator: Bool
    private let protocolClasses: [AnyClass]?
    private let baseHeaders: BlazeHeaders
    private let extraHeaders: BlazeHeaders
    private let userAgentProvider: BlazeUserAgentProvider?
    private let activeTasksLock = BlazeLock<[ObjectIdentifier: Task<Void, Never>]>([:])

    init(
        executor: BlazeResilientExecutor,
        session: URLSession,
        trustDelegate: BlazeDefaultTrustDelegate,
        cooldownLock: BlazeLock<[String: ContinuousClock.Instant]>,
        http3CooldownDuration: TimeInterval,
        defaultPriority: BlazeExecutionPriority,
        enableHTTP3: Bool,
        disableHTTP3OnSimulator: Bool,
        protocolClasses: [AnyClass]?,
        baseHeaders: BlazeHeaders,
        extraHeaders: BlazeHeaders,
        userAgentProvider: BlazeUserAgentProvider?
    ) {
        self.executor = executor
        self.session = session
        self.trustDelegate = trustDelegate
        self.cooldownLock = cooldownLock
        self.http3CooldownDuration = http3CooldownDuration
        self.defaultPriority = defaultPriority
        self.enableHTTP3 = enableHTTP3
        self.disableHTTP3OnSimulator = disableHTTP3OnSimulator
        self.protocolClasses = protocolClasses
        self.baseHeaders = baseHeaders
        self.extraHeaders = extraHeaders
        self.userAgentProvider = userAgentProvider
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard let customURL = loadingRequest.request.url,
              let originalURL = Self.restoreOriginalURL(from: customURL) else {
            return false
        }

        var urlRequest = URLRequest(url: originalURL)
        urlRequest.httpMethod = BlazeHTTPMethod.get.rawValue
        let h3Allowed = BlazeCDNClient.isHTTP3Allowed(forHost: originalURL.host, cooldownLock: cooldownLock)
        let wantsHTTP3 = h3Allowed && BlazeRuntimeSupport.resolvesHTTP3Capable(
            enableHTTP3: enableHTTP3,
            disableHTTP3OnSimulator: disableHTTP3OnSimulator,
            protocolClasses: protocolClasses
        )
        urlRequest.assumesHTTP3Capable = wantsHTTP3

        var mergedHeaders = baseHeaders
        if let userAgentProvider, mergedHeaders["User-Agent"] == nil {
            mergedHeaders.set("User-Agent", value: userAgentProvider.userAgentString())
        }
        if mergedHeaders["Accept"] == nil, extraHeaders["Accept"] == nil {
            mergedHeaders.set("Accept", value: "video/mp4")
        }
        mergedHeaders = mergedHeaders.merging(extraHeaders)
        mergedHeaders.apply(to: &urlRequest)

        if let avHeaders = loadingRequest.request.allHTTPHeaderFields {
            for (name, value) in avHeaders where name.lowercased() == "range" {
                urlRequest.setValue(value, forHTTPHeaderField: name)
            }
        }
        if urlRequest.value(forHTTPHeaderField: "Range") == nil {
            if let dataRequest = loadingRequest.dataRequest {
                let start = dataRequest.currentOffset > 0 ? dataRequest.currentOffset : dataRequest.requestedOffset
                if dataRequest.requestsAllDataToEndOfResource {
                    if start > 0 {
                        urlRequest.setValue("bytes=\(start)-", forHTTPHeaderField: "Range")
                    }
                } else if dataRequest.requestedLength > 0 {
                    let end = start + Int64(dataRequest.requestedLength) - 1
                    urlRequest.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
                }
            } else if loadingRequest.contentInformationRequest != nil {
                urlRequest.setValue("bytes=0-1", forHTTPHeaderField: "Range")
            }
        }

        let box = LoadingRequestBox(value: loadingRequest)
        let key = ObjectIdentifier(loadingRequest)
        let requestSnapshot = urlRequest
        let priority = defaultPriority

        let task = Task(priority: priority.taskPriority) { [weak self] in
            guard let self else {
                box.value.finishLoading(with: BlazeError.cancelled)
                return
            }
            defer {
                self.activeTasksLock.withLock { _ = $0.removeValue(forKey: key) }
            }
            do {
                try await self.executor.executeStream(
                    requestID: UUID(),
                    method: .get,
                    baseRequest: requestSnapshot,
                    allowsRetry: true,
                    initMs: 0
                ) { adapted, ctx, effectiveInterceptors, markYielded in
                    let attemptYielded = BlazeLock(false)
                    @Sendable
                    func runSingleStream(_ wireRequest: URLRequest) async throws -> (statusCode: Int, transport: BlazeTransportMetrics?) {
                        let taskHolder = BlazeTaskHolder<URLSessionDataTask>()
                        let responseLock = BlazeLock<HTTPURLResponse?>(nil)
                        let metricsLock = BlazeLock<BlazeTransportMetrics?>(nil)
                        let responseHookLock = BlazeLock<Task<Void, Never>?>(nil)
                        let infoPopulatedLock = BlazeLock(false)
                        let delegate = self.trustDelegate
                        let cdnSession = self.session

                        let stream = AsyncThrowingStream<Data, Error> { innerContinuation in
                            let dataTask = cdnSession.dataTask(with: wireRequest)
                            dataTask.priority = priority.urlSessionTaskPriority
                            delegate.registerStream(
                                forTaskIdentifier: dataTask.taskIdentifier,
                                requiredContentTypePrefix: nil,
                                acceptableStatusCodes: 200...299,
                                captureBackendErrorBody: false,
                                onResponse: { httpResponse in
                                    responseLock.setValue(httpResponse)
                                    if !effectiveInterceptors.isEmpty {
                                        let responseHeaders = BlazeHeaderExtractor.extract(from: httpResponse)
                                        let responseContext = BlazeInterceptorResponseContext(
                                            requestContext: ctx,
                                            statusCode: httpResponse.statusCode,
                                            headers: responseHeaders
                                        )
                                        let hookTask = Task {
                                            for interceptor in effectiveInterceptors {
                                                await interceptor.didReceiveResponse(context: responseContext)
                                            }
                                        }
                                        responseHookLock.setValue(hookTask)
                                    }
                                    if (200..<300).contains(httpResponse.statusCode),
                                       let infoRequest = box.value.contentInformationRequest {
                                        let knownLength = Self.parseContentLength(response: httpResponse, fallbackByteCount: 0)
                                        if knownLength > 0,
                                           !infoPopulatedLock.withLock({ let was = $0; $0 = true; return was }) {
                                            let acceptRanges = httpResponse.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased()
                                            infoRequest.isByteRangeAccessSupported = (httpResponse.statusCode == 206) || (acceptRanges?.contains("bytes") == true)
                                            infoRequest.contentLength = knownLength
                                            let mimeType = httpResponse.mimeType ?? "video/mp4"
                                            infoRequest.contentType = UTType(mimeType: mimeType)?.identifier ?? "public.mpeg-4"
                                        }
                                    }
                                },
                                onMetrics: { transportMetrics in
                                    metricsLock.setValue(transportMetrics)
                                },
                                continuation: innerContinuation
                            )
                            taskHolder.register(dataTask)
                            dataTask.resume()
                        }

                        return try await withTaskCancellationHandler {
                            var streamedBytes: Int64 = 0
                            for try await chunk in stream {
                                if !chunk.isEmpty {
                                    attemptYielded.setValue(true)
                                    markYielded()
                                    streamedBytes += Int64(chunk.count)
                                    box.value.dataRequest?.respond(with: chunk)
                                }
                            }
                            await responseHookLock.value?.value
                            if let infoRequest = box.value.contentInformationRequest,
                               let httpResponse = responseLock.value,
                               !infoPopulatedLock.withLock({ let was = $0; $0 = true; return was }) {
                                let acceptRanges = httpResponse.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased()
                                infoRequest.isByteRangeAccessSupported = (httpResponse.statusCode == 206) || (acceptRanges?.contains("bytes") == true)
                                infoRequest.contentLength = Self.parseContentLength(response: httpResponse, fallbackByteCount: streamedBytes)
                                let mimeType = httpResponse.mimeType ?? "video/mp4"
                                infoRequest.contentType = UTType(mimeType: mimeType)?.identifier ?? "public.mpeg-4"
                            }
                            return (responseLock.value?.statusCode ?? 200, metricsLock.value)
                        } onCancel: {
                            if let dataTask = taskHolder.cancel() {
                                let reg = delegate.removeStream(forTaskIdentifier: dataTask.taskIdentifier)
                                _ = delegate.consumeMetrics(forTaskIdentifier: dataTask.taskIdentifier)
                                reg?.continuation.finish(throwing: BlazeError.cancelled)
                            }
                        }
                    }

                    do {
                        return try await runSingleStream(adapted)
                    } catch {
                        guard !attemptYielded.value,
                              adapted.assumesHTTP3Capable,
                              BlazeCDNClient.shouldTriggerHTTP3Fallback(error) else {
                            throw error
                        }
                        BlazeCDNClient.recordHTTP3FallbackCooldown(
                            forHost: adapted.url?.host,
                            cooldownLock: self.cooldownLock,
                            cooldownDuration: self.http3CooldownDuration
                        )
                        var fallbackRequest = adapted
                        fallbackRequest.assumesHTTP3Capable = false
                        return try await runSingleStream(fallbackRequest)
                    }
                }
                box.value.finishLoading()
            } catch {
                box.value.finishLoading(with: BlazeError.classify(error))
            }
        }
        activeTasksLock.withLock { $0[key] = task }
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        let key = ObjectIdentifier(loadingRequest)
        let task = activeTasksLock.withLock { $0.removeValue(forKey: key) }
        task?.cancel()
    }

    private static func restoreOriginalURL(from url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased() else {
            return nil
        }
        switch scheme {
        case "blaze-https":
            components.scheme = "https"
        case "blaze-http":
            components.scheme = "http"
        default:
            return nil
        }
        return components.url
    }

    private static func parseContentLength(response: HTTPURLResponse, fallbackByteCount: Int64) -> Int64 {
        if let contentRange = response.value(forHTTPHeaderField: "Content-Range"),
           let slashIndex = contentRange.lastIndex(of: "/") {
            let totalString = contentRange[contentRange.index(after: slashIndex)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let total = Int64(totalString), total > 0 {
                return total
            }
        }
        if response.expectedContentLength > 0 {
            return response.expectedContentLength
        }
        return fallbackByteCount
    }
}
