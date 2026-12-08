import Foundation

// MARK: - Dependency Inversion Abstractions

/// Abstraction over JSON payload decoding (`ZippyJSONDecoder` vs `Foundation.JSONDecoder` or custom decoders).
public protocol BlazeJSONDecoding: Sendable {
    func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T
}

/// Abstraction over payload compression/decompression codecs (e.g., Brotli).
public protocol BlazePayloadCompressing: Sendable {
    var contentEncodingToken: String { get }
    func compress(_ data: Data) throws -> Data
    func decompress(_ data: Data) throws -> Data
    func decompressIfNeeded(
        _ data: Data,
        contentEncoding: String?,
        wasDecodedByTransport: Bool
    ) throws -> Data
}

/// Cached HTTP response payload stored by `BlazeAPIResponseCaching`.
public struct BlazeCachedAPIResponse: Sendable, Equatable {
    public let data: Data
    public let statusCode: Int
    public let headers: BlazeHeaders
    public let url: URL?
    public let cachedAt: Date
    public let etag: String?
    public let lastModified: String?

    public init(
        data: Data,
        statusCode: Int,
        headers: BlazeHeaders,
        url: URL?,
        cachedAt: Date,
        etag: String?,
        lastModified: String?
    ) {
        self.data = data
        self.statusCode = statusCode
        self.headers = headers
        self.url = url
        self.cachedAt = cachedAt
        self.etag = etag
        self.lastModified = lastModified
    }
}

/// Abstraction over API response caching (in-memory, persistent disk, or custom stores).
public protocol BlazeAPIResponseCaching: Sendable {
    var inMemoryEntryCount: Int { get }
    var diskEntryCount: Int { get }
    func entry(for key: String) -> BlazeCachedAPIResponse?
    func store(_ response: BlazeCachedAPIResponse, for key: String)
    func purgeInMemory()
    func clearAll()
}

/// Abstraction over per-host circuit breakers.
public protocol BlazeCircuitBreaking: Actor {
    func currentState(for host: String) -> BlazeCircuitBreaker.State
    func checkAvailability(for host: String) throws
    func recordSuccess(for host: String)
    func recordFailure(for host: String, statusCode: Int?)
    func reset(host: String?)
}

/// Abstraction over per-host concurrency and sliding-window rate limiters.
public protocol BlazeRateLimiting: Actor {
    func acquire(host: String) async throws
    func release(host: String)
}

/// Abstraction over lifecycle metric tracking.
public protocol BlazeMetricsTracking: Actor {
    var isEnabled: Bool { get }
    func record(_ metric: BlazeAPIMetric) async
    @discardableResult
    func recordRenderingTime(requestID: UUID, durationMs: Double) async -> BlazeAPIMetric?
    func metric(for requestID: UUID) -> BlazeAPIMetric?
    func allMetrics() -> [BlazeAPIMetric]
    func clear()
}
