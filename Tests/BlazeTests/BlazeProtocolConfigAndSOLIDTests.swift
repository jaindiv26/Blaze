import Foundation
import Testing
@testable import Blaze

private struct MinimalAPIConfig: BlazeClientConfiguring {
    let baseURL: URL
    let protocolClasses: [AnyClass]?

    init(baseURL: URL, protocolClasses: [AnyClass]? = nil) {
        self.baseURL = baseURL
        self.protocolClasses = protocolClasses
    }
}

private struct MinimalCDNConfig: BlazeCDNClientConfiguring {
    let baseURL: URL
    let protocolClasses: [AnyClass]?

    init(baseURL: URL, protocolClasses: [AnyClass]? = nil) {
        self.baseURL = baseURL
        self.protocolClasses = protocolClasses
    }
}

private struct MinimalWSConfig: BlazeWebSocketConfiguring {
    let url: URL
}

private struct SimpleDTO: Codable, Sendable, Equatable {
    let value: String
}

private final class SpyJSONDecoder: BlazeJSONDecoding, @unchecked Sendable {
    let callsLock = BlazeLock(0)
    func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        callsLock.withLock { $0 += 1 }
        return try JSONDecoder().decode(type, from: data)
    }
}

private final class SpyCache: BlazeAPIResponseCaching, @unchecked Sendable {
    private let entriesLock = BlazeLock<[String: BlazeCachedAPIResponse]>([:])
    let storeCallsLock = BlazeLock(0)
    let lookupCallsLock = BlazeLock(0)

    var inMemoryEntryCount: Int { entriesLock.value.count }
    var diskEntryCount: Int { 0 }

    func entry(for key: String) -> BlazeCachedAPIResponse? {
        lookupCallsLock.withLock { $0 += 1 }
        return entriesLock.value[key]
    }

    func store(_ response: BlazeCachedAPIResponse, for key: String) {
        storeCallsLock.withLock { $0 += 1 }
        entriesLock.withLock { $0[key] = response }
    }

    func purgeInMemory() {
        entriesLock.withLock { $0.removeAll() }
    }

    func clearAll() {
        purgeInMemory()
    }
}

private final class SpyCompressor: BlazePayloadCompressing, @unchecked Sendable {
    let contentEncodingToken = "x-spy"
    let decompressCallsLock = BlazeLock(0)

    func compress(_ data: Data) throws -> Data {
        data
    }

    func decompress(_ data: Data) throws -> Data {
        decompressCallsLock.withLock { $0 += 1 }
        return data
    }

    func decompressIfNeeded(_ data: Data, contentEncoding: String?, wasDecodedByTransport: Bool) throws -> Data {
        decompressCallsLock.withLock { $0 += 1 }
        return data
    }
}

@Suite("Blaze Segregated Protocol Configuration & SOLID/DIP")
struct BlazeProtocolConfigAndSOLIDTests {
    @Test("Minimal BlazeClientConfiguring defaults all optional capabilities OFF and selects Foundation JSONDecoder in DEBUG")
    func minimalAPIConfigDefaults() {
        let minimal = MinimalAPIConfig(baseURL: URL(string: "https://api.example.com")!)
        let structConfig = BlazeConfiguration(baseURL: URL(string: "https://api.example.com")!)

        for config in [minimal as any BlazeClientConfiguring, structConfig as any BlazeClientConfiguring] {
            #expect(config.sslPinningEnabled == false)
            #expect(config.enableHTTP3 == false)
            #expect(config.enableBrotliResponseDecompression == false)
            #expect(config.enableBrotliRequestBodyCompression == false)
            #expect(config.captureBackendErrorBody == false)
            #expect(config.exponentialBackoffPolicy == nil)
            #expect(config.networkRetryPolicy == nil)
            #expect(config.defaultCachePolicy == .networkOnly)
            #expect(config.responseCacheMemoryLimitBytes == 0)
            #expect(config.responseCacheDiskLimitBytes == 0)
            #expect(config.circuitBreakerPolicy == nil)
            #expect(config.rateLimiterPolicy == nil)
            #expect(config.enableRequestCoalescing == false)
            #expect(config.enableAutomaticMemoryWarningPurge == false)
            #expect(config.requestAdapters.isEmpty)
            #expect(config.authRefreshHandler == nil)
            #expect(config.enableMetricsTracking == false)
            #expect(config.enableInterceptorLogging == false)
            #expect(config.interceptors.isEmpty)
            #expect(config.userAgentConfiguration == nil)
            #expect(config.backgroundSessionIdentifier == nil)

            #if DEBUG
            #expect(config.useZippyJSON == false)
            #else
            #expect(config.useZippyJSON == true)
            #endif
        }

        #if DEBUG
        #expect(BlazeJSONParser.defaultUseZippyJSON == false)
        #else
        #expect(BlazeJSONParser.defaultUseZippyJSON == true)
        #endif
    }

    @Test("Minimal BlazeCDNClientConfiguring and BlazeWebSocketConfiguring default all optional capabilities OFF")
    func minimalCDNAndWebSocketDefaults() {
        let minimalCDN = MinimalCDNConfig(baseURL: URL(string: "https://cdn.example.com")!)
        let structCDN = BlazeCDNConfiguration(baseURL: URL(string: "https://cdn.example.com")!)

        for config in [minimalCDN as any BlazeCDNClientConfiguring, structCDN as any BlazeCDNClientConfiguring] {
            #expect(config.sslPinningEnabled == false)
            #expect(config.bucketPolicy.enabled == false)
            #expect(config.defaultCachePolicy == .reloadIgnoringCache)
            #expect(config.memoryCacheSizeLimitBytes == 0)
            #expect(config.diskCacheSizeLimitBytes == 0)
            #expect(config.enableHTTP3 == false)
            #expect(config.enableAutomaticMemoryWarningPurge == false)
            #expect(config.exponentialBackoffPolicy == nil)
            #expect(config.networkRetryPolicy == nil)
            #expect(config.enableMetricsTracking == false)
            #expect(config.enableInterceptorLogging == false)
            #expect(config.userAgentConfiguration == nil)
        }

        let minimalWS = MinimalWSConfig(url: URL(string: "wss://ws.example.com")!)
        let structWS = BlazeWebSocketConfiguration(url: URL(string: "wss://ws.example.com")!)
        for ws in [minimalWS as any BlazeWebSocketConfiguring, structWS as any BlazeWebSocketConfiguring] {
            #expect(ws.pingInterval == nil)
            #expect(ws.autoReconnect == false)
            #expect(ws.maxReconnectAttempts == 0)
            #expect(ws.waitForConnectivityBeforeReconnect == false)
            #expect(ws.userAgentConfiguration == nil)
        }
    }

    @Test("Bare BlazeClient with protocol-only config does not inject User-Agent or Brotli Accept-Encoding")
    func bareClientDoesNotEnableOptionalHeadersOrTelemetry() async throws {
        let host = "minimal-api-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: host) }

        MockURLProtocol.register(host: host) { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (res, Data("{\"value\":\"ok\"}".utf8))
        }

        let client = BlazeClient(
            configuration: MinimalAPIConfig(
                baseURL: URL(string: "https://\(host)")!,
                protocolClasses: [MockURLProtocol.self]
            )
        )

        #expect(client.userAgentProvider == nil)
        #expect(client.circuitBreaker == nil)
        #expect(client.rateLimiter == nil)

        let response = try await client.send(AnyBlazeRequest<SimpleDTO>(path: "/ping"))
        #expect(response.value == SimpleDTO(value: "ok"))
        #expect(response.metric == nil)
        #expect(client.cachedResponseCount == 0)

        let recorded = try #require(MockURLProtocol.recordedRequests(for: host).first)
        #expect(recorded.headers["User-Agent"] == nil)
        #expect(recorded.headers["Accept-Encoding"] == nil)
        #expect(recorded.assumesHTTP3Capable == false)
    }

    @Test("Supports Dependency Inversion injection of custom JSON decoder, compressor, and cache")
    func dipCustomAbstractionsInjection() async throws {
        let host = "dip-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: host) }

        MockURLProtocol.register(host: host) { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (res, Data("{\"value\":\"dip\"}".utf8))
        }

        let spyDecoder = SpyJSONDecoder()
        let spyCache = SpyCache()
        let spyCompressor = SpyCompressor()

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableBrotliCompression: true,
                defaultCachePolicy: .returnCacheDataElseLoad(),
                protocolClasses: [MockURLProtocol.self]
            ),
            jsonDecoder: spyDecoder,
            compressor: spyCompressor,
            responseCache: spyCache
        )

        let first = try await client.send(AnyBlazeRequest<SimpleDTO>(path: "/dip"))
        #expect(first.value == SimpleDTO(value: "dip"))
        #expect(spyDecoder.callsLock.value == 1)
        #expect(spyCompressor.decompressCallsLock.value == 1)
        #expect(spyCache.storeCallsLock.value == 1)
        #expect(client.cachedResponseCount == 1)

        // Second call served from injected SpyCache without hitting MockURLProtocol again
        let second = try await client.send(AnyBlazeRequest<SimpleDTO>(path: "/dip"))
        #expect(second.value == SimpleDTO(value: "dip"))
        #expect(MockURLProtocol.recordedRequests(for: host).count == 1)
        #expect(spyCache.lookupCallsLock.value >= 2)
    }
}
