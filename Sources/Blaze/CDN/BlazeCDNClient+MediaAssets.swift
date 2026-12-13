import AVFoundation
import Foundation
import ObjectiveC

// MARK: - MP4 (H.264 / avc1), MP3 & Document Layer

extension BlazeCDNClient {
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
        let resourceDelegate = BlazeAVAssetResourceLoaderDelegate(
            executor: executor,
            session: session,
            trustDelegate: trustDelegate,
            http3CooldownStore: http3CooldownStore,
            defaultPriority: priority,
            enableHTTP3: configuration.enableHTTP3,
            disableHTTP3OnSimulator: configuration.disableHTTP3OnSimulator,
            protocolClasses: configuration.protocolClasses,
            baseHeaders: configuration.headers,
            extraHeaders: request.headers,
            userAgentProvider: userAgentProvider,
            acceptableStatusCodes: configuration.acceptableStatusCodes
        )
        guard let rewrittenURL = Self.rewrittenStreamingSchemeURL(for: url) else {
            let fallback = try makeMP4AVURLAsset(for: request)
            return BlazePinningAwareMP4Asset(
                resolvedURL: fallback.url,
                asset: fallback.asset,
                resourceLoaderDelegate: resourceDelegate
            )
        }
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

    // MARK: - Internal Media & File Helpers

    internal static func rewrittenStreamingSchemeURL(for url: URL) -> URL? {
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

    internal static func runDetached<T: Sendable>(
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

    internal static func readOptionalDiskData(at url: URL, loadIntoMemory: Bool) -> Data {
        loadIntoMemory ? ((try? Data(contentsOf: url)) ?? Data()) : Data()
    }

    internal static func readOptionalDiskDataAsync(at url: URL, loadIntoMemory: Bool) async -> Data {
        guard loadIntoMemory else { return Data() }
        return (try? await BlazeRuntimeSupport.offloadIO {
            (try? Data(contentsOf: url)) ?? Data()
        }) ?? Data()
    }
}
