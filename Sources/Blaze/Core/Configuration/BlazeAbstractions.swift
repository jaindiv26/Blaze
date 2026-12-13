import Foundation

// MARK: - Dependency Inversion Abstractions

/// Abstraction over JSON payload decoding (`ZippyJSONDecoder` vs `Foundation.JSONDecoder` or custom decoders).
public protocol BlazeJSONDecoding: Sendable {
    func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T
}

/// Optional capability protocol enabling custom `BlazeJSONDecoding` implementations
/// to receive per-request `BlazeJSONDecodingOptions` without concrete type downcasting.
public protocol BlazeJSONOptionsConfigurable: BlazeJSONDecoding {
    func configured(with options: BlazeJSONDecodingOptions) -> any BlazeJSONDecoding
}

/// Composable body-aware HTTP response validator invoked after status/MIME checks
/// and decompression, before JSON decoding. Throwing a retryable `BlazeError`
/// allows `BlazeResilientExecutor` to apply retry/backoff policies on e.g. HTTP 200 error envelopes.
public typealias BlazeResponseValidator = @Sendable (HTTPURLResponse, Data) async throws -> Void

/// Abstraction over payload compression/decompression codecs (e.g., Brotli).
public protocol BlazePayloadCompressing: Sendable {
    var contentEncodingToken: String { get }
    func compress(_ data: Data) throws -> Data
    func decompress(_ data: Data) throws -> Data
    func decompress(_ data: Data, maxDecompressedSize: Int) throws -> Data
    func decompressIfNeeded(
        _ data: Data,
        contentEncoding: String?,
        wasDecodedByTransport: Bool
    ) throws -> Data
    func decompressIfNeeded(
        _ data: Data,
        contentEncoding: String?,
        wasDecodedByTransport: Bool,
        maxDecompressedSize: Int
    ) throws -> Data
}

public extension BlazePayloadCompressing {
    func decompress(_ data: Data, maxDecompressedSize: Int) throws -> Data {
        let decoded = try decompress(data)
        if decoded.count > maxDecompressedSize {
            throw BlazeError.compressionFailed("Decompressed payload exceeded limit of \(maxDecompressedSize) bytes.")
        }
        return decoded
    }

    func decompressIfNeeded(
        _ data: Data,
        contentEncoding: String?,
        wasDecodedByTransport: Bool,
        maxDecompressedSize: Int
    ) throws -> Data {
        let decoded = try decompressIfNeeded(
            data,
            contentEncoding: contentEncoding,
            wasDecodedByTransport: wasDecodedByTransport
        )
        if decoded.count > maxDecompressedSize {
            throw BlazeError.compressionFailed("Decompressed payload exceeded limit of \(maxDecompressedSize) bytes.")
        }
        return decoded
    }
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
    public let varyHeaders: [String: String]?

    public init(
        data: Data,
        statusCode: Int,
        headers: BlazeHeaders,
        url: URL?,
        cachedAt: Date,
        etag: String?,
        lastModified: String?,
        varyHeaders: [String: String]? = nil
    ) {
        self.data = data
        self.statusCode = statusCode
        self.headers = headers
        self.url = url
        self.cachedAt = cachedAt
        self.etag = etag
        self.lastModified = lastModified
        self.varyHeaders = varyHeaders
    }

    public func matchesVaryHeaders(_ incomingHeaders: BlazeHeaders) -> Bool {
        BlazeHTTPCacheEvaluator.matchesVaryHeaders(varyHeaders, incomingHeaders: incomingHeaders)
    }
}

/// Abstraction over API response caching (in-memory, persistent disk, or custom stores).
public protocol BlazeAPIResponseCaching: Sendable {
    var inMemoryEntryCount: Int { get }
    var diskEntryCount: Int { get }
    func diskEntryCountAsync() async -> Int
    func entry(for key: String) -> BlazeCachedAPIResponse?
    func entryAsync(for key: String) async -> BlazeCachedAPIResponse?
    func store(_ response: BlazeCachedAPIResponse, for key: String)
    func storeAsync(_ response: BlazeCachedAPIResponse, for key: String) async
    func remove(for key: String)
    func removeAsync(for key: String) async
    func purgeInMemory()
    func clearAll()
}

public extension BlazeAPIResponseCaching {
    func diskEntryCountAsync() async -> Int {
        diskEntryCount
    }

    func entryAsync(for key: String) async -> BlazeCachedAPIResponse? {
        entry(for: key)
    }

    func storeAsync(_ response: BlazeCachedAPIResponse, for key: String) async {
        store(response, for: key)
    }

    func remove(for key: String) {}

    func removeAsync(for key: String) async {
        remove(for: key)
    }
}

/// Abstraction over per-host circuit breakers.
public protocol BlazeCircuitBreaking: Actor {
    func currentState(for host: String) -> BlazeCircuitBreaker.State
    func checkAvailability(for host: String) throws
    func recordSuccess(for host: String)
    func recordFailure(for host: String, statusCode: Int?)
    func releaseProbe(for host: String)
    func reset(host: String?)
}

public extension BlazeCircuitBreaking {
    func releaseProbe(for host: String) {}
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

/// Optional capability enabling lock-free synchronous inspection of whether metrics recording
/// is enabled, avoiding an actor hop on every request when metrics are disabled.
public protocol BlazeMetricsFastReadable: BlazeMetricsTracking {
    nonisolated var isMetricsEnabledFast: Bool { get }
}

/// Pluggable HTTP data transport abstraction enabling pure-Swift test doubles or custom network stacks
/// without requiring global `URLProtocol` registration.
public protocol BlazeNetworkTransport: Sendable {
    func executeDataTask(
        _ urlRequest: URLRequest,
        priority: BlazeExecutionPriority,
        progressHandler: @escaping @Sendable (BlazeTransferProgress) -> Void
    ) async throws -> (data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?)
}
