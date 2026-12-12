import Compression
import CryptoKit
import Foundation
import Security
import Testing
@testable import Blaze

@Suite("Blaze Engineering Audit Hardening & Alamofire Parity Tests")
struct BlazeAuditHardeningTests {
    private struct SimpleDTO: Codable, Sendable, Equatable {
        let id: String
        let count: Int
    }

    private struct SnakeCasePayload: Codable, Sendable, Equatable {
        let firstName: String
        let emptyNote: String
    }

    private struct TestRequest<Response: Decodable & Sendable>: BlazeRequest {
        var method: BlazeHTTPMethod = .get
        var path: String
        var hostOverride: String? = nil
        var baseURLOverride: URL? = nil
        var headers: BlazeHeaders = BlazeHeaders()
        var query: BlazeQueryBuilder = BlazeQueryBuilder()
        var contentType: BlazeContentType = .json
        var body: BlazeRequestBody? = nil
        var executionPriority: BlazeExecutionPriority? = nil
        var timeoutInterval: TimeInterval? = nil
        var allowsRetry: Bool = true
        var cancellationKey: String? = nil
        var debounceInterval: Duration? = nil
        var cachePolicy: BlazeAPICachePolicy? = nil
        var cacheScope: String? = nil
        var compressBody: Bool? = nil
        var idempotencyKey: String? = nil
        var jsonDecodingOptions: BlazeJSONDecodingOptions? = nil
        var requestAdapters: [any BlazeRequestAdapter] = []
        var interceptors: [any BlazeInterceptor] = []
        var redirectPolicy: BlazeRedirectPolicy? = nil
        var acceptableStatusCodes: ClosedRange<Int>? = nil
        var acceptableContentTypes: Set<String>? = nil
        var streamDecompressionEnabled: Bool? = nil
    }

    private final class CapturingInterceptor: BlazeInterceptor, @unchecked Sendable {
        let adaptedEvents = BlazeLock<[BlazeInterceptorRequestContext]>([])
        let retryEvents = BlazeLock<[(Int, TimeInterval, BlazeError)]>([])
        let logEntries = BlazeLock<[BlazeNetworkLogEntry]>([])

        func willSend(context: BlazeInterceptorRequestContext) async {}

        func didAdaptRequest(context: BlazeInterceptorRequestContext) async {
            adaptedEvents.withLock { $0.append(context) }
        }

        func willRetry(
            context: BlazeInterceptorRequestContext,
            error: BlazeError,
            nextAttempt: Int,
            delaySeconds: TimeInterval
        ) async {
            retryEvents.withLock { $0.append((nextAttempt, delaySeconds, error)) }
        }

        func didComplete(entry: BlazeNetworkLogEntry) async {
            logEntries.withLock { $0.append(entry) }
        }
    }

    private struct TaggingAdapter: BlazeRequestAdapter {
        let headerName: String
        let headerValue: String

        func adapt(_ urlRequest: URLRequest, context: BlazeAdapterContext) async throws -> URLRequest {
            var copy = urlRequest
            copy.setValue(headerValue, forHTTPHeaderField: headerName)
            return copy
        }
    }

    private final class FailingRefreshHandler: BlazeAuthRefreshHandler, @unchecked Sendable {
        let calls = BlazeLock(0)
        func refreshCredentials() async throws {
            calls.withLock { $0 += 1 }
            throw BlazeError.backendFailure(statusCode: 403, headers: BlazeHeaders(), bodyData: nil)
        }
    }

    private final class BodyCheckingAuthRefresher: BlazeAuthRefreshHandler, @unchecked Sendable {
        let calls = BlazeLock(0)
        let currentToken = BlazeLock("expired")

        func shouldAttemptRefresh(statusCode: Int, headers: BlazeHeaders, responseData: Data?, attempt: Int) -> Bool {
            guard statusCode == 401 && attempt == 0 else { return false }
            let text = responseData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            return text.contains("TOKEN_EXPIRED")
        }

        func refreshCredentials() async throws {
            calls.withLock { $0 += 1 }
            currentToken.setValue("refreshed-ok")
        }
    }

    private struct DynamicTokenAdapter: BlazeRequestAdapter {
        let tokenLock: BlazeLock<String>
        func adapt(_ urlRequest: URLRequest, context: BlazeAdapterContext) async throws -> URLRequest {
            var copy = urlRequest
            copy.setValue("Bearer \(tokenLock.value)", forHTTPHeaderField: "Authorization")
            return copy
        }
    }

    private final class MockTransport: BlazeNetworkTransport, @unchecked Sendable {
        let handler: @Sendable (URLRequest) async throws -> (data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?)
        init(_ handler: @escaping @Sendable (URLRequest) async throws -> (data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?)) {
            self.handler = handler
        }
        func executeDataTask(
            _ urlRequest: URLRequest,
            priority: BlazeExecutionPriority,
            progressHandler: @escaping @Sendable (BlazeTransferProgress) -> Void
        ) async throws -> (data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?) {
            try await handler(urlRequest)
        }
    }

    // MARK: - 1. Download Metrics Barrier, Progress & Delegate Cleanup

    @Test("Download result captures transport safely with zero metrics leak and delegate dataTask emits progress")
    func downloadTransportMetricsAndDelegateProgress() async throws {
        let host = "dl-metrics-\(UUID().uuidString.lowercased()).test"
        defer { MockURLProtocol.unregister(host: host) }

        let largePayload = Data(repeating: 0x41, count: 64 * 1024)
        MockURLProtocol.register(host: host) { req in
            if req.url?.path == "/file" {
                let res = HTTPURLResponse(
                    url: req.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/octet-stream", "Content-Length": "\(largePayload.count)"]
                )!
                return (res, largePayload)
            }
            let json = Data(#"{"id":"ok","count":1}"#.utf8)
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json", "Content-Length": "\(json.count)"]
            )!
            return (res, json)
        }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        let destURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("blaze-hardening-dl-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: destURL) }

        let dlHandle = client.download(TestRequest<BlazeEmptyResponse>(path: "/file"), to: destURL)
        let dlResult = try await dlHandle.value
        #expect(dlResult.statusCode == 200)
        #expect(try Data(contentsOf: dlResult.fileURL) == largePayload)
        #expect(client.trustDelegate.pendingMetricsCountForTesting == 0)

        let dataHandle = client.enqueue(TestRequest<SimpleDTO>(path: "/json"))
        let progressEvents = BlazeLock<[BlazeTransferProgress]>([])
        let watcher = Task {
            for await event in dataHandle.progress {
                progressEvents.withLock { $0.append(event) }
            }
        }
        let response = try await dataHandle.value
        await watcher.value
        #expect(response.value == SimpleDTO(id: "ok", count: 1))
        #expect(!progressEvents.value.isEmpty)
        #expect(progressEvents.value.last?.bytesTransferred == Int64(#"{"id":"ok","count":1}"#.utf8.count))
    }

    // MARK: - 2. WebSocket Zero Retain Cycle, Bounded Stream & Outbound Tail Preservation

    @Test("BlazeWebSocketClient deallocates without retain cycle and buffers bounded messages")
    func webSocketWeakDeallocationAndBoundedStream() async throws {
        weak var weakClient: BlazeWebSocketClient?
        var retainedStream: AsyncThrowingStream<BlazeWebSocketMessage, Error>?

        do {
            let client = BlazeWebSocketClient(
                configuration: BlazeWebSocketConfiguration(
                    url: URL(string: "wss://127.0.0.1:9/ws")!,
                    maxBufferedOutboundMessages: 5
                )
            )
            weakClient = client

            try await client.send(text: "queued-1")
            try await client.send(text: "queued-2")

            // Holding the stream itself must not retain the client via onTermination
            retainedStream = await client.messages(bufferingPolicy: .bufferingNewest(2))
        }

        _ = retainedStream
        for _ in 0..<20 where weakClient != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(weakClient == nil)
        retainedStream = nil
    }

    // MARK: - 3. Cache Ignored Headers, Extended Coalescing Key & Corrupt Cache Eviction

    @Test("API cache honors cacheIgnoredHeaders, isolates coalescing keys, and evicts corrupt cache entries")
    func cacheIgnoredHeadersCoalescingAndCorruptEviction() async throws {
        let host = "cache-hardening-\(UUID().uuidString.lowercased()).test"
        defer { MockURLProtocol.unregister(host: host) }

        let networkHits = BlazeLock(0)
        MockURLProtocol.register(host: host) { req in
            let n = networkHits.withLock { c -> Int in c += 1; return c }
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "application/json",
                    "Cache-Control": "max-age=60"
                ]
            )!
            return (res, Data(#"{"id":"net-\#(n)","count":\#(n)}"#.utf8))
        }

        let cache = BlazeTwoTierResponseCache(
            memoryLimitBytes: 1024 * 1024,
            diskLimitBytes: 0,
            namespace: "hardening-\(UUID().uuidString)"
        )
        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableMetricsTracking: true,
                enableRequestCoalescing: true,
                defaultCachePolicy: .returnCacheDataElseLoad(maxAge: 60),
                responseCacheMemoryLimitBytes: 1024 * 1024,
                protocolClasses: [MockURLProtocol.self],
                cacheIgnoredHeaders: ["x-trace-id", "user-agent"]
            ),
            responseCache: cache,
            startNetworkMonitor: false
        )

        var req1 = TestRequest<SimpleDTO>(path: "/item")
        req1.headers = ["X-Trace-ID": "trace-1"]
        var req2 = TestRequest<SimpleDTO>(path: "/item")
        req2.headers = ["X-Trace-ID": "trace-2"]
        var reqTenantB = TestRequest<SimpleDTO>(path: "/item")
        reqTenantB.headers = ["X-Tenant": "tenant-B", "X-Trace-ID": "trace-3"]

        let r1 = try await client.send(req1)
        let r2 = try await client.send(req2)
        let r3 = try await client.send(reqTenantB)

        #expect(r1.value.id == "net-1")
        #expect(r2.value.id == "net-1")
        #expect(r2.metric?.isCacheHit == true)
        #expect(r3.value.id == "net-2")
        #expect(networkHits.value == 2)

        // Seed corrupt JSON directly into cache key and confirm automatic eviction + clean recovery
        let corruptReq = TestRequest<SimpleDTO>(path: "/corrupt")
        let corruptURLReq = try client.buildURLRequest(corruptReq)
        let corruptURL = try #require(corruptURLReq.url)
        let corruptKey = client.cacheKey(
            for: corruptReq,
            resolvedURL: corruptURL,
            effectiveHeaders: BlazeHeaderExtractor.extract(from: corruptURLReq.allHTTPHeaderFields)
        )
        await cache.storeAsync(
            BlazeCachedAPIResponse(
                data: Data("{not-valid-json".utf8),
                statusCode: 200,
                headers: ["Cache-Control": "max-age=60"],
                url: corruptURL,
                cachedAt: Date(),
                etag: nil,
                lastModified: nil
            ),
            for: corruptKey
        )
        let recovered = try await client.send(corruptReq)
        #expect(recovered.value.id == "net-3")
        #expect(networkHits.value == 3)
        #expect(await cache.entryAsync(for: corruptKey)?.data != Data("{not-valid-json".utf8))

        // Different per-request acceptableStatusCodes must produce distinct coalescing/cache keys
        let slowHits = BlazeLock(0)
        MockURLProtocol.register(host: host) { req in
            _ = slowHits.withLock { $0 += 1 }
            Thread.sleep(forTimeInterval: 0.05)
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 202,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (res, Data(#"{"id":"accepted","count":202}"#.utf8))
        }
        var strictReq = TestRequest<SimpleDTO>(path: "/status-diff", cachePolicy: .networkOnly)
        strictReq.acceptableStatusCodes = 200...200
        var lenientReq = TestRequest<SimpleDTO>(path: "/status-diff", cachePolicy: .networkOnly)
        lenientReq.acceptableStatusCodes = 200...202

        async let strictCall: BlazeResponse<SimpleDTO> = client.send(strictReq)
        async let lenientCall: BlazeResponse<SimpleDTO> = client.send(lenientReq)
        let okLenient = try await lenientCall
        #expect(okLenient.statusCode == 202)
        do {
            _ = try await strictCall
            Issue.record("Expected strict status validation to throw BlazeError")
        } catch is BlazeError {
            // Expected status failure
        }
        #expect(slowHits.value == 2)
    }

    // MARK: - 4. Executor Overall Timeout, Decoupled 401 Refresh & Breaker Isolation

    @Test("Executor enforces overallTimeout, decouples 401 refresh from retry budget, and isolates auth failure from breaker")
    func executorTimeoutAuthBudgetAndBreakerIsolation() async throws {
        // 1) overallTimeout cancels mid-flight delay
        let executor = BlazeResilientExecutor(
            baseURL: URL(string: "https://deadline.test")!,
            exponentialBackoffPolicy: .default,
            networkRetryPolicy: .default,
            overallTimeout: 0.06,
            maxTotalRetries: 3,
            requestAdapters: [],
            authRefreshHandler: nil,
            authCoordinator: BlazeAuthRefreshCoordinator(),
            circuitBreaker: nil,
            rateLimiter: nil,
            interceptors: [],
            redactedQueryParameters: [],
            metricsTracker: BlazeMetricTracker(isEnabled: false)
        )
        do {
            _ = try await executor.execute(
                requestID: UUID(),
                method: .get,
                baseRequest: URLRequest(url: URL(string: "https://deadline.test/slow")!),
                allowsRetry: true,
                allow304: false,
                captureBackendErrorBody: false
            ) { _ in
                try await Task.sleep(for: .milliseconds(300))
                return .success(Data(), statusCode: 200, headers: BlazeHeaders(), metrics: nil)
            }
            Issue.record("Expected overallTimeout to throw BlazeResilientFailure")
        } catch let failure as BlazeResilientFailure {
            #expect(failure.error.isNetworkError)
        }

        // 2) maxTotalRetries: 0 still allows body-aware 401 refresh + single replay, and auth refresh failure does NOT trip breaker
        let host = "auth-budget-\(UUID().uuidString.lowercased()).test"
        defer { MockURLProtocol.unregister(host: host) }

        let bodyRefresher = BodyCheckingAuthRefresher()
        let tokenAdapter = DynamicTokenAdapter(tokenLock: bodyRefresher.currentToken)
        let breaker = BlazeCircuitBreaker(policy: BlazeCircuitBreakerPolicy(failureThreshold: 1, cooldownDuration: 5))

        MockURLProtocol.register(host: host) { req in
            let auth = req.value(forHTTPHeaderField: "Authorization") ?? ""
            if auth == "Bearer expired" {
                let res = HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (res, Data(#"{"error":"TOKEN_EXPIRED"}"#.utf8))
            }
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (res, Data(#"{"id":"ok-after-refresh","count":9}"#.utf8))
        }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                maxTotalRetries: 0,
                protocolClasses: [MockURLProtocol.self],
                requestAdapters: [tokenAdapter],
                authRefreshHandler: bodyRefresher
            ),
            circuitBreaker: breaker,
            startNetworkMonitor: false
        )

        let res = try await client.send(TestRequest<SimpleDTO>(path: "/me"))
        #expect(res.value == SimpleDTO(id: "ok-after-refresh", count: 9))
        #expect(bodyRefresher.calls.value == 1)

        // Failing auth refresh must NOT trip host circuit breaker
        let failAuthHost = "auth-fail-\(UUID().uuidString.lowercased()).test"
        defer { MockURLProtocol.unregister(host: failAuthHost) }
        MockURLProtocol.register(host: failAuthHost) { req in
            (HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: "HTTP/1.1", headerFields: nil)!, Data())
        }
        let failRefresher = FailingRefreshHandler()
        let isolatedClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(failAuthHost)")!,
                maxTotalRetries: 0,
                protocolClasses: [MockURLProtocol.self],
                authRefreshHandler: failRefresher
            ),
            circuitBreaker: breaker,
            startNetworkMonitor: false
        )
        await #expect(throws: BlazeError.self) {
            _ = try await isolatedClient.send(TestRequest<SimpleDTO>(path: "/secure"))
        }
        #expect(await breaker.currentState(for: failAuthHost) == .closed)

        // Half-open probe that exhausts retries on 503 transitions cleanly to .open
        let probeHost = "probe-\(UUID().uuidString.lowercased()).test"
        defer { MockURLProtocol.unregister(host: probeHost) }
        MockURLProtocol.register(host: probeHost) { req in
            (HTTPURLResponse(url: req.url!, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: nil)!, Data())
        }
        let probeBreaker = BlazeCircuitBreaker(policy: BlazeCircuitBreakerPolicy(failureThreshold: 1, cooldownDuration: 0.05))
        let probeClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(probeHost)")!,
                enableExponentialBackoffRetry: false,
                protocolClasses: [MockURLProtocol.self]
            ),
            circuitBreaker: probeBreaker,
            startNetworkMonitor: false
        )
        await #expect(throws: BlazeError.self) {
            _ = try await probeClient.send(TestRequest<SimpleDTO>(path: "/flaky"))
        }
        #expect(await probeBreaker.currentState(for: probeHost) == .open)
        try await Task.sleep(for: .milliseconds(70))
        // Half-open probe runs and fails with 503 -> must re-open cleanly
        await #expect(throws: BlazeError.self) {
            _ = try await probeClient.send(TestRequest<SimpleDTO>(path: "/flaky"))
        }
        #expect(await probeBreaker.currentState(for: probeHost) == .open)
    }

    // MARK: - 5. Rate Limiter FIFO Window Non-Starvation

    @Test("BlazeRateLimiter reserves window slots in FIFO order without starvation or leaks")
    func rateLimiterFIFOWindowReservation() async throws {
        let limiter = BlazeRateLimiter(
            policy: BlazeRateLimiterPolicy(
                maxConcurrentRequestsPerHost: 2,
                maxRequestsPerWindow: 2,
                windowDuration: 0.08
            )
        )

        let orderLock = BlazeLock<[Int]>([])
        let t1 = Task {
            try await limiter.acquire(host: "fifo.test")
            orderLock.withLock { $0.append(1) }
            await limiter.release(host: "fifo.test")
        }
        try await Task.sleep(for: .milliseconds(5))
        let t2 = Task {
            try await limiter.acquire(host: "fifo.test")
            orderLock.withLock { $0.append(2) }
            await limiter.release(host: "fifo.test")
        }
        try await t1.value
        try await t2.value

        let t3 = Task {
            try await limiter.acquire(host: "fifo.test")
            orderLock.withLock { $0.append(3) }
            await limiter.release(host: "fifo.test")
        }
        try await Task.sleep(for: .milliseconds(10))
        let t4 = Task {
            try await limiter.acquire(host: "fifo.test")
            orderLock.withLock { $0.append(4) }
            await limiter.release(host: "fifo.test")
        }

        try await t3.value
        try await t4.value
        #expect(orderLock.value == [1, 2, 3, 4])

        // Concurrency slots cleanly released so subsequent post-window acquisition completes without leak
        try await Task.sleep(for: .milliseconds(90))
        try await limiter.acquire(host: "fifo.test")
        await limiter.release(host: "fifo.test")
    }

    // MARK: - 6. Streaming File Compression, Streaming Decompressors & streamBytes Decompression

    @Test("BlazeBrotliCodec.compressFile and BlazeStreamingDecompressor support Brotli, gzip, deflate, and streamBytes decompression")
    func streamingCompressionAndDecompression() async throws {
        let bigText = String(repeating: "blaze-streaming-chunk-payload-0123456789-", count: 3500)
        let rawData = Data(bigText.utf8)

        let srcURL = FileManager.default.temporaryDirectory.appendingPathComponent("src-\(UUID().uuidString).txt")
        let dstURL = FileManager.default.temporaryDirectory.appendingPathComponent("dst-\(UUID().uuidString).br")
        defer {
            try? FileManager.default.removeItem(at: srcURL)
            try? FileManager.default.removeItem(at: dstURL)
        }
        try rawData.write(to: srcURL)
        try BlazeBrotliCodec.compressFile(at: srcURL, to: dstURL, chunkSize: 16 * 1024)
        let compressedFileBytes = try Data(contentsOf: dstURL)
        #expect(compressedFileBytes.count < rawData.count)
        let restoredFromFile = try BlazeBrotliCodec.decompress(compressedFileBytes)
        #expect(restoredFromFile == rawData)

        // Streaming Brotli decompressor across tiny 511-byte chunks
        let brStream = try BlazeStreamingDecompressor(algorithm: .brotli, maxDecompressedSize: rawData.count + 1024)
        var brOut = Data()
        var offset = 0
        while offset < compressedFileBytes.count {
            let end = min(compressedFileBytes.count, offset + 511)
            brOut.append(try brStream.feed(compressedFileBytes[offset..<end]))
            offset = end
        }
        brOut.append(try brStream.finalize())
        #expect(brOut == rawData)

        // Streaming Deflate decompressor (raw deflate compressed via Apple Compression)
        let deflated = try compressWithCompression(rawData, algorithm: .zlib)
        let deflateStream = try BlazeStreamingDecompressor(algorithm: .deflate, maxDecompressedSize: rawData.count + 1024)
        var deflateOut = Data()
        var dOff = 0
        while dOff < deflated.count {
            let end = min(deflated.count, dOff + 400)
            deflateOut.append(try deflateStream.feed(deflated[dOff..<end]))
            dOff = end
        }
        deflateOut.append(try deflateStream.finalize())
        #expect(deflateOut == rawData)

        // Streaming Gzip decompressor with FNAME flag + 8-byte trailer across 37-byte chunks
        let gzipped = buildMinimalGzip(payload: Data("Hello Gzip Stream!".utf8), compressedDeflate: try compressWithCompression(Data("Hello Gzip Stream!".utf8), algorithm: .zlib), fileName: "test.txt")
        let gzipStream = try BlazeStreamingDecompressor(algorithm: .gzip, maxDecompressedSize: 4096)
        var gzipOut = Data()
        var gOff = 0
        while gOff < gzipped.count {
            let end = min(gzipped.count, gOff + 5)
            gzipOut.append(try gzipStream.feed(gzipped[gOff..<end]))
            gOff = end
        }
        gzipOut.append(try gzipStream.finalize())
        #expect(gzipOut == Data("Hello Gzip Stream!".utf8))

        // Bomb protection check
        let tinyCap = try BlazeStreamingDecompressor(algorithm: .brotli, maxDecompressedSize: 64)
        #expect(throws: BlazeError.self) {
            _ = try tinyCap.feed(compressedFileBytes)
        }

        // BlazeClient.streamBytes with Content-Encoding: br + streamDecompressionEnabled
        let streamHost = "stream-br-\(UUID().uuidString.lowercased()).test"
        defer { MockURLProtocol.unregister(host: streamHost) }
        let brHello = try BlazeBrotliCodec.compress(Data("stream-decompressed-ok".utf8))
        MockURLProtocol.register(host: streamHost) { req in
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Encoding": "br", "Content-Type": "text/plain"]
            )!
            return (res, brHello)
        }
        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(streamHost)")!,
                enableBrotliCompression: true,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        var streamedResult = Data()
        var streamReq = TestRequest<BlazeEmptyResponse>(path: "/br-stream")
        streamReq.streamDecompressionEnabled = true
        for try await chunk in client.streamBytes(streamReq) {
            streamedResult.append(chunk)
        }
        #expect(String(data: streamedResult, encoding: .utf8) == "stream-decompressed-ok")
    }

    private func compressWithCompression(_ input: Data, algorithm: Algorithm) throws -> Data {
        var out = Data()
        let filter = try OutputFilter(.compress, using: algorithm, bufferCapacity: 16 * 1024) { chunk in
            if let chunk { out.append(chunk) }
        }
        try filter.write(input)
        try filter.finalize()
        return out
    }

    private func buildMinimalGzip(payload: Data, compressedDeflate: Data, fileName: String?) -> Data {
        var gz = Data([0x1F, 0x8B, 0x08])
        gz.append(fileName != nil ? 0x08 : 0x00) // FLG
        gz.append(contentsOf: [0, 0, 0, 0]) // MTIME
        gz.append(contentsOf: [0x00, 0x03]) // XFL, OS=Unix
        if let fileName {
            gz.append(Data(fileName.utf8))
            gz.append(0x00)
        }
        gz.append(compressedDeflate)
        gz.append(contentsOf: [0, 0, 0, 0]) // CRC32 placeholder (unused by zlib raw inflate)
        let len = UInt32(payload.count & 0xFFFF_FFFF)
        gz.append(UInt8(len & 0xFF))
        gz.append(UInt8((len >> 8) & 0xFF))
        gz.append(UInt8((len >> 16) & 0xFF))
        gz.append(UInt8((len >> 24) & 0xFF))
        return gz
    }

    // MARK: - 7. O(N) SSE Cursor Parser & NDJSON Streaming

    @Test("BlazeSSEParser and streamNDJSON parse large chunked CRLF streams in linear cursor time")
    func sseAndNDJSONCursorStreaming() async throws {
        var parser = BlazeSSEParser()
        var expectedEvents: [BlazeSSEEvent] = []
        var wire = Data()
        for i in 0..<250 {
            let line = "id: \(i)\r\nevent: tick\r\ndata: line-\(i)-alpha\r\ndata: line-\(i)-beta\r\n\r\n"
            wire.append(contentsOf: line.utf8)
            expectedEvents.append(BlazeSSEEvent(id: "\(i)", event: "tick", data: "line-\(i)-alpha\nline-\(i)-beta"))
        }

        // Split deliberately at odd 13-byte boundaries (often mid-\r\n)
        var parsed: [BlazeSSEEvent] = []
        var cursor = 0
        while cursor < wire.count {
            let next = min(wire.count, cursor + 13)
            parsed.append(contentsOf: try parser.feed(wire[cursor..<next]))
            cursor = next
        }
        parsed.append(contentsOf: parser.finish())
        #expect(parsed == expectedEvents)

        let host = "ndjson-\(UUID().uuidString.lowercased()).test"
        defer { MockURLProtocol.unregister(host: host) }
        let ndjsonBody = "{\"id\":\"a\",\"count\":1}\r\n\r\n{\"id\":\"b\",\"count\":2}\n{\"id\":\"c\",\"count\":3}"
        MockURLProtocol.register(host: host) { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/x-ndjson"])!
            return (res, Data(ndjsonBody.utf8))
        }
        let client = BlazeClient(
            configuration: BlazeConfiguration(baseURL: URL(string: "https://\(host)")!, protocolClasses: [MockURLProtocol.self]),
            startNetworkMonitor: false
        )
        var items: [SimpleDTO] = []
        for try await obj: SimpleDTO in client.streamNDJSON(TestRequest<SimpleDTO>(path: "/stream")) {
            items.append(obj)
        }
        #expect(items == [SimpleDTO(id: "a", count: 1), SimpleDTO(id: "b", count: 2), SimpleDTO(id: "c", count: 3)])
    }

    // MARK: - 8. Hardened Certificate Pinning & Cross-Origin Redirect Tainting

    @Test("BlazeCertificatePinning supports DER/Ed25519 SPKI, wildcards, allHostsMustBeEvaluated, monotonic expiry, and tainting redirects")
    func pinningHardeningAndCrossOriginRedirectTaint() throws {
        // DER SubjectPublicKeyInfo extraction from synthetic TBS X.509 certificate
        let edRawPub = Data(repeating: 0xAB, count: 32)
        var bitString = Data([0x03, 0x21, 0x00])
        bitString.append(edRawPub)
        let algID: [UInt8] = [0x30, 0x05, 0x06, 0x03, 0x2B, 0x65, 0x70]
        var expectedSPKI = Data([0x30, UInt8(algID.count + bitString.count)])
        expectedSPKI.append(contentsOf: algID)
        expectedSPKI.append(bitString)

        func makeTLV(_ tag: UInt8, _ payload: [UInt8]) -> Data {
            var d = Data([tag, UInt8(payload.count)])
            d.append(contentsOf: payload)
            return d
        }
        var tbsBody = Data()
        tbsBody.append(makeTLV(0xA0, [0x02, 0x01, 0x02])) // [0] v3
        tbsBody.append(makeTLV(0x02, [0x01])) // serial
        tbsBody.append(makeTLV(0x30, [])) // signature alg
        tbsBody.append(makeTLV(0x30, [])) // issuer
        tbsBody.append(makeTLV(0x30, [])) // validity
        tbsBody.append(makeTLV(0x30, [])) // subject
        tbsBody.append(expectedSPKI)
        let tbs = makeTLV(0x30, [UInt8](tbsBody))
        var certPayload = tbs
        certPayload.append(makeTLV(0x30, []))
        certPayload.append(makeTLV(0x03, [0x01, 0x00]))
        let fakeCertDER = makeTLV(0x30, [UInt8](certPayload))
        #expect(BlazeCertificatePinning.extractSPKIFromX509CertificateDER(fakeCertDER) == expectedSPKI)

        // Wildcard matching & allHostsMustBeEvaluated fail-closed + monotonic uptime expiration
        let pinning = BlazeCertificatePinning(
            spkiSHA256Pins: ["invalid-pin"],
            pinnedHosts: ["*.secure.test"],
            expirationDate: Date().addingTimeInterval(60),
            isEnabled: true,
            pinningMode: .both,
            allHostsMustBeEvaluated: true,
            enforceMonotonicExpiration: true,
            enforceRevocationCheck: true
        )
        #expect(pinning.matchesPinnedHost("api.secure.test") == true)
        #expect(pinning.matchesPinnedHost("secure.test") == false)
        #expect(pinning.matchesPinnedHost("other.test") == false)

        let emptyFailClosed = BlazeCertificatePinning(
            spkiSHA256Pins: [],
            pinnedHosts: ["*.secure.test"],
            isEnabled: true,
            pinningMode: .spki,
            allHostsMustBeEvaluated: true
        )
        let secTrustDummy = try makeDummySecTrust()
        #expect(emptyFailClosed.evaluateTrust(secTrustDummy, host: "api.secure.test").0 == .cancelAuthenticationChallenge)

        // Monotonic expiry triggers when currentUptime advances even if wall `now` is past-dated!
        let futureUptime = ProcessInfo.processInfo.systemUptime + 120
        let dispositionAfterUptimeExpiry = pinning.evaluateTrust(
            secTrustDummy,
            host: "api.secure.test",
            now: Date.distantPast,
            currentUptime: futureUptime
        ).0
        #expect(dispositionAfterUptimeExpiry == .performDefaultHandling)

        // Redirect taint: A -> B -> A must continue stripping sensitive headers on second hop back to A
        let originA = URL(string: "https://origin-a.test/start")!
        let hopB = URL(string: "https://other-b.test/bounce")!
        let backToA = URL(string: "https://origin-a.test/callback")!

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var origReq = URLRequest(url: originA)
        origReq.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        let dummyTask = session.dataTask(with: origReq)

        let delegate = BlazeDefaultTrustDelegate(redirectPolicy: .followAll)
        var reqHopB = URLRequest(url: hopB)
        reqHopB.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        let outB = BlazeLock<URLRequest?>(nil)
        delegate.urlSession(
            session,
            task: dummyTask,
            willPerformHTTPRedirection: HTTPURLResponse(url: originA, statusCode: 302, httpVersion: nil, headerFields: nil)!,
            newRequest: reqHopB
        ) { outB.setValue($0) }
        #expect(outB.value?.value(forHTTPHeaderField: "Authorization") == nil)

        var reqBackToA = URLRequest(url: backToA)
        reqBackToA.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        let outA = BlazeLock<URLRequest?>(nil)
        delegate.urlSession(
            session,
            task: dummyTask,
            willPerformHTTPRedirection: HTTPURLResponse(url: hopB, statusCode: 302, httpVersion: nil, headerFields: nil)!,
            newRequest: reqBackToA
        ) { outA.setValue($0) }
        #expect(outA.value?.value(forHTTPHeaderField: "Authorization") == nil)
    }

    private func makeDummySecTrust() throws -> SecTrust {
        // Minimal self-signed DER cert template only to construct a SecTrust instance
        let privAttrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048
        ]
        var err: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(privAttrs as CFDictionary, &err),
              let certData = try? buildQuickSelfSignedX509(key: key),
              let cert = SecCertificateCreateWithData(nil, certData as CFData) else {
            throw BlazeError.underlying("Unable to construct test certificate")
        }
        var trust: SecTrust?
        SecTrustCreateWithCertificates([cert] as CFArray, SecPolicyCreateSSL(true, "api.secure.test" as CFString), &trust)
        return try #require(trust)
    }

    private func buildQuickSelfSignedX509(key: SecKey) throws -> Data {
        func derLen(_ count: Int) -> [UInt8] {
            if count < 0x80 { return [UInt8(count)] }
            var out: [UInt8] = []
            var v = count
            while v > 0 { out.insert(UInt8(v & 0xFF), at: 0); v >>= 8 }
            return [0x80 | UInt8(out.count)] + out
        }
        func seq(_ tag: UInt8 = 0x30, _ bytes: [UInt8]) -> [UInt8] {
            [tag] + derLen(bytes.count) + bytes
        }
        let pub = try #require(SecKeyCopyPublicKey(key))
        let spki = try #require(BlazeCertificatePinning.spkiData(for: pub))
        let name = seq(0x30, seq(0x31, seq(0x30, seq(0x06, [0x55, 0x04, 0x03]) + seq(0x0C, Array("test".utf8)))))
        let rsaSHA256 = seq(0x30, seq(0x06, [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B]) + [0x05, 0x00])
        let utc1 = seq(0x17, Array("240101000000Z".utf8))
        let utc2 = seq(0x17, Array("350101000000Z".utf8))
        var tbs = [UInt8]()
        tbs += seq(0xA0, seq(0x02, [0x02]))
        tbs += seq(0x02, [0x01])
        tbs += rsaSHA256
        tbs += name
        tbs += seq(0x30, utc1 + utc2)
        tbs += name
        tbs += [UInt8](spki)
        let tbsDER = seq(0x30, tbs)
        var signErr: Unmanaged<CFError>?
        let sig = try #require(SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data(tbsDER) as CFData, &signErr) as Data?)
        let sigBit = seq(0x03, [0x00] + [UInt8](sig))
        return Data(seq(0x30, tbsDER + rsaSHA256 + sigBit))
    }

    // MARK: - 9. Alamofire Parity APIs, Query/Form Options, Error Details & HTTP/3 Cooldown

    @Test("Alamofire-parity helpers, per-request interceptors/validation, query/form options, error classification & HTTP/3 cooldown")
    func alamofireParityFeaturesAndHTTP3Cooldown() async throws {
        // 1) requestData / requestString / cURLDescription / per-request interceptors + validation
        let host = "parity-\(UUID().uuidString.lowercased()).test"
        defer { MockURLProtocol.unregister(host: host) }

        let attempts = BlazeLock(0)
        MockURLProtocol.register(host: host) { req in
            let path = req.url?.path ?? ""
            if path == "/raw" {
                let n = attempts.withLock { c -> Int in c += 1; return c }
                if n == 1 {
                    return (HTTPURLResponse(url: req.url!, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: nil)!, Data())
                }
                let okAdapters = (req.value(forHTTPHeaderField: "X-Per-Req") == "yes")
                let payload = okAdapters ? "hello-blaze" : "missing-adapter"
                let res = HTTPURLResponse(url: req.url!, statusCode: 201, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/plain; charset=utf-8"])!
                return (res, Data(payload.utf8))
            }
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/html"])!
            return (res, Data("<html></html>".utf8))
        }

        let perReqInterceptor = CapturingInterceptor()
        let perReqAdapter = TaggingAdapter(headerName: "X-Per-Req", headerValue: "yes")
        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableExponentialBackoffRetry: true,
                exponentialBackoffPolicy: BlazeExponentialBackoffPolicy(baseDelay: 0.01, maxDelay: 0.02, jitterStrategy: .none),
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        var strReq = TestRequest<BlazeEmptyResponse>(
            method: .post,
            path: "/raw",
            headers: ["Authorization": "Bearer secret-jwt"],
            query: BlazeQueryBuilder().adding("token", "secret-tok").adding("q", "hello"),
            body: .text("body-sample")
        )
        strReq.requestAdapters = [perReqAdapter]
        strReq.interceptors = [perReqInterceptor]
        strReq.acceptableStatusCodes = 200...201
        strReq.acceptableContentTypes = ["text/plain"]

        let curlNoBody = try client.cURLDescription(for: strReq, includeBody: false)
        #expect(curlNoBody.contains("Bearer secret-jwt") == false)
        #expect(curlNoBody.contains("secret-tok") == false)
        #expect(curlNoBody.contains("<REDACTED>"))
        #expect(curlNoBody.contains("token=REDACTED"))
        #expect(!curlNoBody.contains("body-sample"))

        let curlWithBody = try client.cURLDescription(for: strReq, includeBody: true)
        #expect(curlWithBody.contains("--data 'body-sample'"))

        let strResp = try await client.requestString(strReq)
        #expect(strResp.value == "hello-blaze")
        #expect(strResp.statusCode == 201)
        #expect(perReqInterceptor.adaptedEvents.value.count >= 2)
        #expect(perReqInterceptor.retryEvents.value.count == 1)
        #expect(perReqInterceptor.logEntries.value.last?.status == .success)

        // Content-Type rejection when text/html returned for acceptableContentTypes: ["application/json"]
        var mimeStrictReq = TestRequest<SimpleDTO>(path: "/html")
        mimeStrictReq.acceptableContentTypes = ["application/json"]
        await #expect(throws: BlazeError.self) {
            _ = try await client.send(mimeStrictReq)
        }

        // 2) BlazeQueryBuilder ordering, empty value preservation & safe non-masking escaping
        let unordered = BlazeQueryBuilder(dropEmptyValues: false, sortKeys: false)
            .adding("z", "last")
            .adding("a", "")
            .adding("note", "café %ZZ ok")
        let built = try unordered.buildURL(baseURL: URL(string: "https://q.test")!, relativePath: "/v1")
        #expect(built.absoluteString == "https://q.test/v1?z=last&a=&note=caf%C3%A9%20%25ZZ%20ok")

        // 3) BlazeFormURLEncodedBodyEncoder snake_case, unsorted & Decimal
        let formEncoder = BlazeFormURLEncodedBodyEncoder(
            dropEmptyValues: false,
            sortKeys: false,
            keyEncodingStrategy: .convertToSnakeCase
        )
        let encodedForm = String(
            data: try formEncoder.encode(.encodable(SnakeCasePayload(firstName: "Ada Lovelace", emptyNote: ""))),
            encoding: .utf8
        ) ?? ""
        #expect(encodedForm.contains("first_name=Ada+Lovelace"))
        #expect(encodedForm.contains("empty_note="))

        // 4) BlazeError detailed classification & boolean helpers
        let nsErr = NSError(
            domain: "NSURLErrorDomain",
            code: NSURLErrorTimedOut,
            userInfo: [
                NSLocalizedDescriptionKey: "timeout",
                NSUnderlyingErrorKey: NSError(domain: kCFErrorDomainCFNetwork as String, code: -1001)
            ]
        )
        let detailed = BlazeError.classifyDetailed(nsErr)
        #expect(detailed.error.isNetworkError)
        #expect(!detailed.error.isServerError)
        #expect(!detailed.error.isCancelled)
        #expect(detailed.underlyingInfo?.underlyingChain.count == 1)
        #expect(BlazeError.backendFailure(statusCode: 502, headers: BlazeHeaders()).isServerError)
        #expect(BlazeError.cancelled.isCancelled)

        // 5) HTTP/3 cooldown fallback
        let h3Host = "h3-fallback-\(UUID().uuidString.lowercased()).test"
        let recordedH3Flags = BlazeLock<[Bool]>([])
        let h3Transport = MockTransport { req in
            let currentH3 = req.assumesHTTP3Capable
            let attemptIndex = recordedH3Flags.withLock { list -> Int in
                list.append(currentH3)
                return list.count
            }
            if attemptIndex == 1 {
                throw URLError(.timedOut)
            }
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/2", headerFields: nil)!
            return (Data(#"{"id":"h2-ok","count":\#(attemptIndex)}"#.utf8), res, nil)
        }
        let h3Client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(h3Host)")!,
                enableExponentialBackoffRetry: false,
                enableNetworkAutoRetry: false,
                enableHTTP3: true,
                disableHTTP3OnSimulator: false,
                http3FallbackCooldown: 60
            ),
            transport: h3Transport,
            startNetworkMonitor: false
        )
        let firstH3 = try await h3Client.send(TestRequest<SimpleDTO>(path: "/h3"))
        let secondH3 = try await h3Client.send(TestRequest<SimpleDTO>(path: "/h3"))
        #expect(firstH3.value.id == "h2-ok")
        #expect(secondH3.value.id == "h2-ok")
        #expect(recordedH3Flags.value == [true, false, false])
    }

    // MARK: - 10. Persistent Background Transfer Manager

    @Test("BlazeBackgroundTransferManager persists manifests across relaunch, stages uploads, and delivers completion events")
    func backgroundTransferManagerPersistenceAndTransfers() async throws {
        let storageDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("blaze-bg-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storageDir) }

        // Relaunch: seed manifest & orphan staging file on disk cleanly before initializing background session
        let uploadSrc = storageDir.appendingPathComponent("source-payload.bin")
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
        try Data("BACKGROUND-UPLOAD-BYTES".utf8).write(to: uploadSrc)

        let seedConfig = BlazeBackgroundTransferConfiguration(
            sessionIdentifier: "com.blaze.test.bg.cfg.\(UUID().uuidString)",
            storageDirectoryOverride: storageDir.appendingPathComponent("cfg-check", isDirectory: true),
            isDiscretionary: true,
            allowsCellularAccess: false,
            timeoutIntervalForResource: 1800
        )
        let cfgMgr = BlazeBackgroundTransferManager(configuration: seedConfig)
        #expect(cfgMgr.session.configuration.identifier == seedConfig.sessionIdentifier)
        #expect(cfgMgr.session.configuration.isDiscretionary == true)
        #expect(cfgMgr.session.configuration.allowsCellularAccess == false)
        cfgMgr.invalidate(cancelPendingTasks: true)

        let relaunchID = "com.blaze.test.bg.relaunch.\(UUID().uuidString)"
        let relaunchDir = storageDir.appendingPathComponent("relaunch", isDirectory: true)
        let stagingDir = relaunchDir.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let orphanStaging = stagingDir.appendingPathComponent("orphan.bin")
        try Data("STALE".utf8).write(to: orphanStaging)
        let fakeRecord = BlazeBackgroundTransferRecord(
            id: UUID(),
            taskIdentifier: 999_991,
            kind: .upload,
            sourceURL: URL(string: "https://bg.example.com/upload")!,
            destinationURL: nil,
            stagingFileURL: orphanStaging
        )
        let encoded = try JSONEncoder().encode([fakeRecord])
        try encoded.write(to: relaunchDir.appendingPathComponent("manifest.json"), options: [.atomic])

        // Relaunch: fresh background manager restores persisted manifest and reconciles against live session tasks
        let relaunchConfig = BlazeBackgroundTransferConfiguration(
            sessionIdentifier: relaunchID,
            storageDirectoryOverride: relaunchDir
        )
        let manager2 = BlazeBackgroundTransferManager(configuration: relaunchConfig)
        #expect(manager2.pendingRecords().count == 1)
        let remaining = await manager2.reconcileActiveTasks()
        #expect(remaining.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: orphanStaging.path))

        // Background completion handler delivery
        let completionCalled = BlazeLock(false)
        manager2.handleEventsForBackgroundURLSession(identifier: relaunchID) {
            completionCalled.setValue(true)
        }
        if let bridge = manager2.session.delegate {
            bridge.urlSessionDidFinishEvents?(forBackgroundURLSession: manager2.session)
        }
        for _ in 0..<40 {
            if completionCalled.value { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(completionCalled.value == true)
        manager2.invalidate(cancelPendingTasks: true)

        // Live simulated download + staged upload using ephemeral mock protocol
        let liveHost = "bg-live-\(UUID().uuidString.lowercased()).test"
        defer { MockURLProtocol.unregister(host: liveHost) }
        MockURLProtocol.register(host: liveHost) { req in
            if req.httpMethod == "PUT" {
                let res = HTTPURLResponse(url: req.url!, statusCode: 201, httpVersion: "HTTP/1.1", headerFields: ["ETag": "\"up-1\""])!
                return (res, Data("uploaded-ok".utf8))
            }
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/octet-stream"])!
            return (res, Data("BG-DOWNLOADED-DATA".utf8))
        }

        var liveCfg = BlazeBackgroundTransferConfiguration(
            sessionIdentifier: "com.blaze.test.bglive.\(UUID().uuidString)",
            storageDirectoryOverride: storageDir.appendingPathComponent("live", isDirectory: true),
            protocolClasses: [MockURLProtocol.self]
        )
        liveCfg.useEphemeralSessionForTesting = true

        let recordedEvents = BlazeLock<[BlazeBackgroundTransferEvent]>([])
        let liveMgr = BlazeBackgroundTransferManager(configuration: liveCfg) { event in
            recordedEvents.withLock { $0.append(event) }
        }
        defer { liveMgr.invalidate(cancelPendingTasks: true) }

        let dlDest = storageDir.appendingPathComponent("dl-output.bin")
        let dlReq = URLRequest(url: URL(string: "https://\(liveHost)/asset.bin")!)
        let dlRecord = try liveMgr.enqueueDownload(dlReq, to: dlDest)

        var upReq = URLRequest(url: URL(string: "https://\(liveHost)/upload.bin")!)
        upReq.httpMethod = "PUT"
        let upRecord = try liveMgr.enqueueUpload(upReq, fromFile: uploadSrc, copyToStaging: true)

        for _ in 0..<80 {
            let events = recordedEvents.value
            let gotDL = events.contains { if case .downloadCompleted = $0 { return true }; return false }
            let gotUP = events.contains { if case .uploadCompleted = $0 { return true }; return false }
            if gotDL && gotUP { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        #expect(try Data(contentsOf: dlDest) == Data("BG-DOWNLOADED-DATA".utf8))
        #expect(liveMgr.pendingRecords().isEmpty)
        if let stagingURL = upRecord.stagingFileURL {
            #expect(!FileManager.default.fileExists(atPath: stagingURL.path))
        }
        _ = dlRecord
    }

    // MARK: - 11. CDN Binary Index, Async Cache Helpers & Prefetch Skip Codec Inspection

    @Test("CDN binary RAM index, async cache clear, and prefetcher skip-codec flag work deterministically")
    func cdnBinaryIndexAndPrefetchOptimizations() async throws {
        let host = "cdn-hardening-\(UUID().uuidString.lowercased()).test"
        defer { MockURLProtocol.unregister(host: host) }

        MockURLProtocol.register(host: host) { req in
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "video/mp4"]
            )!
            return (res, Data("fake-mp4-bytes".utf8))
        }

        let cdn = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                defaultCachePolicy: .returnCacheDataElseLoad(maxAge: 60),
                diskCacheNamespace: "hardening-cdn-\(UUID().uuidString)",
                diskCacheSizeLimitBytes: 1024 * 1024,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        let prefetcher = BlazeMediaPrefetchManager(client: cdn)
        let report = await prefetcher.prefetch([
            .mp4(BlazeMP4AssetRequest(path: "/clip.mp4"))
        ])
        #expect(report.succeeded == 1)
        #expect(cdn.binaryDiskCacheUsageBytes() > 0)
        #expect(await cdn.binaryDiskCacheUsageBytesAsync() == cdn.binaryDiskCacheUsageBytes())

        // Explicitly skip codec inspection on playback fetch
        let video = try await cdn.loadMP4(
            BlazeMP4AssetRequest(path: "/clip.mp4", loadDataIntoMemory: false, inspectCodec: false),
            downloadToDisk: true
        )
        #expect(video.isCacheHit == true)
        #expect(video.usesH264Codec == false)
        #expect(video.data == nil)

        await cdn.clearCachesAsync()
        #expect(await cdn.binaryDiskCacheUsageBytesAsync() == 0)
    }
}
