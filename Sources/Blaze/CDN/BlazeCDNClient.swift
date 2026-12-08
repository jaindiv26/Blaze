import AVFoundation
import CryptoKit
import Foundation
import Nuke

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

        let task = Task.detached(priority: resolvedPriority.taskPriority) { [executor] in
            do {
                let (data, response) = try await executor(request, resolvedPriority)
                try Task.checkCancellation()
                didReceiveData(data, response)
                completion(nil)
            } catch is CancellationError {
                completion(URLError(.cancelled))
            } catch {
                completion(error)
            }
        }
        return TaskCancellable(task: task)
    }

    private final class TaskCancellable: Nuke.Cancellable, @unchecked Sendable {
        private let task: Task<Void, Never>
        init(task: Task<Void, Never>) {
            self.task = task
        }
        func cancel() {
            task.cancel()
        }
    }
}

/// Dedicated, completely separate network layer for CDN media assets:
/// - Configured via segregated `BlazeCDNClientConfiguring` with all optional features OFF by default
/// - Own `URLSession` and own isolated headers (zero header bleed from API `BlazeClient`)
/// - Shares `BlazeResilientExecutor` (DRY retry, `401` single-flight refresh, adapters, metrics, interceptors)
/// - Nuke `ImagePipeline` for images (AVIF on iOS 18+, WebP below iOS 18, optional bucketing & `DataCache`)
/// - Animated `.gif` support via Nuke (`ImageContainer.data`)
/// - `.mp4` (H.264 `avc1`), `.mp3`, `.pdf`/docs streamed directly to disk via `URLSessionDownloadTask`
public final class BlazeCDNClient: @unchecked Sendable {
    public static let didPurgeMemoryNotification = Notification.Name("BlazeCDNClientDidPurgeMemoryNotification")

    public let configuration: any BlazeCDNClientConfiguring
    public let hostManager: BlazeHostManager
    public let userAgentProvider: BlazeUserAgentProvider?
    public let imageCache: ImageCache
    public let imagePipeline: ImagePipeline
    public let imagePrefetcher: ImagePrefetcher
    public let metrics: any BlazeMetricsTracking

    private let session: URLSession
    private let trustDelegate: BlazeDefaultTrustDelegate
    private let executor: BlazeResilientExecutor
    private let diskCacheDirectory: URL
    private let fileManager = FileManager.default
    private let cacheIOLock = BlazeLock<Void>(())
    private let purgeCountLock = BlazeLock(0)
    private var memoryPressureMonitor: BlazeMemoryPressureMonitor?

    private struct CacheMetadata: Codable {
        let cachedAt: Date
        let etag: String?
    }

    private struct DownloadOutcome: Sendable {
        let wasNotModified: Bool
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

        let sessionConfig = URLSessionConfiguration.default
        sessionConfig.timeoutIntervalForRequest = configuration.requestTimeout
        sessionConfig.timeoutIntervalForResource = configuration.resourceTimeout
        sessionConfig.httpAdditionalHeaders = nil
        // Disable URLCache so image bytes are never double-cached on disk.
        sessionConfig.urlCache = nil
        if let protocolClasses = configuration.protocolClasses {
            sessionConfig.protocolClasses = protocolClasses
        }

        let delegate = BlazeDefaultTrustDelegate()
        let queue = OperationQueue()
        queue.name = "com.blaze.cdn.urlsession"
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = 4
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
            requestAdapters: configuration.requestAdapters,
            authRefreshHandler: configuration.authRefreshHandler,
            authCoordinator: BlazeAuthRefreshCoordinator(),
            circuitBreaker: circuitBreaker,
            rateLimiter: rateLimiter,
            interceptors: resolvedInterceptors,
            redactedQueryParameters: configuration.redactedQueryParameters,
            metricsTracker: resolvedMetrics
        )
        self.executor = resilientExecutor

        let namespace = Self.sanitizedNamespace(configuration.diskCacheNamespace)
        let imgCache = ImageCache()
        imgCache.costLimit = configuration.memoryCacheSizeLimitBytes
        self.imageCache = imgCache

        let cacheRoot = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let dir = cacheRoot
            .appendingPathComponent("BlazeCDNAssets", isDirectory: true)
            .appendingPathComponent(namespace, isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        self.diskCacheDirectory = dir

        let nukeExecutor: @Sendable (URLRequest, BlazeExecutionPriority) async throws -> (Data, HTTPURLResponse) = { req, reqPriority in
            let requestID = UUID()
            let targetURL = req.url ?? configuration.baseURL
            let host = targetURL.host ?? ""
            do {
                let result = try await resilientExecutor.execute(
                    requestID: requestID,
                    method: .get,
                    baseRequest: req,
                    allowsRetry: true,
                    allow304: false,
                    captureBackendErrorBody: false
                ) { adapted in
                    let (data, response, rawMetrics) = try await Self.executeSingleDataTask(
                        adapted,
                        priority: reqPriority,
                        session: cdnSession,
                        delegate: delegate
                    )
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

                guard case .success(let pair) = result.resolution else {
                    throw BlazeError.invalidResponse
                }
                _ = await resilientExecutor.recordSuccess(
                    requestID: requestID,
                    method: .get,
                    host: host,
                    path: targetURL.path,
                    statusCode: result.statusCode,
                    initMs: 0,
                    networkMs: result.networkTimeMs,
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
                    initMs: 0,
                    networkMs: failure.networkTimeMs,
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

        let pipeline = ImagePipeline(configuration: pipelineConfig)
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
        session.configuration.urlCache?.removeAllCachedResponses()
        let metricTracker = metrics
        Task.detached(priority: .utility) {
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
        urlRequest.assumesHTTP3Capable = configuration.enableHTTP3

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
        let nukeRequest = ImageRequest(urlRequest: urlRequest, priority: resolvedPriority.nukePriority)
        return (nukeRequest, resolved.format, resolved.bucketedWidth, resolved.bucketedHeight)
    }

    // MARK: - Image & GIF Layer (Nuke)

    /// Loads an image through Nuke using AVIF on iOS 18+ and WebP below iOS 18, with bucketing and query params.
    public func loadImage(_ request: BlazeCDNImageRequest) async throws -> BlazeImageResult {
        let priority = request.priority ?? configuration.defaultExecutionPriority
        return try await Task.detached(priority: priority.taskPriority) { [self] in
            let prepared = try self.makeNukeImageRequest(for: request)
            do {
                let imageResponse = try await self.imagePipeline.imageTask(with: prepared.nukeRequest).response
                return BlazeImageResult(
                    image: imageResponse.container.image,
                    resolvedURL: prepared.nukeRequest.urlRequest?.url ?? self.configuration.baseURL,
                    selectedFormat: prepared.format,
                    bucketedSize: (prepared.bucketedWidth, prepared.bucketedHeight),
                    assetType: imageResponse.container.type,
                    data: imageResponse.container.data,
                    isCacheHit: imageResponse.cacheType != nil
                )
            } catch {
                throw BlazeError.classify(error)
            }
        }.value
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
        return try await Task.detached(priority: resolvedPriority.taskPriority) { [self] in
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
        }.value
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
        let headerFields = urlRequest.allHTTPHeaderFields ?? [:]
        let avAsset = AVURLAsset(url: url, options: [
            "AVURLAssetHTTPHeaderFieldsKey": headerFields
        ])
        return (url, avAsset)
    }

    /// Downloads/caches an `.mp4` asset directly to disk via `URLSessionDownloadTask` (zero heap buffering),
    /// enforcing H.264 (`avc1`) codec selection and using `.mappedIfSafe` (or `nil` when `loadDataIntoMemory == false`).
    public func loadMP4(
        _ request: BlazeMP4AssetRequest,
        downloadToDisk: Bool = true
    ) async throws -> BlazeMP4AssetResult {
        let priority = request.priority ?? configuration.defaultExecutionPriority
        return try await Task.detached(priority: priority.taskPriority) { [self] in
            let prepared = try self.makeMP4AVURLAsset(for: request)
            guard downloadToDisk else {
                let hasH264 = await BlazeMP4AssetResult.inspectH264Codec(in: prepared.asset)
                return BlazeMP4AssetResult(
                    resolvedURL: prepared.url,
                    localURL: nil,
                    avAsset: prepared.asset,
                    usesH264Codec: hasH264,
                    data: nil,
                    isCacheHit: false
                )
            }

            let urlRequest = self.buildCDNURLRequest(
                url: prepared.url,
                extraHeaders: request.headers,
                acceptHeader: "video/mp4",
                priority: priority
            )
            let (localURL, cacheHit) = try await self.fetchAndCacheBinaryToDisk(
                urlRequest: urlRequest,
                fileExtension: "mp4",
                cachePolicy: request.cachePolicy ?? self.configuration.defaultCachePolicy,
                priority: priority
            )
            let localAsset = AVURLAsset(url: localURL)
            let hasH264 = await BlazeMP4AssetResult.inspectH264Codec(in: localAsset)
            let mappedData = request.loadDataIntoMemory
                ? (try? Data(contentsOf: localURL, options: .mappedIfSafe))
                : nil
            return BlazeMP4AssetResult(
                resolvedURL: prepared.url,
                localURL: localURL,
                avAsset: localAsset,
                usesH264Codec: hasH264,
                data: mappedData,
                isCacheHit: cacheHit
            )
        }.value
    }

    /// Streams an `.mp3` audio asset directly to disk via `URLSessionDownloadTask` and optionally maps bytes via `.mappedIfSafe`.
    public func loadMP3(_ request: BlazeMP3AssetRequest) async throws -> BlazeMP3AssetResult {
        let priority = request.priority ?? configuration.defaultExecutionPriority
        return try await Task.detached(priority: priority.taskPriority) { [self] in
            let baseURL = try self.hostManager.resolveBaseURL(baseURLOverride: nil, hostOverride: request.hostOverride)
            let url = try request.query.buildURL(baseURL: baseURL, relativePath: request.path)
            let urlRequest = self.buildCDNURLRequest(
                url: url,
                extraHeaders: request.headers,
                acceptHeader: "audio/mpeg,audio/*;q=0.8",
                priority: priority
            )
            let (localURL, cacheHit) = try await self.fetchAndCacheBinaryToDisk(
                urlRequest: urlRequest,
                fileExtension: "mp3",
                cachePolicy: request.cachePolicy ?? self.configuration.defaultCachePolicy,
                priority: priority
            )
            let mappedData = request.loadDataIntoMemory
                ? ((try? Data(contentsOf: localURL, options: .mappedIfSafe)) ?? Data())
                : Data()
            return BlazeMP3AssetResult(
                resolvedURL: url,
                localURL: localURL,
                avAsset: AVURLAsset(url: localURL),
                data: mappedData,
                isCacheHit: cacheHit
            )
        }.value
    }

    /// Streams a `.pdf` or document asset (`BlazeDocumentType`) directly to disk via `URLSessionDownloadTask`.
    public func loadDocument(_ request: BlazeDocumentRequest) async throws -> BlazeDocumentResult {
        let priority = request.priority ?? configuration.defaultExecutionPriority
        return try await Task.detached(priority: priority.taskPriority) { [self] in
            let baseURL = try self.hostManager.resolveBaseURL(baseURLOverride: nil, hostOverride: request.hostOverride)
            let url = try request.query.buildURL(baseURL: baseURL, relativePath: request.path)
            let urlRequest = self.buildCDNURLRequest(
                url: url,
                extraHeaders: request.headers,
                acceptHeader: "\(request.documentType.mimeType),application/octet-stream;q=0.8",
                priority: priority
            )
            let (localURL, cacheHit) = try await self.fetchAndCacheBinaryToDisk(
                urlRequest: urlRequest,
                fileExtension: request.documentType.fileExtension,
                cachePolicy: request.cachePolicy ?? self.configuration.defaultCachePolicy,
                priority: priority
            )
            let mappedData = request.loadDataIntoMemory
                ? ((try? Data(contentsOf: localURL, options: .mappedIfSafe)) ?? Data())
                : Data()
            return BlazeDocumentResult(
                resolvedURL: url,
                localURL: localURL,
                documentType: request.documentType,
                data: mappedData,
                isCacheHit: cacheHit
            )
        }.value
    }

    // MARK: - Cache Helpers & LRU Pruning

    public func clearCaches() {
        purgeInMemoryAssets(reason: .manual)
        imagePipeline.cache.removeAll()
        cacheIOLock.withLock { _ in
            if let children = try? fileManager.contentsOfDirectory(at: diskCacheDirectory, includingPropertiesForKeys: nil) {
                for item in children {
                    try? fileManager.removeItem(at: item)
                }
            }
            try? fileManager.createDirectory(at: diskCacheDirectory, withIntermediateDirectories: true)
        }
    }

    public func binaryDiskCacheUsageBytes() -> Int {
        cacheIOLock.withLock { _ in
            guard let files = try? fileManager.contentsOfDirectory(
                at: diskCacheDirectory,
                includingPropertiesForKeys: [.fileSizeKey]
            ) else {
                return 0
            }
            return files.reduce(0) { sum, url in
                if url.lastPathComponent.hasPrefix(".staging-") { return sum }
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                return sum + size
            }
        }
    }

    internal func cachedFileURL(for url: URL, fileExtension: String) -> URL {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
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

    /// Evicts least-recently-used binary files and `.meta` sidecars so disk usage stays within `diskCacheSizeLimitBytes`.
    private func pruneBinaryDiskCacheIfNeeded(excluding keepFile: URL) {
        let limit = configuration.diskCacheSizeLimitBytes
        guard limit > 0 else { return }
        guard let items = try? fileManager.contentsOfDirectory(
            at: diskCacheDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        ) else {
            return
        }

        var entries: [(url: URL, size: Int, modifiedAt: Date)] = []
        var totalSize = 0
        for item in items {
            if item.lastPathComponent.hasPrefix(".staging-") { continue }
            let values = try? item.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = values?.fileSize ?? 0
            let modDate = values?.contentModificationDate ?? Date.distantPast
            totalSize += size
            if item.pathExtension != "meta" {
                entries.append((item, size, modDate))
            }
        }

        guard totalSize > limit else { return }
        let sortedOldestFirst = entries.sorted { $0.modifiedAt < $1.modifiedAt }
        for entry in sortedOldestFirst where totalSize > limit {
            if entry.url == keepFile { continue }
            let metaURL = metadataFileURL(for: entry.url)
            let metaSize = (try? metaURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            try? fileManager.removeItem(at: entry.url)
            try? fileManager.removeItem(at: metaURL)
            totalSize -= (entry.size + metaSize)
        }
    }

    private func fetchAndCacheBinaryToDisk(
        urlRequest: URLRequest,
        fileExtension: String,
        cachePolicy: BlazeCDNCachePolicy,
        priority: BlazeExecutionPriority
    ) async throws -> (URL, Bool) {
        guard let url = urlRequest.url else {
            throw BlazeError.invalidURL("Missing CDN request URL")
        }

        let cachingEnabled = configuration.diskCacheSizeLimitBytes > 0
        let targetFile = cachedFileURL(for: url, fileExtension: fileExtension)
        let cachedMetadata: CacheMetadata? = cachingEnabled
            ? cacheIOLock.withLock { _ in
                guard fileManager.fileExists(atPath: targetFile.path) else {
                    return nil
                }
                touchFile(targetFile)
                return readMetadata(for: targetFile) ?? CacheMetadata(cachedAt: Date.distantPast, etag: nil)
            }
            : nil

        var outboundRequest = urlRequest
        if cachingEnabled {
            switch cachePolicy {
            case .returnCacheDataElseLoad(let maxAge):
                if let metadata = cachedMetadata {
                    if let maxAge {
                        if Date().timeIntervalSince(metadata.cachedAt) <= maxAge {
                            return (targetFile, true)
                        }
                    } else {
                        return (targetFile, true)
                    }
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

        let stagingURL = diskCacheDirectory.appendingPathComponent(".staging-\(UUID().uuidString).\(fileExtension)")
        defer {
            if fileManager.fileExists(atPath: stagingURL.path) {
                try? fileManager.removeItem(at: stagingURL)
            }
        }

        let allow304 = cachingEnabled && cachePolicy == .revalidateETag && cachedMetadata != nil
        let downloadOutcome = try await executeResilientDownload(
            outboundRequest,
            destinationURL: stagingURL,
            priority: priority,
            allow304: allow304
        )

        if downloadOutcome.wasNotModified, cachedMetadata != nil {
            cacheIOLock.withLock { _ in
                touchFile(targetFile)
                let newETag = downloadOutcome.headers["ETag"] ?? cachedMetadata?.etag
                writeMetadata(CacheMetadata(cachedAt: Date(), etag: newETag), for: targetFile)
            }
            return (targetFile, true)
        }

        try cacheIOLock.withLock { _ in
            try fileManager.createDirectory(at: diskCacheDirectory, withIntermediateDirectories: true)
            if fileManager.fileExists(atPath: targetFile.path) {
                try fileManager.removeItem(at: targetFile)
            }
            try fileManager.moveItem(at: stagingURL, to: targetFile)
            if cachingEnabled {
                let etag = downloadOutcome.headers["ETag"]
                writeMetadata(CacheMetadata(cachedAt: Date(), etag: etag), for: targetFile)
                pruneBinaryDiskCacheIfNeeded(excluding: targetFile)
            }
        }
        return (targetFile, false)
    }

    // MARK: - Resilient CDN Execution (Shared Executor)

    private func executeResilientDownload(
        _ baseRequest: URLRequest,
        destinationURL: URL,
        priority: BlazeExecutionPriority,
        allow304: Bool
    ) async throws -> DownloadOutcome {
        let requestID = UUID()
        let targetURL = baseRequest.url ?? configuration.baseURL
        let host = targetURL.host ?? ""
        let cdnSession = self.session
        let delegate = self.trustDelegate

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
                    let dlResult = try await Self.executeSingleDownloadTask(
                        adapted,
                        requestID: requestID,
                        destinationURL: destinationURL,
                        priority: priority,
                        session: cdnSession,
                        delegate: delegate
                    )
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
                host: host,
                path: targetURL.path,
                statusCode: result.statusCode,
                initMs: 0,
                networkMs: result.networkTimeMs,
                parsingMs: 0,
                retryCount: result.retryCount,
                transport: result.transport,
                context: result.lastContext
            )

            switch result.resolution {
            case .notModified:
                return DownloadOutcome(wasNotModified: true, headers: result.headers)
            case .success(let headers):
                return DownloadOutcome(wasNotModified: false, headers: headers)
            }
        } catch let failure as BlazeResilientFailure {
            await executor.recordFailure(
                context: failure.context,
                error: failure.error,
                initMs: 0,
                networkMs: failure.networkTimeMs,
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
            taskHolder.cancel()
        }
    }

    private static func executeSingleDataTask(
        _ urlRequest: URLRequest,
        priority: BlazeExecutionPriority,
        session: URLSession,
        delegate: BlazeDefaultTrustDelegate
    ) async throws -> (Data, HTTPURLResponse, URLSessionTaskMetrics?) {
        let taskHolder = BlazeTaskHolder<URLSessionDataTask>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: urlRequest) { data, response, error in
                    let taskID = taskHolder.currentTask?.taskIdentifier ?? -1
                    let collectedMetrics = taskID >= 0 ? delegate.consumeMetrics(forTaskIdentifier: taskID) : nil

                    if let error {
                        continuation.resume(throwing: BlazeError.classify(error))
                        return
                    }
                    guard let httpResponse = response as? HTTPURLResponse else {
                        continuation.resume(throwing: BlazeError.invalidResponse)
                        return
                    }
                    continuation.resume(returning: (data ?? Data(), httpResponse, collectedMetrics))
                }
                task.priority = priority.urlSessionTaskPriority
                taskHolder.register(task)
                task.resume()
            }
        } onCancel: {
            if let task = taskHolder.cancel() {
                _ = delegate.consumeMetrics(forTaskIdentifier: task.taskIdentifier)
            }
        }
    }

    private static func sanitizedNamespace(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let string = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return string.isEmpty ? "default" : string
    }
}
