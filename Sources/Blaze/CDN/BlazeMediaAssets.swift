import AVFoundation
import CoreMedia
import Foundation

/// Supported CDN document formats for `.pdf` and other office/text/archive documents.
public enum BlazeDocumentType: Sendable, Hashable {
    case pdf
    case txt
    case csv
    case json
    case doc
    case docx
    case xls
    case xlsx
    case ppt
    case pptx
    case zip
    case custom(fileExtension: String, mimeType: String)

    public var fileExtension: String {
        switch self {
        case .pdf: return "pdf"
        case .txt: return "txt"
        case .csv: return "csv"
        case .json: return "json"
        case .doc: return "doc"
        case .docx: return "docx"
        case .xls: return "xls"
        case .xlsx: return "xlsx"
        case .ppt: return "ppt"
        case .pptx: return "pptx"
        case .zip: return "zip"
        case .custom(let ext, _): return ext.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        }
    }

    public var mimeType: String {
        switch self {
        case .pdf: return "application/pdf"
        case .txt: return "text/plain"
        case .csv: return "text/csv"
        case .json: return "application/json"
        case .doc: return "application/msword"
        case .docx: return "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        case .xls: return "application/vnd.ms-excel"
        case .xlsx: return "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        case .ppt: return "application/vnd.ms-powerpoint"
        case .pptx: return "application/vnd.openxmlformats-officedocument.presentationml.presentation"
        case .zip: return "application/zip"
        case .custom(_, let mime): return mime
        }
    }
}

/// Video codec specification for CDN MP4 delivery. Default uses latest H.264 High Profile (`avc1`).
public struct BlazeVideoCodec: Sendable, Equatable {
    public let queryValue: String
    public let profileLevel: String
    public let avCodecTypeRawValue: String

    public static let h264Latest = BlazeVideoCodec(
        queryValue: "h264",
        profileLevel: AVVideoProfileLevelH264HighAutoLevel,
        avCodecTypeRawValue: AVVideoCodecType.h264.rawValue
    )

    public init(queryValue: String, profileLevel: String, avCodecTypeRawValue: String) {
        self.queryValue = queryValue
        self.profileLevel = profileLevel
        self.avCodecTypeRawValue = avCodecTypeRawValue
    }
}

/// MP4 CDN request configured to use the latest H.264 (`avc1`) codec profile.
public struct BlazeMP4AssetRequest: Sendable, Equatable {
    public let path: String
    public let query: BlazeQueryBuilder
    public let headers: BlazeHeaders
    public let hostOverride: String?
    public let codec: BlazeVideoCodec
    public let cachePolicy: BlazeCDNCachePolicy?
    public let priority: BlazeExecutionPriority?
    /// When `false`, skips reading file bytes into memory (`result.data == nil`) for low-RAM video playback via `localURL`/`avAsset`.
    public let loadDataIntoMemory: Bool
    /// When `false`, skips loading video tracks to inspect the H.264 codec (useful for background prefetching).
    public let inspectCodec: Bool

    public init(
        path: String,
        query: BlazeQueryBuilder = BlazeQueryBuilder(),
        headers: BlazeHeaders = BlazeHeaders(),
        hostOverride: String? = nil,
        codec: BlazeVideoCodec = .h264Latest,
        cachePolicy: BlazeCDNCachePolicy? = nil,
        priority: BlazeExecutionPriority? = nil,
        loadDataIntoMemory: Bool = true,
        inspectCodec: Bool = true
    ) {
        self.path = path
        self.query = query
        self.headers = headers
        self.hostOverride = hostOverride
        self.codec = codec
        self.cachePolicy = cachePolicy
        self.priority = priority
        self.loadDataIntoMemory = loadDataIntoMemory
        self.inspectCodec = inspectCodec
    }
}

/// Loaded MP4 video asset with resolved URL, H.264 (`avc1`) codec verification helper, and `AVURLAsset`.
public struct BlazeMP4AssetResult: @unchecked Sendable {
    public let resolvedURL: URL
    public let localURL: URL?
    public let avAsset: AVURLAsset
    public let usesH264Codec: Bool
    public let data: Data?
    public let isCacheHit: Bool

    public init(
        resolvedURL: URL,
        localURL: URL?,
        avAsset: AVURLAsset,
        usesH264Codec: Bool,
        data: Data?,
        isCacheHit: Bool
    ) {
        self.resolvedURL = resolvedURL
        self.localURL = localURL
        self.avAsset = avAsset
        self.usesH264Codec = usesH264Codec
        self.data = data
        self.isCacheHit = isCacheHit
    }

    /// Validates that an `AVAsset` carries an H.264 (`kCMVideoCodecType_H264` / `avc1`) video track.
    public static func inspectH264Codec(in asset: AVAsset) async -> Bool {
        do {
            let tracks = try await asset.loadTracks(withMediaType: .video)
            for track in tracks {
                let descriptions = try await track.load(.formatDescriptions)
                if descriptions.contains(where: { CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_H264 }) {
                    return true
                }
            }
            return false
        } catch {
            return false
        }
    }
}

/// Streaming MP4 `AVURLAsset` routed through `BlazeCDNClient`'s isolated `URLSession` and
/// `BlazeResilientExecutor` via `AVAssetResourceLoaderDelegate`, preserving TLS pinning,
/// custom request adapters, `401` single-flight token refresh, and HTTP/3 fallback.
public struct BlazePinningAwareMP4Asset: @unchecked Sendable {
    public let resolvedURL: URL
    public let asset: AVURLAsset
    public let resourceLoaderDelegate: any AVAssetResourceLoaderDelegate & Sendable

    public init(
        resolvedURL: URL,
        asset: AVURLAsset,
        resourceLoaderDelegate: any AVAssetResourceLoaderDelegate & Sendable
    ) {
        self.resolvedURL = resolvedURL
        self.asset = asset
        self.resourceLoaderDelegate = resourceLoaderDelegate
    }
}

/// MP3 audio asset request.
public struct BlazeMP3AssetRequest: Sendable, Equatable {
    public let path: String
    public let query: BlazeQueryBuilder
    public let headers: BlazeHeaders
    public let hostOverride: String?
    public let cachePolicy: BlazeCDNCachePolicy?
    public let priority: BlazeExecutionPriority?
    /// When `false`, skips reading file bytes into memory (`result.data` is empty) so callers stream via `localURL`/`avAsset`.
    public let loadDataIntoMemory: Bool

    public init(
        path: String,
        query: BlazeQueryBuilder = BlazeQueryBuilder(),
        headers: BlazeHeaders = BlazeHeaders(),
        hostOverride: String? = nil,
        cachePolicy: BlazeCDNCachePolicy? = nil,
        priority: BlazeExecutionPriority? = nil,
        loadDataIntoMemory: Bool = true
    ) {
        self.path = path
        self.query = query
        self.headers = headers
        self.hostOverride = hostOverride
        self.cachePolicy = cachePolicy
        self.priority = priority
        self.loadDataIntoMemory = loadDataIntoMemory
    }
}

/// Loaded MP3 audio result with cached file URL and optional loaded audio bytes.
public struct BlazeMP3AssetResult: @unchecked Sendable {
    public let resolvedURL: URL
    public let localURL: URL
    public let avAsset: AVURLAsset
    public let data: Data
    public let isCacheHit: Bool

    public init(
        resolvedURL: URL,
        localURL: URL,
        avAsset: AVURLAsset,
        data: Data,
        isCacheHit: Bool
    ) {
        self.resolvedURL = resolvedURL
        self.localURL = localURL
        self.avAsset = avAsset
        self.data = data
        self.isCacheHit = isCacheHit
    }
}

/// Document download request for `.pdf` and other supported document formats.
public struct BlazeDocumentRequest: Sendable, Equatable {
    public let path: String
    public let documentType: BlazeDocumentType
    public let query: BlazeQueryBuilder
    public let headers: BlazeHeaders
    public let hostOverride: String?
    public let cachePolicy: BlazeCDNCachePolicy?
    public let priority: BlazeExecutionPriority?
    /// When `false`, skips reading file bytes into memory (`result.data` is empty) so viewers read directly from `localURL`.
    public let loadDataIntoMemory: Bool

    public init(
        path: String,
        documentType: BlazeDocumentType,
        query: BlazeQueryBuilder = BlazeQueryBuilder(),
        headers: BlazeHeaders = BlazeHeaders(),
        hostOverride: String? = nil,
        cachePolicy: BlazeCDNCachePolicy? = nil,
        priority: BlazeExecutionPriority? = nil,
        loadDataIntoMemory: Bool = true
    ) {
        self.path = path
        self.documentType = documentType
        self.query = query
        self.headers = headers
        self.hostOverride = hostOverride
        self.cachePolicy = cachePolicy
        self.priority = priority
        self.loadDataIntoMemory = loadDataIntoMemory
    }
}

/// Loaded document asset stored on disk with matching extension and mime type.
public struct BlazeDocumentResult: Sendable {
    public let resolvedURL: URL
    public let localURL: URL
    public let documentType: BlazeDocumentType
    public let data: Data
    public let isCacheHit: Bool

    public init(
        resolvedURL: URL,
        localURL: URL,
        documentType: BlazeDocumentType,
        data: Data,
        isCacheHit: Bool
    ) {
        self.resolvedURL = resolvedURL
        self.localURL = localURL
        self.documentType = documentType
        self.data = data
        self.isCacheHit = isCacheHit
    }
}
