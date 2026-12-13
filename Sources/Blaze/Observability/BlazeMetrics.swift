import Foundation

/// Low-level HTTP transport metrics gathered from `URLSessionTaskMetrics`.
public struct BlazeTransportMetrics: Sendable, Equatable, Codable {
    public let networkProtocolName: String?
    public let dnsLookupMs: Double?
    public let tcpConnectMs: Double?
    public let tlsHandshakeMs: Double?
    public let ttfbMs: Double?
    public let wireBytesReceived: Int64
    public let decodedBytesReceived: Int64
    public let redirectCount: Int

    public init(
        networkProtocolName: String? = nil,
        dnsLookupMs: Double? = nil,
        tcpConnectMs: Double? = nil,
        tlsHandshakeMs: Double? = nil,
        ttfbMs: Double? = nil,
        wireBytesReceived: Int64 = 0,
        decodedBytesReceived: Int64 = 0,
        redirectCount: Int = 0
    ) {
        self.networkProtocolName = networkProtocolName
        self.dnsLookupMs = dnsLookupMs
        self.tcpConnectMs = tcpConnectMs
        self.tlsHandshakeMs = tlsHandshakeMs
        self.ttfbMs = ttfbMs
        self.wireBytesReceived = wireBytesReceived
        self.decodedBytesReceived = decodedBytesReceived
        self.redirectCount = redirectCount
    }

    internal static func from(_ sessionMetrics: URLSessionTaskMetrics) -> BlazeTransportMetrics {
        let lastTx = sessionMetrics.transactionMetrics.last { $0.resourceFetchType == .networkLoad }
            ?? sessionMetrics.transactionMetrics.last

        let dnsMs = Self.intervalMs(start: lastTx?.domainLookupStartDate, end: lastTx?.domainLookupEndDate)
        let connectMs = Self.intervalMs(start: lastTx?.connectStartDate, end: lastTx?.connectEndDate)
        let tlsMs = Self.intervalMs(start: lastTx?.secureConnectionStartDate, end: lastTx?.secureConnectionEndDate)
        let ttfbMs = Self.intervalMs(start: lastTx?.requestStartDate, end: lastTx?.responseStartDate)

        let totalWireBytes = sessionMetrics.transactionMetrics.reduce(Int64(0)) {
            $0 + $1.countOfResponseBodyBytesReceived
        }
        let totalDecodedBytes = sessionMetrics.transactionMetrics.reduce(Int64(0)) {
            $0 + $1.countOfResponseBodyBytesAfterDecoding
        }

        return BlazeTransportMetrics(
            networkProtocolName: lastTx?.networkProtocolName,
            dnsLookupMs: dnsMs,
            tcpConnectMs: connectMs,
            tlsHandshakeMs: tlsMs,
            ttfbMs: ttfbMs,
            wireBytesReceived: totalWireBytes,
            decodedBytesReceived: totalDecodedBytes,
            redirectCount: sessionMetrics.redirectCount
        )
    }

    private static func intervalMs(start: Date?, end: Date?) -> Double? {
        guard let start, let end else { return nil }
        return max(0, end.timeIntervalSince(start) * 1000.0)
    }
}

/// Detailed lifecycle timings and outcome metrics for an API request.
///
/// Notice: Request bodies and response bodies are never stored or exposed in metrics.
public struct BlazeAPIMetric: Sendable, Equatable, Codable, Identifiable {
    public enum Outcome: Sendable, Equatable, Codable {
        case success
        case failure(BlazeErrorType)
    }

    public var id: UUID { requestID }
    public let requestID: UUID
    public let method: BlazeHTTPMethod
    public let host: String
    public let path: String
    public let statusCode: Int?
    public let outcome: Outcome
    /// Time spent constructing the URL, isolating headers, and encoding the request body.
    public let initTimeMs: Double
    /// Network round-trip latency across attempts (including retries and decompression).
    public let networkTimeMs: Double
    /// Portion of `networkTimeMs` spent waiting in retry backoff or connectivity wait timers.
    public let backoffWaitTimeMs: Double
    /// Time spent decoding/parsing the payload (`ZippyJSONDecoder` or `JSONDecoder`).
    public let parsingTimeMs: Double
    /// Time spent rendering the parsed data in the UI (populated via `recordRenderingTime` when tracked).
    public var renderingTimeMs: Double?
    /// Indicates whether the response was served directly from the local API cache without network I/O.
    public let isCacheHit: Bool
    /// Total time (`init + network + parsing + (rendering ?? 0)`).
    public var totalTimeMs: Double {
        initTimeMs + networkTimeMs + parsingTimeMs + (renderingTimeMs ?? 0)
    }
    public let retryCount: Int
    /// Optional `URLSessionTaskMetrics` breakdown for the final attempt (`h3`/`h2`, DNS, TLS, TTFB, wire bytes).
    public let transport: BlazeTransportMetrics?
    /// Per-attempt transport metrics gathered across initial + retry attempts.
    public let attemptMetrics: [BlazeTransportMetrics]
    public let timestamp: Date

    public init(
        requestID: UUID,
        method: BlazeHTTPMethod,
        host: String,
        path: String,
        statusCode: Int?,
        outcome: Outcome,
        initTimeMs: Double,
        networkTimeMs: Double,
        backoffWaitTimeMs: Double = 0,
        parsingTimeMs: Double,
        renderingTimeMs: Double? = nil,
        isCacheHit: Bool = false,
        retryCount: Int,
        transport: BlazeTransportMetrics? = nil,
        attemptMetrics: [BlazeTransportMetrics] = [],
        timestamp: Date = Date()
    ) {
        self.requestID = requestID
        self.method = method
        self.host = host
        self.path = path
        self.statusCode = statusCode
        self.outcome = outcome
        self.initTimeMs = initTimeMs
        self.networkTimeMs = networkTimeMs
        self.backoffWaitTimeMs = backoffWaitTimeMs
        self.parsingTimeMs = parsingTimeMs
        self.renderingTimeMs = renderingTimeMs
        self.isCacheHit = isCacheHit
        self.retryCount = retryCount
        self.transport = transport
        self.attemptMetrics = attemptMetrics
        self.timestamp = timestamp
    }
}

/// Sink protocol for observing completed API metrics (and render completions).
public protocol BlazeMetricSink: Sendable {
    func didRecordMetric(_ metric: BlazeAPIMetric) async
}

/// Thread-safe metric tracker collecting API init, network, parsing, and rendering metrics
/// and streaming them to subscribers when `isEnabled` is `true`.
public actor BlazeMetricTracker: BlazeMetricsFastReadable {
    public let isEnabled: Bool
    public nonisolated var isMetricsEnabledFast: Bool { isEnabled }
    private let sinks: [any BlazeMetricSink]
    private var recordedByID: [UUID: BlazeAPIMetric] = [:]
    private var orderedIDs: [UUID] = []
    private var orderedHeadIndex: Int = 0
    private let maxStoredMetrics: Int
    private var continuations: [UUID: AsyncStream<BlazeAPIMetric>.Continuation] = [:]

    public init(
        isEnabled: Bool,
        sinks: [any BlazeMetricSink] = [],
        maxStoredMetrics: Int = 500
    ) {
        self.isEnabled = isEnabled
        self.sinks = sinks
        self.maxStoredMetrics = max(1, maxStoredMetrics)
    }

    /// Creates an `AsyncStream` delivering recorded and render-updated metrics.
    public func metricsStream() -> AsyncStream<BlazeAPIMetric> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(maxStoredMetrics)) { continuation in
            self.registerContinuation(id: id, continuation: continuation)
            continuation.onTermination = { _ in
                Task { await self.removeContinuation(id: id) }
            }
        }
    }

    public func record(_ metric: BlazeAPIMetric) async {
        guard isEnabled else { return }
        store(metric)
        await broadcast(metric)
    }

    /// Attaches rendering duration (in milliseconds) to a previously recorded metric and re-emits it.
    @discardableResult
    public func recordRenderingTime(requestID: UUID, durationMs: Double) async -> BlazeAPIMetric? {
        guard isEnabled else { return nil }
        guard var metric = recordedByID[requestID] else { return nil }
        metric.renderingTimeMs = max(0, durationMs)
        recordedByID[requestID] = metric
        await broadcast(metric)
        return metric
    }

    /// Measures synchronous view/layout work on caller's isolation and attaches `renderingTimeMs` to `requestID`.
    @discardableResult
    public func measureRender<T>(
        requestID: UUID,
        isolation: isolated (any Actor)? = #isolation,
        work: () throws -> T
    ) async rethrows -> T {
        let start = ContinuousClock.now
        let value = try work()
        let ms = start.duration(to: .now).milliseconds
        _ = await recordRenderingTime(requestID: requestID, durationMs: ms)
        return value
    }

    public func metric(for requestID: UUID) -> BlazeAPIMetric? {
        recordedByID[requestID]
    }

    public func allMetrics() -> [BlazeAPIMetric] {
        orderedIDs[orderedHeadIndex...].compactMap { recordedByID[$0] }
    }

    public func clear() {
        recordedByID.removeAll()
        orderedIDs.removeAll()
        orderedHeadIndex = 0
    }

    private func store(_ metric: BlazeAPIMetric) {
        if recordedByID[metric.requestID] == nil {
            orderedIDs.append(metric.requestID)
        }
        recordedByID[metric.requestID] = metric
        while (orderedIDs.count - orderedHeadIndex) > maxStoredMetrics {
            let evicted = orderedIDs[orderedHeadIndex]
            orderedHeadIndex += 1
            recordedByID.removeValue(forKey: evicted)
        }
        if orderedHeadIndex >= maxStoredMetrics && orderedHeadIndex * 2 >= orderedIDs.count {
            orderedIDs.removeFirst(orderedHeadIndex)
            orderedHeadIndex = 0
        }
    }

    private func broadcast(_ metric: BlazeAPIMetric) async {
        for continuation in continuations.values {
            continuation.yield(metric)
        }
        for sink in sinks {
            await sink.didRecordMetric(metric)
        }
    }

    private func registerContinuation(
        id: UUID,
        continuation: AsyncStream<BlazeAPIMetric>.Continuation
    ) {
        continuations[id] = continuation
    }

    private func removeContinuation(id: UUID) {
        continuations.removeValue(forKey: id)
    }
}

internal extension Duration {
    var milliseconds: Double {
        let components = self.components
        return Double(components.seconds) * 1000.0 + Double(components.attoseconds) / 1e15
    }
}
