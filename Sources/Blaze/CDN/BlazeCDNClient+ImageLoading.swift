import Foundation
import Nuke

// MARK: - CDN Image & GIF Loading

extension BlazeCDNClient {
    /// Builds a resolved CDN image URL incorporating OS-dependent format (`avif` on iOS 18+, `webp` below),
    /// size bucketing, quality bucket (adapting on constrained networks when opted in), and sorted query params.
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

        let shouldAdaptQuality = request.adaptQualityForConstrainedNetwork ?? configuration.adaptQualityForConstrainedNetwork
        let effectiveQuality: Int
        if let explicitQuality = request.qualityOverride {
            effectiveQuality = explicitQuality
        } else if shouldAdaptQuality && isConstrainedNetworkProviderLock.value() {
            effectiveQuality = min(policy.defaultQuality, configuration.constrainedNetworkQuality)
        } else {
            effectiveQuality = policy.defaultQuality
        }

        var builder = request.query
            .setting(policy.formatQueryKey, format.queryValue)
            .setting(policy.qualityQueryKey, String(effectiveQuality))

        if let bucketW {
            builder = builder.setting(policy.widthQueryKey, String(bucketW))
        }
        if let bucketH {
            builder = builder.setting(policy.heightQueryKey, String(bucketH))
        }

        let url = try builder.buildURL(baseURL: baseURL, relativePath: request.path)
        return (url, format, bucketW, bucketH)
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
}
