import Foundation
import Nuke
import UIKit

/// Descriptor for loading or prefetching CDN images via Nuke with OS-aware format selection,
/// bucketing, sorted query parameters, and isolated CDN headers.
public struct BlazeCDNImageRequest: Sendable, Equatable {
    public let path: String
    public let targetPixelSize: CGSize?
    public let downsampleToTargetSize: Bool
    public let formatOverride: BlazeImageFormat?
    public let qualityOverride: Int?
    public let query: BlazeQueryBuilder
    public let headers: BlazeHeaders
    public let hostOverride: String?
    public let priority: BlazeExecutionPriority?
    public let adaptQualityForConstrainedNetwork: Bool?

    public init(
        path: String,
        targetPixelSize: CGSize? = nil,
        downsampleToTargetSize: Bool = false,
        formatOverride: BlazeImageFormat? = nil,
        qualityOverride: Int? = nil,
        query: BlazeQueryBuilder = BlazeQueryBuilder(),
        headers: BlazeHeaders = BlazeHeaders(),
        hostOverride: String? = nil,
        priority: BlazeExecutionPriority? = nil,
        adaptQualityForConstrainedNetwork: Bool? = nil
    ) {
        self.path = path
        self.targetPixelSize = targetPixelSize
        self.downsampleToTargetSize = downsampleToTargetSize
        self.formatOverride = formatOverride
        self.qualityOverride = qualityOverride
        self.query = query
        self.headers = headers
        self.hostOverride = hostOverride
        self.priority = priority
        self.adaptQualityForConstrainedNetwork = adaptQualityForConstrainedNetwork
    }
}

/// Decoded image result backed by Nuke's `ImageContainer`.
public struct BlazeImageResult: @unchecked Sendable {
    public let image: PlatformImage
    public let resolvedURL: URL
    public let selectedFormat: BlazeImageFormat
    public let bucketedSize: (width: Int?, height: Int?)
    public let assetType: AssetType?
    public let data: Data?
    public let isCacheHit: Bool

    public init(
        image: PlatformImage,
        resolvedURL: URL,
        selectedFormat: BlazeImageFormat,
        bucketedSize: (width: Int?, height: Int?),
        assetType: AssetType?,
        data: Data?,
        isCacheHit: Bool
    ) {
        self.image = image
        self.resolvedURL = resolvedURL
        self.selectedFormat = selectedFormat
        self.bucketedSize = bucketedSize
        self.assetType = assetType
        self.data = data
        self.isCacheHit = isCacheHit
    }
}

/// Decoded animated GIF result loaded via Nuke's `ImagePipeline`.
public struct BlazeGIFResult: @unchecked Sendable {
    public let previewImage: PlatformImage
    public let gifData: Data
    public let resolvedURL: URL
    public let isCacheHit: Bool

    public init(
        previewImage: PlatformImage,
        gifData: Data,
        resolvedURL: URL,
        isCacheHit: Bool
    ) {
        self.previewImage = previewImage
        self.gifData = gifData
        self.resolvedURL = resolvedURL
        self.isCacheHit = isCacheHit
    }
}

internal extension BlazeExecutionPriority {
    var nukePriority: ImageRequest.Priority {
        switch self {
        case .background: return .low
        case .utility: return .normal
        case .userInitiated: return .high
        case .high: return .veryHigh
        }
    }
}
