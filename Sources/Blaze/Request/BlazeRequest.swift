import Foundation

/// Execution priority controlling both Swift Concurrency background Task priority
/// and underlying `URLSessionTask.priority`.
public enum BlazeExecutionPriority: Sendable, Equatable, CaseIterable {
    case background
    case utility
    case userInitiated
    case high

    public var taskPriority: TaskPriority {
        switch self {
        case .background: return .background
        case .utility: return .utility
        case .userInitiated: return .userInitiated
        case .high: return .high
        }
    }

    public var urlSessionTaskPriority: Float {
        switch self {
        case .background: return URLSessionTask.lowPriority
        case .utility: return 0.35
        case .userInitiated: return URLSessionTask.defaultPriority
        case .high: return URLSessionTask.highPriority
        }
    }
}

/// Sentinel response type for endpoints that return empty bodies (e.g., `204 No Content`, `HEAD`).
public struct BlazeEmptyResponse: Decodable, Sendable, Equatable {
    public init() {}
}

/// Cache policy for JSON API responses in `BlazeClient`.
public enum BlazeAPICachePolicy: Sendable, Equatable {
    /// Always fetch from the network (default).
    case networkOnly
    /// Return in-memory cached payload if younger than `maxAge` (or indefinitely when `nil`), otherwise fetch.
    case returnCacheDataElseLoad(maxAge: TimeInterval? = nil)
    /// Attach `If-None-Match` (`ETag`) / `If-Modified-Since` and reuse cached payload on `304 Not Modified`.
    case revalidateETag
}

/// Handle representing an active or scheduled request returned by `BlazeClient.enqueue(_:)`,
/// enabling explicit cancellation, progress observation, and awaiting the response.
public final class BlazeRequestHandle<Response: Sendable>: Sendable {
    public let requestID: UUID
    public let cancellationKey: String?
    private let task: Task<BlazeResponse<Response>, Error>
    private let onCancel: @Sendable () -> Void
    public let progress: AsyncStream<BlazeTransferProgress>
    public let uploadProgress: AsyncStream<BlazeTransferProgress>
    public let downloadProgress: AsyncStream<BlazeTransferProgress>

    internal init(
        requestID: UUID,
        cancellationKey: String?,
        task: Task<BlazeResponse<Response>, Error>,
        progress: AsyncStream<BlazeTransferProgress>,
        uploadProgress: AsyncStream<BlazeTransferProgress>? = nil,
        downloadProgress: AsyncStream<BlazeTransferProgress>? = nil,
        onCancel: @escaping @Sendable () -> Void
    ) {
        self.requestID = requestID
        self.cancellationKey = cancellationKey
        self.task = task
        self.progress = progress
        self.uploadProgress = uploadProgress ?? AsyncStream { $0.finish() }
        self.downloadProgress = downloadProgress ?? progress
        self.onCancel = onCancel
    }

    /// Awaits the decoded `BlazeResponse`. Throws `BlazeError.cancelled` if cancelled.
    public var value: BlazeResponse<Response> {
        get async throws {
            do {
                return try await task.value
            } catch {
                throw BlazeError.classify(error)
            }
        }
    }

    /// Cancels this request immediately, terminating any underlying `URLSessionTask`.
    public func cancel() {
        task.cancel()
        onCancel()
    }

    public var isCancelled: Bool {
        task.isCancelled
    }
}

/// Result of a streaming disk download via `BlazeClient.download(_:to:resumeData:)`.
public struct BlazeDownloadResult: Sendable, Equatable {
    public let requestID: UUID
    public let fileURL: URL
    public let statusCode: Int
    public let headers: BlazeHeaders
    public let sourceURL: URL?
    public let transport: BlazeTransportMetrics?

    public init(
        requestID: UUID,
        fileURL: URL,
        statusCode: Int,
        headers: BlazeHeaders,
        sourceURL: URL?,
        transport: BlazeTransportMetrics? = nil
    ) {
        self.requestID = requestID
        self.fileURL = fileURL
        self.statusCode = statusCode
        self.headers = headers
        self.sourceURL = sourceURL
        self.transport = transport
    }
}

/// Cancellable, resumable handle returned by `BlazeClient.download(_:to:resumeData:)`.
public final class BlazeDownloadHandle: Sendable {
    public let requestID: UUID
    public let cancellationKey: String?
    public let progress: AsyncStream<BlazeTransferProgress>
    public var downloadProgress: AsyncStream<BlazeTransferProgress> { progress }
    private let task: Task<BlazeDownloadResult, Error>
    private let onCancel: @Sendable () -> Void
    private let onCancelProducingResumeData: @Sendable () async -> Data?

    internal init(
        requestID: UUID,
        cancellationKey: String?,
        progress: AsyncStream<BlazeTransferProgress>,
        task: Task<BlazeDownloadResult, Error>,
        onCancel: @escaping @Sendable () -> Void,
        onCancelProducingResumeData: @escaping @Sendable () async -> Data?
    ) {
        self.requestID = requestID
        self.cancellationKey = cancellationKey
        self.progress = progress
        self.task = task
        self.onCancel = onCancel
        self.onCancelProducingResumeData = onCancelProducingResumeData
    }

    public var value: BlazeDownloadResult {
        get async throws {
            do {
                return try await task.value
            } catch {
                throw BlazeError.classify(error)
            }
        }
    }

    public func cancel() {
        task.cancel()
        onCancel()
    }

    /// Cancels the active `URLSessionDownloadTask` and returns opaque `resumeData` when available
    /// so the download can be resumed later via `resumeData:`.
    public func cancelProducingResumeData() async -> Data? {
        let resumeData = await onCancelProducingResumeData()
        task.cancel()
        return resumeData
    }

    public var isCancelled: Bool {
        task.isCancelled
    }
}

/// Protocol defining a strongly-typed API request in Blaze.
///
/// Conforming types define isolated per-request headers, content-type encoding,
/// fluent query builders, optional host overrides, cancellation keys, debounce windows,
/// idempotency keys, caching policy, outbound compression, and execution priority.
public protocol BlazeRequest: Sendable {
    associatedtype Response: Decodable & Sendable

    var method: BlazeHTTPMethod { get }
    var path: String { get }
    var hostOverride: String? { get }
    var baseURLOverride: URL? { get }
    /// Complete HTTP(S) URL used verbatim, bypassing host/path/query construction.
    var absoluteURL: URL? { get }
    /// Retain the bytes passed to the decoder on BlazeResponse.rawData.
    var captureResponseBody: Bool { get }
    var headers: BlazeHeaders { get }
    var query: BlazeQueryBuilder { get }
    var contentType: BlazeContentType { get }
    var body: BlazeRequestBody? { get }
    var executionPriority: BlazeExecutionPriority? { get }
    var timeoutInterval: TimeInterval? { get }
    var allowsRetry: Bool { get }
    var cancellationKey: String? { get }
    var debounceInterval: Duration? { get }
    var cachePolicy: BlazeAPICachePolicy? { get }
    var cacheScope: String? { get }
    var compressBody: Bool? { get }
    var idempotencyKey: String? { get }
    var jsonDecodingOptions: BlazeJSONDecodingOptions? { get }
    var requestAdapters: [any BlazeRequestAdapter] { get }
    var interceptors: [any BlazeInterceptor] { get }
    var redirectPolicy: BlazeRedirectPolicy? { get }
    var acceptableStatusCodes: ClosedRange<Int>? { get }
    var acceptableContentTypes: Set<String>? { get }
    var streamDecompressionEnabled: Bool? { get }
    var responseValidator: BlazeResponseValidator? { get }
}

public extension BlazeRequest {
    var hostOverride: String? { nil }
    var baseURLOverride: URL? { nil }
    var absoluteURL: URL? { nil }
    var captureResponseBody: Bool { false }
    var headers: BlazeHeaders { BlazeHeaders() }
    var query: BlazeQueryBuilder { BlazeQueryBuilder() }
    var contentType: BlazeContentType { .json }
    var body: BlazeRequestBody? { nil }
    var executionPriority: BlazeExecutionPriority? { nil }
    var timeoutInterval: TimeInterval? { nil }
    /// Safe by default: retries idempotent methods (`GET`, `HEAD`, `PUT`, `DELETE`, `OPTIONS`)
    /// or non-idempotent requests carrying an explicit `Idempotency-Key`.
    var allowsRetry: Bool {
        method.isIdempotent || idempotencyKey != nil || headers["Idempotency-Key"] != nil
    }
    var cancellationKey: String? { nil }
    var debounceInterval: Duration? { nil }
    var cachePolicy: BlazeAPICachePolicy? { nil }
    var cacheScope: String? { nil }
    var compressBody: Bool? { nil }
    var idempotencyKey: String? { nil }
    var jsonDecodingOptions: BlazeJSONDecodingOptions? { nil }
    var requestAdapters: [any BlazeRequestAdapter] { [] }
    var interceptors: [any BlazeInterceptor] { [] }
    var redirectPolicy: BlazeRedirectPolicy? { nil }
    var acceptableStatusCodes: ClosedRange<Int>? { nil }
    var acceptableContentTypes: Set<String>? { nil }
    var streamDecompressionEnabled: Bool? { nil }
    var responseValidator: BlazeResponseValidator? { nil }
}

/// Concrete convenience implementation of `BlazeRequest` for ad-hoc or builder-style calls.
public struct AnyBlazeRequest<Response: Decodable & Sendable>: BlazeRequest {
    public let method: BlazeHTTPMethod
    public let path: String
    public let hostOverride: String?
    public let baseURLOverride: URL?
    public let absoluteURL: URL?
    public let captureResponseBody: Bool
    public let headers: BlazeHeaders
    public let query: BlazeQueryBuilder
    public let contentType: BlazeContentType
    public let body: BlazeRequestBody?
    public let executionPriority: BlazeExecutionPriority?
    public let timeoutInterval: TimeInterval?
    public let allowsRetry: Bool
    public let cancellationKey: String?
    public let debounceInterval: Duration?
    public let cachePolicy: BlazeAPICachePolicy?
    public let cacheScope: String?
    public let compressBody: Bool?
    public let idempotencyKey: String?
    public let jsonDecodingOptions: BlazeJSONDecodingOptions?
    public let requestAdapters: [any BlazeRequestAdapter]
    public let interceptors: [any BlazeInterceptor]
    public let redirectPolicy: BlazeRedirectPolicy?
    public let acceptableStatusCodes: ClosedRange<Int>?
    public let acceptableContentTypes: Set<String>?
    public let streamDecompressionEnabled: Bool?
    public let responseValidator: BlazeResponseValidator?

    public init(
        method: BlazeHTTPMethod = .get,
        path: String,
        hostOverride: String? = nil,
        baseURLOverride: URL? = nil,
        headers: BlazeHeaders = BlazeHeaders(),
        query: BlazeQueryBuilder = BlazeQueryBuilder(),
        contentType: BlazeContentType = .json,
        body: BlazeRequestBody? = nil,
        executionPriority: BlazeExecutionPriority? = nil,
        timeoutInterval: TimeInterval? = nil,
        allowsRetry: Bool? = nil,
        cancellationKey: String? = nil,
        debounceInterval: Duration? = nil,
        cachePolicy: BlazeAPICachePolicy? = nil,
        cacheScope: String? = nil,
        compressBody: Bool? = nil,
        idempotencyKey: String? = nil,
        jsonDecodingOptions: BlazeJSONDecodingOptions? = nil,
        requestAdapters: [any BlazeRequestAdapter] = [],
        interceptors: [any BlazeInterceptor] = [],
        redirectPolicy: BlazeRedirectPolicy? = nil,
        acceptableStatusCodes: ClosedRange<Int>? = nil,
        acceptableContentTypes: Set<String>? = nil,
        streamDecompressionEnabled: Bool? = nil,
        responseValidator: BlazeResponseValidator? = nil,
        absoluteURL: URL? = nil,
        captureResponseBody: Bool = false
    ) {
        self.method = method
        self.path = path
        self.hostOverride = hostOverride
        self.baseURLOverride = baseURLOverride
        self.absoluteURL = absoluteURL
        self.captureResponseBody = captureResponseBody
        self.headers = headers
        self.query = query
        self.contentType = contentType
        self.body = body
        self.executionPriority = executionPriority
        self.timeoutInterval = timeoutInterval
        self.allowsRetry = allowsRetry ?? (method.isIdempotent || idempotencyKey != nil || headers["Idempotency-Key"] != nil)
        self.cancellationKey = cancellationKey
        self.debounceInterval = debounceInterval
        self.cachePolicy = cachePolicy
        self.cacheScope = cacheScope
        self.compressBody = compressBody
        self.idempotencyKey = idempotencyKey
        self.jsonDecodingOptions = jsonDecodingOptions
        self.requestAdapters = requestAdapters
        self.interceptors = interceptors
        self.redirectPolicy = redirectPolicy
        self.acceptableStatusCodes = acceptableStatusCodes
        self.acceptableContentTypes = acceptableContentTypes
        self.streamDecompressionEnabled = streamDecompressionEnabled
        self.responseValidator = responseValidator
    }
}
