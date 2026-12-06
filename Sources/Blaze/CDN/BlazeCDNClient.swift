import AVFoundation
import CryptoKit
import Foundation
import Nuke

/// Dedicated, completely separate network layer for CDN media assets:
/// - Own `URLSession` and own isolated headers (zero header bleed from API `BlazeClient`)
/// - Nuke `ImagePipeline` for images (AVIF on iOS 18+, WebP below iOS 18, bucketing, sorted query params)
/// - Animated `.gif` support via Nuke (`ImageContainer.data`)
/// - `.mp4` with latest H.264 (`avc1`) codec selection & validation
/// - `.mp3` audio caching & streaming
/// - `.pdf` and other document formats cached to disk
public final class BlazeCDNClient: @unchecked Sendable {
    public let configuration: BlazeCDNConfiguration
    public let hostManager: BlazeHostManager
    public let userAgentProvider: BlazeUserAgentProvider
    public let imagePipeline: ImagePipeline
    public let imagePrefetcher: ImagePrefetcher
    private let session: URLSession
    private let trustDelegate: BlazeDefaultTrustDelegate
    private let diskCacheDirectory: URL
    private let fileManager = FileManager.default

    public init(
        configuration: BlazeCDNConfiguration,
        userAgentProvider: BlazeUserAgentProvider? = nil,
        startNetworkMonitor: Bool = true
    ) {
        self.configuration = configuration
        self.hostManager = BlazeHostManager(baseURL: configuration.baseURL)
        self.userAgentProvider = userAgentProvider ?? BlazeUserAgentProvider(
            configuration: configuration.userAgentConfiguration,
            startMonitoring: startNetworkMonitor
        )

        let sessionConfig = URLSessionConfiguration.default
        sessionConfig.timeoutIntervalForRequest = configuration.requestTimeout
        sessionConfig.timeoutIntervalForResource = configuration.resourceTimeout
        sessionConfig.httpAdditionalHeaders = nil
        sessionConfig.urlCache = URLCache(
            memoryCapacity: 0,
            diskCapacity: configuration.diskCacheSizeLimitBytes
        )
        if let protocolClasses = configuration.protocolClasses {
            sessionConfig.protocolClasses = protocolClasses
        }

        let delegate = BlazeDefaultTrustDelegate()
        let queue = OperationQueue()
        queue.name = "com.blaze.cdn.urlsession"
        queue.qualityOfService = .utility
        self.trustDelegate = delegate
        self.session = URLSession(configuration: sessionConfig, delegate: delegate, delegateQueue: queue)

        // Configure dedicated Nuke pipeline using CDN's isolated URLSessionConfiguration
        let dataLoader = DataLoader(configuration: sessionConfig)
        var pipelineConfig = ImagePipeline.Configuration(dataLoader: dataLoader)
        let imageCache = ImageCache()
        imageCache.costLimit = configuration.memoryCacheSizeLimitBytes
        pipelineConfig.imageCache = imageCache
        if let dataCache = try? DataCache(name: "com.blaze.cdn.nukecache") {
            dataCache.sizeLimit = configuration.diskCacheSizeLimitBytes
            pipelineConfig.dataCache = dataCache
        }

        let pipeline = ImagePipeline(configuration: pipelineConfig)
        self.imagePipeline = pipeline
        self.imagePrefetcher = ImagePrefetcher(
            pipeline: pipeline,
            destination: .memoryCache,
            maxConcurrentRequestCount: configuration.maxConcurrentPrefetches
        )

        let cacheRoot = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let dir = cacheRoot.appendingPathComponent("BlazeCDNAssets", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        self.diskCacheDirectory = dir
    }

    deinit {
        session.invalidateAndCancel()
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
        acceptHeader: String? = nil
    ) -> URLRequest {
        var urlRequest = URLRequest(
            url: url,
            cachePolicy: .returnCacheDataElseLoad,
            timeoutInterval: configuration.requestTimeout
        )
        urlRequest.httpMethod = BlazeHTTPMethod.get.rawValue
        urlRequest.assumesHTTP3Capable = configuration.enableHTTP3

        var isolated = configuration.headers
        if configuration.enableGlobalUserAgent, isolated["User-Agent"] == nil {
            isolated.set("User-Agent", value: userAgentProvider.userAgentString())
        }
        if let acceptHeader, isolated["Accept"] == nil, extraHeaders["Accept"] == nil {
            isolated.set("Accept", value: acceptHeader)
        }
        isolated = isolated.merging(extraHeaders)

        for pair in isolated.sortedPairs {
            urlRequest.setValue(pair.value, forHTTPHeaderField: pair.name)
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
        let urlRequest = buildCDNURLRequest(
            url: resolved.url,
            extraHeaders: request.headers,
            acceptHeader: resolved.format.acceptHeader
        )
        let priority = (request.priority ?? configuration.defaultExecutionPriority).nukePriority
        let nukeRequest = ImageRequest(urlRequest: urlRequest, priority: priority)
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
                acceptHeader: "image/gif,image/*;q=0.8"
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

    // MARK: - MP4 (H.264 / avc1), MP3 & Document Layer

    /// Resolves the H.264 MP4 URL and creates a header-isolated `AVURLAsset`.
    public func makeMP4AVURLAsset(for request: BlazeMP4AssetRequest) throws -> (url: URL, asset: AVURLAsset) {
        let baseURL = try hostManager.resolveBaseURL(baseURLOverride: nil, hostOverride: request.hostOverride)
        let query = request.query.setting(configuration.mp4CodecQueryKey, request.codec.queryValue)
        let url = try query.buildURL(baseURL: baseURL, relativePath: request.path)
        let urlRequest = buildCDNURLRequest(
            url: url,
            extraHeaders: request.headers,
            acceptHeader: "video/mp4"
        )
        let headerFields = urlRequest.allHTTPHeaderFields ?? [:]
        let avAsset = AVURLAsset(url: url, options: [
            "AVURLAssetHTTPHeaderFieldsKey": headerFields
        ])
        return (url, avAsset)
    }

    /// Downloads/caches an `.mp4` asset (or builds a streaming `AVURLAsset` when `downloadToDisk == false`),
    /// enforcing H.264 (`avc1`) codec selection and inspecting H.264 tracks when cached locally.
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
                acceptHeader: "video/mp4"
            )
            let (data, localURL, cacheHit) = try await self.fetchAndCacheBinary(
                urlRequest: urlRequest,
                fileExtension: "mp4",
                priority: priority
            )
            let localAsset = AVURLAsset(url: localURL)
            let hasH264 = await BlazeMP4AssetResult.inspectH264Codec(in: localAsset)
            return BlazeMP4AssetResult(
                resolvedURL: prepared.url,
                localURL: localURL,
                avAsset: localAsset,
                usesH264Codec: hasH264,
                data: data,
                isCacheHit: cacheHit
            )
        }.value
    }

    /// Downloads & caches an `.mp3` audio asset using isolated CDN headers.
    public func loadMP3(_ request: BlazeMP3AssetRequest) async throws -> BlazeMP3AssetResult {
        let priority = request.priority ?? configuration.defaultExecutionPriority
        return try await Task.detached(priority: priority.taskPriority) { [self] in
            let baseURL = try self.hostManager.resolveBaseURL(baseURLOverride: nil, hostOverride: request.hostOverride)
            let url = try request.query.buildURL(baseURL: baseURL, relativePath: request.path)
            let urlRequest = self.buildCDNURLRequest(
                url: url,
                extraHeaders: request.headers,
                acceptHeader: "audio/mpeg,audio/*;q=0.8"
            )
            let (data, localURL, cacheHit) = try await self.fetchAndCacheBinary(
                urlRequest: urlRequest,
                fileExtension: "mp3",
                priority: priority
            )
            return BlazeMP3AssetResult(
                resolvedURL: url,
                localURL: localURL,
                avAsset: AVURLAsset(url: localURL),
                data: data,
                isCacheHit: cacheHit
            )
        }.value
    }

    /// Downloads & caches a `.pdf` or other document asset (`BlazeDocumentType`).
    public func loadDocument(_ request: BlazeDocumentRequest) async throws -> BlazeDocumentResult {
        let priority = request.priority ?? configuration.defaultExecutionPriority
        return try await Task.detached(priority: priority.taskPriority) { [self] in
            let baseURL = try self.hostManager.resolveBaseURL(baseURLOverride: nil, hostOverride: request.hostOverride)
            let url = try request.query.buildURL(baseURL: baseURL, relativePath: request.path)
            let urlRequest = self.buildCDNURLRequest(
                url: url,
                extraHeaders: request.headers,
                acceptHeader: "\(request.documentType.mimeType),application/octet-stream;q=0.8"
            )
            let (data, localURL, cacheHit) = try await self.fetchAndCacheBinary(
                urlRequest: urlRequest,
                fileExtension: request.documentType.fileExtension,
                priority: priority
            )
            return BlazeDocumentResult(
                resolvedURL: url,
                localURL: localURL,
                documentType: request.documentType,
                data: data,
                isCacheHit: cacheHit
            )
        }.value
    }

    // MARK: - Cache Helpers

    public func clearCaches() {
        imagePipeline.cache.removeAll()
        try? fileManager.removeItem(at: diskCacheDirectory)
        try? fileManager.createDirectory(at: diskCacheDirectory, withIntermediateDirectories: true)
    }

    internal func cachedFileURL(for url: URL, fileExtension: String) -> URL {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return diskCacheDirectory.appendingPathComponent("\(hex).\(fileExtension)")
    }

    private func fetchAndCacheBinary(
        urlRequest: URLRequest,
        fileExtension: String,
        priority: BlazeExecutionPriority
    ) async throws -> (Data, URL, Bool) {
        guard let url = urlRequest.url else {
            throw BlazeError.invalidURL("Missing CDN request URL")
        }
        let targetFile = cachedFileURL(for: url, fileExtension: fileExtension)
        if fileManager.fileExists(atPath: targetFile.path),
           let cachedData = try? Data(contentsOf: targetFile) {
            return (cachedData, targetFile, true)
        }

        let (data, httpResponse) = try await executeBinaryTask(urlRequest, priority: priority)
        guard (200..<300).contains(httpResponse.statusCode) else {
            var responseHeaders = BlazeHeaders()
            for (k, v) in httpResponse.allHeaderFields {
                if let key = k as? String, let val = v as? String {
                    responseHeaders.set(key, value: val)
                }
            }
            throw BlazeError.backendFailure(statusCode: httpResponse.statusCode, headers: responseHeaders)
        }

        try data.write(to: targetFile, options: [.atomic])
        return (data, targetFile, false)
    }

    private func executeBinaryTask(
        _ urlRequest: URLRequest,
        priority: BlazeExecutionPriority
    ) async throws -> (Data, HTTPURLResponse) {
        let taskHolder = BlazeLock<URLSessionDataTask?>(nil)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = self.session.dataTask(with: urlRequest) { data, response, error in
                    if let error {
                        continuation.resume(throwing: BlazeError.classify(error))
                        return
                    }
                    guard let httpResponse = response as? HTTPURLResponse else {
                        continuation.resume(throwing: BlazeError.invalidResponse)
                        return
                    }
                    continuation.resume(returning: (data ?? Data(), httpResponse))
                }
                task.priority = priority.urlSessionTaskPriority
                taskHolder.setValue(task)
                task.resume()
            }
        } onCancel: {
            taskHolder.value?.cancel()
        }
    }
}
