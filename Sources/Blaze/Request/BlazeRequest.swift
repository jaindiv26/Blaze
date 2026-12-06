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

/// Sentinel response type for endpoints that return empty bodies (e.g., `204 No Content`).
public struct BlazeEmptyResponse: Decodable, Sendable, Equatable {
    public init() {}
}

/// Handle representing an active or scheduled request returned by `BlazeClient.enqueue(_:)`,
/// enabling explicit cancellation, progress observation, and awaiting the response.
public final class BlazeRequestHandle<Response: Sendable>: Sendable {
    public let requestID: UUID
    public let cancellationKey: String?
    private let task: Task<BlazeResponse<Response>, Error>
    private let onCancel: @Sendable () -> Void
    public let progress: AsyncStream<BlazeTransferProgress>

    internal init(
        requestID: UUID,
        cancellationKey: String?,
        task: Task<BlazeResponse<Response>, Error>,
        progress: AsyncStream<BlazeTransferProgress>,
        onCancel: @escaping @Sendable () -> Void
    ) {
        self.requestID = requestID
        self.cancellationKey = cancellationKey
        self.task = task
        self.progress = progress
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

/// Protocol defining a strongly-typed API request in Blaze.
///
/// Conforming types define isolated per-request headers, content-type encoding,
/// fluent query builders, optional host overrides, cancellation keys, debounce windows, and priority.
public protocol BlazeRequest: Sendable {
    associatedtype Response: Decodable & Sendable

    var method: BlazeHTTPMethod { get }
    var path: String { get }
    var hostOverride: String? { get }
    var baseURLOverride: URL? { get }
    var headers: BlazeHeaders { get }
    var query: BlazeQueryBuilder { get }
    var contentType: BlazeContentType { get }
    var body: BlazeRequestBody? { get }
    var executionPriority: BlazeExecutionPriority? { get }
    var timeoutInterval: TimeInterval? { get }
    var allowsRetry: Bool { get }
    var cancellationKey: String? { get }
    var debounceInterval: Duration? { get }
}

public extension BlazeRequest {
    var hostOverride: String? { nil }
    var baseURLOverride: URL? { nil }
    var headers: BlazeHeaders { BlazeHeaders() }
    var query: BlazeQueryBuilder { BlazeQueryBuilder() }
    var contentType: BlazeContentType { .json }
    var body: BlazeRequestBody? { nil }
    var executionPriority: BlazeExecutionPriority? { nil }
    var timeoutInterval: TimeInterval? { nil }
    var allowsRetry: Bool { true }
    var cancellationKey: String? { nil }
    var debounceInterval: Duration? { nil }
}

/// Concrete convenience implementation of `BlazeRequest` for ad-hoc or builder-style calls.
public struct AnyBlazeRequest<Response: Decodable & Sendable>: BlazeRequest {
    public let method: BlazeHTTPMethod
    public let path: String
    public let hostOverride: String?
    public let baseURLOverride: URL?
    public let headers: BlazeHeaders
    public let query: BlazeQueryBuilder
    public let contentType: BlazeContentType
    public let body: BlazeRequestBody?
    public let executionPriority: BlazeExecutionPriority?
    public let timeoutInterval: TimeInterval?
    public let allowsRetry: Bool
    public let cancellationKey: String?
    public let debounceInterval: Duration?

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
        allowsRetry: Bool = true,
        cancellationKey: String? = nil,
        debounceInterval: Duration? = nil
    ) {
        self.method = method
        self.path = path
        self.hostOverride = hostOverride
        self.baseURLOverride = baseURLOverride
        self.headers = headers
        self.query = query
        self.contentType = contentType
        self.body = body
        self.executionPriority = executionPriority
        self.timeoutInterval = timeoutInterval
        self.allowsRetry = allowsRetry
        self.cancellationKey = cancellationKey
        self.debounceInterval = debounceInterval
    }
}
