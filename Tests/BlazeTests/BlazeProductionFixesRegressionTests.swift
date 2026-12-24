import Compression
import CryptoKit
import Foundation
import Network
import Nuke
import Testing
@testable import Blaze

@Suite("Blaze Production Readiness Fixes Regression Tests")
struct BlazeProductionFixesRegressionTests {
    private struct SimpleDTO: Codable, Sendable, Equatable {
        let value: String
    }

    private struct RegressionRequest<Response: Decodable & Sendable>: BlazeRequest {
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

    // MARK: - 1. ZippyJSON Empty Body Guard

    @Test("ZippyJSON throws BlazeError.decodingFailed on empty Data without fatal crash and returns BlazeEmptyResponse cleanly")
    func emptyBodyZippyJSONThrowsDecodingFailedAndEmptyResponseSucceeds() async throws {
        let parser = BlazeJSONParser(useZippyJSON: true)
        do {
            _ = try parser.decode(SimpleDTO.self, from: Data())
            Issue.record("Expected BlazeError.decodingFailed on empty Data")
        } catch let error as BlazeError {
            guard case .decodingFailed = error else {
                Issue.record("Expected decodingFailed, got \(error)")
                return
            }
        }

        let empty = try parser.decode(BlazeEmptyResponse.self, from: Data())
        #expect(empty == BlazeEmptyResponse())

        let host = "zippy-empty-\(UUID().uuidString.lowercased()).test"
        defer { MockURLProtocol.unregister(host: host) }
        MockURLProtocol.register(host: host) { req in
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (res, Data())
        }
        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableZippyJSON: true,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        do {
            _ = try await client.request(RegressionRequest<SimpleDTO>(path: "/empty"))
            Issue.record("Expected BlazeError.decodingFailed for 200 empty body with ZippyJSON")
        } catch let error as BlazeError {
            guard case .decodingFailed = error else {
                Issue.record("Expected decodingFailed, got \(error)")
                return
            }
        }
    }

    // MARK: - 2. Streaming maxResponseBodyBytes & NDJSON Line Buffer Cap

    @Test("streamBytes and streamNDJSON abort when payload exceeds maxResponseBodyBytes")
    func streamingMaxResponseBodyBytesAndNDJSONCap() async throws {
        let host = "stream-cap-\(UUID().uuidString.lowercased()).test"
        defer { MockURLProtocol.unregister(host: host) }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                maxResponseBodyBytes: 64,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        // Chunk overflow in streamBytes
        MockURLProtocol.register(host: host) { req in
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/octet-stream"]
            )!
            return (res, Data(repeating: 0x41, count: 128))
        }
        do {
            for try await _ in client.streamBytes(RegressionRequest<Data>(path: "/bytes")) {}
            Issue.record("Expected streamBytes to abort when chunk exceeded maxResponseBodyBytes")
        } catch let error as BlazeError {
            guard case .decodingFailed = error else {
                Issue.record("Expected decodingFailed on stream overflow, got \(error)")
                return
            }
        }

        // Upfront Content-Length overflow in streamBytes
        MockURLProtocol.register(host: host) { req in
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "application/octet-stream",
                    "Content-Length": "4096"
                ]
            )!
            return (res, Data("tiny".utf8))
        }
        do {
            for try await _ in client.streamBytes(RegressionRequest<Data>(path: "/content-len")) {}
            Issue.record("Expected streamBytes to abort when Content-Length exceeds maxResponseBodyBytes")
        } catch let error as BlazeError {
            guard case .decodingFailed = error else {
                Issue.record("Expected decodingFailed on Content-Length overflow, got \(error)")
                return
            }
        }

        // NDJSON line buffer cap
        let bigLine = "{\"value\":\"" + String(repeating: "x", count: 90) + "\"}\n"
        MockURLProtocol.register(host: host) { req in
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/x-ndjson"]
            )!
            return (res, Data(bigLine.utf8))
        }
        do {
            for try await _: SimpleDTO in client.streamNDJSON(RegressionRequest<SimpleDTO>(path: "/ndjson")) {}
            Issue.record("Expected streamNDJSON to fail when line exceeds maxResponseBodyBytes")
        } catch let error as BlazeError {
            guard case .decodingFailed = error else {
                Issue.record("Expected decodingFailed on NDJSON overflow, got \(error)")
                return
            }
        }
    }

    // MARK: - 3. Idempotent HTTP/3 Fallback Gate

    @Test("HTTP/3 fallback retries GET and keyed POST, but never retries unkeyed non-idempotent POST")
    func http3FallbackSkipsNonIdempotentPostWithoutIdempotencyKey() async throws {
        let postHost = "h3-post-\(UUID().uuidString.lowercased()).test"
        let idemHost = "h3-idem-\(UUID().uuidString.lowercased()).test"
        let getHost = "h3-get-\(UUID().uuidString.lowercased()).test"
        defer {
            MockURLProtocol.unregister(host: postHost)
            MockURLProtocol.unregister(host: idemHost)
            MockURLProtocol.unregister(host: getHost)
        }

        for h in [postHost, idemHost, getHost] {
            MockURLProtocol.register(host: h) { _ in
                throw URLError(.networkConnectionLost)
            }
        }

        // 1. Unkeyed POST must execute only ONCE (no HTTP/3 fallback)
        let client1 = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(postHost)")!,
                enableHTTP3: true,
                disableHTTP3OnSimulator: false,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        var postReq = RegressionRequest<SimpleDTO>(method: .post, path: "/submit")
        postReq.allowsRetry = false
        postReq.body = .encodable(SimpleDTO(value: "once"))
        _ = try? await client1.request(postReq)
        let postRecorded = MockURLProtocol.recordedRequests(for: postHost)
        #expect(postRecorded.count == 1)
        #expect(postRecorded.first?.assumesHTTP3Capable == true)

        // 2. POST with Idempotency-Key MUST execute HTTP/3 fallback (2 attempts: true then false)
        let client2 = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(idemHost)")!,
                enableHTTP3: true,
                disableHTTP3OnSimulator: false,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        var idemPostReq = RegressionRequest<SimpleDTO>(method: .post, path: "/submit")
        idemPostReq.allowsRetry = false
        idemPostReq.idempotencyKey = "idem-123"
        idemPostReq.body = .encodable(SimpleDTO(value: "safe"))
        _ = try? await client2.request(idemPostReq)
        let idemRecorded = MockURLProtocol.recordedRequests(for: idemHost)
        #expect(idemRecorded.count == 2)
        #expect(idemRecorded.map(\.assumesHTTP3Capable) == [true, false])

        // 3. GET MUST execute HTTP/3 fallback (2 attempts: true then false)
        let client3 = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(getHost)")!,
                enableHTTP3: true,
                disableHTTP3OnSimulator: false,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        var getReq = RegressionRequest<SimpleDTO>(method: .get, path: "/items")
        getReq.allowsRetry = false
        _ = try? await client3.request(getReq)
        let getRecorded = MockURLProtocol.recordedRequests(for: getHost)
        #expect(getRecorded.count == 2)
        #expect(getRecorded.map(\.assumesHTTP3Capable) == [true, false])
    }

    // MARK: - 4. Vary Isolation, 304 Stale Age Stripping, and must-revalidate

    @Test("API cache isolates Vary headers, strips stale Age on 304, and enforces must-revalidate properly")
    func varyCacheIsolationStaleAgeRemovalAndMustRevalidate() async throws {
        // Direct evaluator checks for must-revalidate
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let boundedHeaders = BlazeHeaders(["Cache-Control": "max-age=3600, must-revalidate"])
        #expect(BlazeHTTPCacheEvaluator.isEntryFresh(headers: boundedHeaders, cachedAt: baseDate, clientMaxAge: nil, now: baseDate.addingTimeInterval(60)) == true)
        #expect(BlazeHTTPCacheEvaluator.isEntryFresh(headers: boundedHeaders, cachedAt: baseDate, clientMaxAge: nil, now: baseDate.addingTimeInterval(3601)) == false)

        let bareMustRevalidate = BlazeHeaders(["Cache-Control": "must-revalidate"])
        #expect(BlazeHTTPCacheEvaluator.isEntryFresh(headers: bareMustRevalidate, cachedAt: baseDate, clientMaxAge: nil, now: baseDate.addingTimeInterval(1)) == false)

        // End-to-end Vary + 304 Age stripping
        let host = "vary-age-\(UUID().uuidString.lowercased()).test"
        defer { MockURLProtocol.unregister(host: host) }

        let hitCount = BlazeLock(0)
        MockURLProtocol.register(host: host) { req in
            let hits = hitCount.withLock { count -> Int in
                count += 1
                return count
            }
            if req.url?.path == "/vary" {
                let lang = req.value(forHTTPHeaderField: "Accept-Language") ?? "default"
                let res = HTTPURLResponse(
                    url: req.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "application/json",
                        "Cache-Control": "max-age=3600",
                        "Vary": "Accept-Language"
                    ]
                )!
                return (res, Data("{\"value\":\"\(lang)-\(hits)\"}".utf8))
            }
            if req.value(forHTTPHeaderField: "If-None-Match") == "\"v1\"" {
                // 304 intentionally omits Age header -> stale cached Age: 500 must be stripped
                let res = HTTPURLResponse(
                    url: req.url!,
                    statusCode: 304,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "ETag": "\"v1\"",
                        "Cache-Control": "max-age=120"
                    ]
                )!
                return (res, Data())
            }
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "application/json",
                    "ETag": "\"v1\"",
                    "Age": "500",
                    "Cache-Control": "max-age=60"
                ]
            )!
            return (res, Data("{\"value\":\"cached-v1\"}".utf8))
        }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                defaultCachePolicy: .returnCacheDataElseLoad(maxAge: nil),
                responseCacheMemoryLimitBytes: 1024 * 1024,
                protocolClasses: [MockURLProtocol.self],
                cacheIgnoredHeaders: ["Accept-Language"]
            ),
            startNetworkMonitor: false
        )

        var reqEN = RegressionRequest<SimpleDTO>(path: "/vary")
        reqEN.headers.set("Accept-Language", value: "en-US")
        let resEN1 = try await client.enqueue(reqEN).value
        #expect(resEN1.value.value == "en-US-1")

        // Same Vary header value hits cache (hitCount remains 1)
        let resENHit = try await client.enqueue(reqEN).value
        #expect(resENHit.value.value == "en-US-1")
        #expect(hitCount.value == 1)

        // Different Vary header value must NOT receive cached en-US response even when Accept-Language is in cacheIgnoredHeaders
        var reqFR = RegressionRequest<SimpleDTO>(path: "/vary")
        reqFR.headers.set("Accept-Language", value: "fr-FR")
        let resFR1 = try await client.enqueue(reqFR).value
        #expect(resFR1.value.value == "fr-FR-2")
        #expect(hitCount.value == 2)

        // 304 Age stripping check
        var ageReq1 = RegressionRequest<SimpleDTO>(path: "/age")
        ageReq1.cachePolicy = .revalidateETag
        let ageRes1 = try await client.enqueue(ageReq1).value
        #expect(ageRes1.headers["Age"] == "500")

        let ageRes2 = try await client.enqueue(ageReq1).value
        #expect(ageRes2.value.value == "cached-v1")
        #expect(ageRes2.headers["Age"] == nil)

        // CDN must-revalidate check
        let cdnHost = "cdn-revalidate-\(UUID().uuidString.lowercased()).test"
        defer { MockURLProtocol.unregister(host: cdnHost) }
        let cdnHits = BlazeLock(0)
        MockURLProtocol.register(host: cdnHost) { req in
            let n = cdnHits.withLock { c -> Int in c += 1; return c }
            let cc = (req.url?.path == "/bounded.mp3") ? "max-age=3600, must-revalidate" : "must-revalidate"
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "audio/mpeg",
                    "Cache-Control": cc
                ]
            )!
            return (res, Data("mp3-\(n)".utf8))
        }
        let cdn = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://\(cdnHost)")!,
                defaultCachePolicy: .returnCacheDataElseLoad(maxAge: nil),
                diskCacheNamespace: "cdn-reval-\(UUID().uuidString)",
                diskCacheSizeLimitBytes: 1024 * 256,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        defer { cdn.clearCaches() }

        let r1 = try await cdn.loadMP3(BlazeMP3AssetRequest(path: "/bounded.mp3"))
        #expect(r1.isCacheHit == false)
        let r2 = try await cdn.loadMP3(BlazeMP3AssetRequest(path: "/bounded.mp3"))
        #expect(r2.isCacheHit == true)

        let b1 = try await cdn.loadMP3(BlazeMP3AssetRequest(path: "/bare.mp3"))
        #expect(b1.isCacheHit == false)
        let b2 = try await cdn.loadMP3(BlazeMP3AssetRequest(path: "/bare.mp3"))
        #expect(b2.isCacheHit == false)
    }

    // MARK: - 5. Split Zlib Header/Trailer, Deflate & Reverse Content-Encoding

    @Test("Streaming decompressor handles 1-byte split zlib headers/trailers and reverse Content-Encoding chains")
    func splitZlibHeaderTrailerDeflateAndReverseContentEncodingOrder() throws {
        let original = Data("Split zlib header & trailer test payload 0123456789abcdefghijklmnopqrstuvwxyz!".utf8)

        let rawDeflate = try compressRawDeflate(original)

        // Wrap raw deflate in RFC 1950 zlib framing (2-byte header 0x78 0x9C + 4-byte Adler-32 trailer)
        var zlibFramed = Data([0x78, 0x9C])
        zlibFramed.append(rawDeflate)
        zlibFramed.append(contentsOf: [0x12, 0x34, 0x56, 0x78])

        let decompressor = try BlazeStreamingDecompressor(algorithm: .deflate)
        var output = Data()
        for byte in zlibFramed {
            let chunk = try decompressor.feed(Data([byte]))
            output.append(chunk)
        }
        output.append(try decompressor.finalize())
        #expect(output == original)

        // Reverse Content-Encoding order: wire body is gzip(brotli(original)) for "br, gzip"
        let brotliBytes = try BlazeBrotliCodec.compress(original)
        let gzippedBrotli = wrapGzip(rawDeflate: try compressRawDeflate(brotliBytes), uncompressedSize: brotliBytes.count)
        let decoded = try BlazeBrotliCodec.decompressIfNeeded(
            gzippedBrotli,
            contentEncoding: "br, gzip",
            wasDecodedByTransport: false
        )
        #expect(decoded == original)
    }

    // MARK: - 6. Download cancelProducingResumeData During Retry Backoff

    @Test("BlazeDownloadHandle.cancelProducingResumeData aborts retry backoff immediately")
    func downloadCancelProducingResumeDataAbortsRetryBackoff() async throws {
        let host = "dl-backoff-\(UUID().uuidString.lowercased()).test"
        defer { MockURLProtocol.unregister(host: host) }

        let attempts = BlazeLock(0)
        MockURLProtocol.register(host: host) { req in
            attempts.withLock { $0 += 1 }
            let res = HTTPURLResponse(url: req.url!, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (res, Data())
        }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableExponentialBackoffRetry: true,
                exponentialBackoffPolicy: BlazeExponentialBackoffPolicy(maxRetries: 3, baseDelay: 5.0),
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("dl-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: dest) }

        let handle = client.download(RegressionRequest<Data>(path: "/asset.bin"), to: dest)
        for _ in 0..<50 {
            if attempts.value >= 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(40))

        let start = ContinuousClock.now
        let resumeData = await handle.cancelProducingResumeData()
        let elapsed = start.duration(to: .now)
        #expect(resumeData == nil)
        #expect(elapsed < .seconds(2))

        do {
            _ = try await handle.value
            Issue.record("Expected BlazeError.cancelled after cancelProducingResumeData during backoff")
        } catch let error as BlazeError {
            #expect(error == .cancelled)
        }
        #expect(attempts.value == 1)
    }

    // MARK: - 7. WebSocket Connecting-Phase FIFO Ordering

    @Test("BlazeWebSocketClient buffers outbound messages during connecting handshake in strict FIFO order")
    func webSocketConnectingFIFOBuffering() async throws {
        let server = try RegressionLoopbackWSServer()
        defer { server.stop() }

        let client = BlazeWebSocketClient(
            configuration: BlazeWebSocketConfiguration(
                url: URL(string: "ws://127.0.0.1:\(server.port)/fifo")!,
                autoReconnect: false,
                maxBufferedOutboundMessages: 20
            )
        )

        let msgStream = await client.messages()
        let connectTask = Task { await client.connect() }

        for i in 0..<10 {
            try await client.send(text: "fifo-\(i)")
        }
        await connectTask.value

        var received: [String] = []
        for try await msg in msgStream {
            if case .text(let text) = msg {
                received.append(text)
                if received.count == 10 { break }
            }
        }
        #expect(received == (0..<10).map { "fifo-\($0)" })
        await client.disconnect()
    }

    // MARK: - 8. MediaPrefetcher App-Launch Retry After Policy Skip Clears

    @Test("BlazeMediaPrefetchManager allows app-launch prefetch to run after Low Power Mode skip clears")
    func mediaPrefetcherLaunchRetriesAfterLowPowerSkipCleared() async throws {
        let host = "prefetch-lpm-\(UUID().uuidString.lowercased()).test"
        defer { MockURLProtocol.unregister(host: host) }

        let hits = BlazeLock(0)
        MockURLProtocol.register(host: host) { req in
            hits.withLock { $0 += 1 }
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "audio/mpeg"])!
            return (res, Data("audio".utf8))
        }

        let cdn = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                diskCacheNamespace: "prefetch-lpm-\(UUID().uuidString)",
                diskCacheSizeLimitBytes: 1024 * 128,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        defer { cdn.clearCaches() }

        let lowPower = BlazeLock(true)
        let manager = BlazeMediaPrefetchManager(
            client: cdn,
            policy: BlazePrefetchPolicy(respectLowPowerMode: true),
            connectivityMonitor: nil,
            isLowPowerModeProvider: { lowPower.value }
        )
        await manager.registerAppLaunchAssets([
            .mp3(BlazeMP3AssetRequest(path: "/intro.mp3"))
        ])

        let report1 = await manager.runAppLaunchPrefetch()
        #expect(report1.skipped == 1)
        #expect(report1.succeeded == 0)
        #expect(hits.value == 0)

        lowPower.setValue(false)
        let report2 = await manager.runAppLaunchPrefetch(force: false)
        #expect(report2.skipped == 0)
        #expect(report2.succeeded == 1)
        #expect(hits.value == 1)
    }

    // MARK: - 9. Background Transfer Sandbox Container Re-Resolution

    @Test("BlazeBackgroundTransferRecord and BlazeRuntimeSupport re-resolve stale sandbox container UUID paths")
    func backgroundTransferRecordSandboxContainerReresolution() {
        let docsRoot = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let staleAbsolute = URL(fileURLWithPath: "/var/mobile/Containers/Data/Application/00000000-0000-0000-0000-000000000001/Documents/folder/output.bin")

        let record = BlazeBackgroundTransferRecord(
            id: UUID(),
            taskIdentifier: 42,
            kind: .download,
            sourceURL: URL(string: "https://example.com/output.bin")!,
            destinationURL: staleAbsolute,
            stagingFileURL: URL(fileURLWithPath: "/var/mobile/Containers/Data/Application/OLD-UUID/Library/Caches/Staging/up.bin"),
            destinationBaseDomain: .documents,
            destinationRelativePath: "folder/output.bin",
            stagingFileName: "up.bin"
        )
        #expect(record.resolvedDestinationURL() == docsRoot.appendingPathComponent("folder/output.bin"))

        let stagingDir = FileManager.default.temporaryDirectory.appendingPathComponent("Staging-\(UUID().uuidString)")
        #expect(record.resolvedStagingFileURL(stagingDirectory: stagingDir) == stagingDir.appendingPathComponent("up.bin"))

        let legacyRecord = BlazeBackgroundTransferRecord(
            id: UUID(),
            taskIdentifier: 43,
            kind: .download,
            sourceURL: URL(string: "https://example.com/legacy.bin")!,
            destinationURL: staleAbsolute,
            stagingFileURL: nil
        )
        #expect(legacyRecord.resolvedDestinationURL()?.standardizedFileURL == docsRoot.appendingPathComponent("folder/output.bin").standardizedFileURL)
    }

    // MARK: - 10. CDN Bucketed Resize Processor & Metrics Ring-Buffer Eviction

    @Test("BlazeCDNClient snaps Resize processor to CDN bucket dimensions and BlazeMetricTracker evicts in O(1) FIFO order")
    func cdnBucketedResizeProcessorMatchesBucketDimensionsAndMetricsRingBufferEviction() async throws {
        let cdn = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://cdn.example.test")!,
                bucketPolicy: .default,
                diskCacheNamespace: "cdn-bucket-\(UUID().uuidString)"
            ),
            startNetworkMonitor: false
        )

        let reqA = try cdn.makeNukeImageRequest(for: BlazeCDNImageRequest(
            path: "/avatar.png",
            targetPixelSize: CGSize(width: 192, height: 192),
            downsampleToTargetSize: true
        ))
        let reqB = try cdn.makeNukeImageRequest(for: BlazeCDNImageRequest(
            path: "/avatar.png",
            targetPixelSize: CGSize(width: 199, height: 199),
            downsampleToTargetSize: true
        ))
        #expect(reqA.bucketedWidth == 240)
        #expect(reqB.bucketedWidth == 240)
        #expect(reqA.nukeRequest.urlRequest?.url == reqB.nukeRequest.urlRequest?.url)
        #expect(reqA.nukeRequest.processors.map(\.identifier) == reqB.nukeRequest.processors.map(\.identifier))

        let tracker = BlazeMetricTracker(isEnabled: true, maxStoredMetrics: 5)
        var recordedIDs: [UUID] = []
        for idx in 0..<12 {
            let id = UUID()
            recordedIDs.append(id)
            await tracker.record(BlazeAPIMetric(
                requestID: id,
                method: .get,
                host: "example.test",
                path: "/\(idx)",
                statusCode: 200,
                outcome: .success,
                initTimeMs: 0,
                networkTimeMs: 1,
                backoffWaitTimeMs: 0,
                parsingTimeMs: 0,
                retryCount: 0
            ))
        }
        let stored = await tracker.allMetrics()
        #expect(stored.count == 5)
        #expect(stored.map { $0.requestID } == Array(recordedIDs.suffix(5)))
    }

    // MARK: - 11. Cross-Origin Redirect Body Stripping

    @Test("Cross-origin 307 redirect under .followAll strips POST body and sensitive headers")
    func crossOriginRedirectStripsPostBodyAndAuthHeader() async {
        let srcURL = URL(string: "https://origin-a.test/start")!
        let dstURL = URL(string: "https://origin-b.test/target")!

        var origReq = URLRequest(url: srcURL)
        origReq.httpMethod = "POST"
        origReq.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        origReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        origReq.httpBody = Data("{\"value\":\"sensitive-payload\"}".utf8)

        var newReq = URLRequest(url: dstURL)
        newReq.httpMethod = "POST"
        newReq.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        newReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        newReq.setValue("29", forHTTPHeaderField: "Content-Length")
        newReq.httpBody = Data("{\"value\":\"sensitive-payload\"}".utf8)

        let redirectResp = HTTPURLResponse(
            url: srcURL,
            statusCode: 307,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": dstURL.absoluteString]
        )!

        let delegate = BlazeDefaultTrustDelegate(redirectPolicy: .followAll)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: origReq)

        let forwarded = await withCheckedContinuation { continuation in
            delegate.urlSession(
                session,
                task: task,
                willPerformHTTPRedirection: redirectResp,
                newRequest: newReq
            ) { result in
                continuation.resume(returning: result)
            }
        }
        #expect(forwarded != nil)
        #expect(forwarded?.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(forwarded?.value(forHTTPHeaderField: "Content-Type") == nil)
        #expect(forwarded?.value(forHTTPHeaderField: "Content-Length") == nil)
        #expect(forwarded?.httpBody == nil)
    }

    // MARK: - 12. PrivacyInfo.xcprivacy Reason Codes

    @Test("Privacy manifest declares SystemBootTime 35F9.1 and FileTimestamp C617.1")
    func privacyManifestDeclaresRequiredReasonCodes() throws {
        let manifestURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/Blaze/PrivacyInfo.xcprivacy")
        let data = try Data(contentsOf: manifestURL)
        let plist = try #require(
            try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        )
        let types = try #require(plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        let reasonsByCategory = Dictionary(uniqueKeysWithValues: types.compactMap { entry -> (String, [String])? in
            guard let category = entry["NSPrivacyAccessedAPIType"] as? String,
                  let reasons = entry["NSPrivacyAccessedAPITypeReasons"] as? [String] else {
                return nil
            }
            return (category, reasons)
        })
        #expect(reasonsByCategory["NSPrivacyAccessedAPICategorySystemBootTime"]?.contains("35F9.1") == true)
        #expect(reasonsByCategory["NSPrivacyAccessedAPICategoryFileTimestamp"]?.contains("C617.1") == true)
    }

    // MARK: - Helpers

    private func compressRawDeflate(_ input: Data) throws -> Data {
        let dstCapacity = max(64, input.count * 2 + 64)
        var dst = [UInt8](repeating: 0, count: dstCapacity)
        let written = input.withUnsafeBytes { srcPtr in
            compression_encode_buffer(
                &dst,
                dstCapacity,
                srcPtr.bindMemory(to: UInt8.self).baseAddress!,
                input.count,
                nil,
                COMPRESSION_ZLIB
            )
        }
        guard written > 0 else {
            throw BlazeError.encodingFailed("Raw deflate compression failed")
        }
        return Data(dst.prefix(written))
    }

    private func wrapGzip(rawDeflate: Data, uncompressedSize: Int) -> Data {
        var gz = Data([0x1F, 0x8B, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03])
        gz.append(rawDeflate)
        gz.append(contentsOf: [0, 0, 0, 0])
        let len = UInt32(uncompressedSize & 0xFFFF_FFFF)
        gz.append(UInt8(len & 0xFF))
        gz.append(UInt8((len >> 8) & 0xFF))
        gz.append(UInt8((len >> 16) & 0xFF))
        gz.append(UInt8((len >> 24) & 0xFF))
        return gz
    }
}

private final class RegressionLoopbackWSServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.blaze.regression.ws.server")
    private let portLock = BlazeLock<UInt16>(0)
    private let readySem = DispatchSemaphore(value: 0)
    var port: UInt16 { portLock.value }

    init() throws {
        let listener = try NWListener(using: .tcp, on: .any)
        self.listener = listener

        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .ready = state, let port = listener.port?.rawValue {
                self.portLock.setValue(port)
                self.readySem.signal()
            } else if case .failed = state {
                self.readySem.signal()
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }
        listener.start(queue: queue)
        _ = readySem.wait(timeout: .now() + 2)
        guard portLock.value > 0 else {
            listener.cancel()
            throw BlazeError.invalidResponse
        }
    }

    func stop() {
        listener.cancel()
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveHTTPUpgrade(on: connection, accumulated: Data())
    }

    private func receiveHTTPUpgrade(on connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self, error == nil else {
                connection.cancel()
                return
            }
            var buffer = accumulated
            if let data { buffer.append(data) }
            if let text = String(data: buffer, encoding: .utf8),
               let range = text.range(of: "\r\n\r\n") {
                let headersText = String(text[..<range.lowerBound])
                let keyLine = headersText
                    .split(separator: "\r\n")
                    .first { $0.lowercased().hasPrefix("sec-websocket-key:") }
                let key = keyLine?.split(separator: ":", maxSplits: 1).last?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let acceptInput = key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
                let digest = Insecure.SHA1.hash(data: Data(acceptInput.utf8))
                let acceptKey = Data(digest).base64EncodedString()
                let response = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(acceptKey)\r\n\r\n"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { sendErr in
                    guard sendErr == nil else {
                        connection.cancel()
                        return
                    }
                    let leftover = Data(text[range.upperBound...].utf8)
                    self.readWSFrames(on: connection, buffer: leftover)
                })
            } else if !isComplete {
                self.receiveHTTPUpgrade(on: connection, accumulated: buffer)
            } else {
                connection.cancel()
            }
        }
    }

    private func readWSFrames(on connection: NWConnection, buffer: Data) {
        var mutable = buffer
        while let (opcode, payload, consumed) = Self.parseFrame(from: mutable) {
            mutable.removeFirst(consumed)
            if opcode == 0x8 {
                connection.cancel()
                return
            }
            if opcode == 0x1 || opcode == 0x2 {
                let echo = Self.encodeFrame(opcode: opcode, payload: payload)
                connection.send(content: echo, completion: .contentProcessed { _ in })
            }
        }
        let remainder = mutable
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, error == nil else { return }
            var nextBuffer = remainder
            if let data { nextBuffer.append(data) }
            if isComplete && nextBuffer.isEmpty {
                connection.cancel()
                return
            }
            self.readWSFrames(on: connection, buffer: nextBuffer)
        }
    }

    private static func parseFrame(from data: Data) -> (opcode: UInt8, payload: Data, consumed: Int)? {
        guard data.count >= 2 else { return nil }
        let b0 = data[data.startIndex]
        let b1 = data[data.startIndex + 1]
        let opcode = b0 & 0x0F
        let masked = (b1 & 0x80) != 0
        var length = Int(b1 & 0x7F)
        var cursor = 2
        if length == 126 {
            guard data.count >= cursor + 2 else { return nil }
            length = (Int(data[data.startIndex + cursor]) << 8) | Int(data[data.startIndex + cursor + 1])
            cursor += 2
        } else if length == 127 {
            guard data.count >= cursor + 8 else { return nil }
            var len64: UInt64 = 0
            for i in 0..<8 {
                len64 = (len64 << 8) | UInt64(data[data.startIndex + cursor + i])
            }
            length = Int(len64)
            cursor += 8
        }
        var maskKey: [UInt8] = []
        if masked {
            guard data.count >= cursor + 4 else { return nil }
            maskKey = Array(data[(data.startIndex + cursor)..<(data.startIndex + cursor + 4)])
            cursor += 4
        }
        guard data.count >= cursor + length else { return nil }
        var payload = Data(data[(data.startIndex + cursor)..<(data.startIndex + cursor + length)])
        if masked {
            for i in 0..<payload.count {
                payload[payload.startIndex + i] ^= maskKey[i % 4]
            }
        }
        return (opcode, payload, cursor + length)
    }

    private static func encodeFrame(opcode: UInt8, payload: Data) -> Data {
        var frame = Data([0x80 | opcode])
        if payload.count < 126 {
            frame.append(UInt8(payload.count))
        } else if payload.count <= 0xFFFF {
            frame.append(126)
            frame.append(UInt8((payload.count >> 8) & 0xFF))
            frame.append(UInt8(payload.count & 0xFF))
        } else {
            frame.append(127)
            let len64 = UInt64(payload.count)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((len64 >> shift) & 0xFF))
            }
        }
        frame.append(payload)
        return frame
    }
}
