import Foundation
import Testing
import UIKit
@testable import Blaze

private struct ItemDTO: Codable, Sendable, Equatable {
    let id: String
    let count: Int
}

private struct BackendValidationError: Codable, Sendable, Equatable {
    let code: String
    let message: String
}

private final class CountingAuthRefresher: BlazeAuthRefreshHandler, @unchecked Sendable {
    let refreshCallsLock = BlazeLock(0)

    func shouldAttemptRefresh(statusCode: Int, headers: BlazeHeaders, attempt: Int) -> Bool {
        statusCode == 401 && attempt == 0
    }

    func refreshCredentials() async throws {
        refreshCallsLock.withLock { $0 += 1 }
    }
}

private final class TokenAdapter: BlazeRequestAdapter, @unchecked Sendable {
    let tokenLock = BlazeLock("initial-token")

    func adapt(_ request: URLRequest, context: BlazeAdapterContext) async throws -> URLRequest {
        var copy = request
        copy.setValue("Bearer \(tokenLock.value)", forHTTPHeaderField: "Authorization")
        return copy
    }
}

private actor MemoryLogSink: BlazeLogOutput {
    private(set) var messages: [String] = []
    func write(_ entry: BlazeNetworkLogEntry) async {
        messages.append(entry.formattedMessage)
    }
}

@Suite("Blaze 1.2 Features & OOM Memory Warning Purge")
struct BlazeV12FeaturesTests {
    private static func makeSamplePNGData(size: CGSize = CGSize(width: 12, height: 12)) -> Data {
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
        return image.pngData()!
    }

    @Test("Purges all in-memory CDN & API assets on UIApplication.didReceiveMemoryWarningNotification while preserving disk caches")
    func oomMemoryWarningPurgesRAMPreservingDisk() async throws {
        let cdnHost = "cdn-oom-\(UUID().uuidString).blaze.test"
        let apiHost = "api-oom-\(UUID().uuidString).blaze.test"
        let namespace = "oom-\(UUID().uuidString)"
        defer {
            MockURLProtocol.unregister(host: cdnHost)
            MockURLProtocol.unregister(host: apiHost)
        }

        let pngBytes = Self.makeSamplePNGData()
        let pdfBytes = Data("%PDF-1.7\nOOM_DISK_PRESERVED\n%%EOF".utf8)

        MockURLProtocol.register(host: cdnHost) { req in
            let path = req.url?.path ?? ""
            if path.contains("/docs/") {
                let res = HTTPURLResponse(
                    url: req.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/pdf"]
                )!
                return (res, pdfBytes)
            }
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "image/png"]
            )!
            return (res, pngBytes)
        }

        MockURLProtocol.register(host: apiHost) { req in
            let data = try JSONEncoder().encode(ItemDTO(id: "profile", count: 9))
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (res, data)
        }

        let cdn = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://\(cdnHost)")!,
                bucketPolicy: .default,
                diskCacheNamespace: namespace,
                memoryCacheSizeLimitBytes: 32 * 1024 * 1024,
                diskCacheSizeLimitBytes: 128 * 1024 * 1024,
                enableAutomaticMemoryWarningPurge: true,
                enableMetricsTracking: false,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        defer { cdn.clearCaches() }

        let api = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(apiHost)")!,
                enableMetricsTracking: false,
                enableInterceptorLogging: false,
                defaultCachePolicy: .returnCacheDataElseLoad(maxAge: nil),
                responseCacheMemoryLimitBytes: 16 * 1024 * 1024,
                enableAutomaticMemoryWarningPurge: true,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        // Populate Nuke RAM + Disk cache
        let imgReq = BlazeCDNImageRequest(path: "/images/avatar.png", targetPixelSize: CGSize(width: 120, height: 120))
        let nukeReq = try cdn.makeNukeImageRequest(for: imgReq).nukeRequest
        _ = try await cdn.loadImage(imgReq)
        #expect(cdn.imageCache.totalCount > 0)
        #expect(cdn.imagePipeline.cache.containsData(for: nukeReq) == true)

        // Populate CDN binary disk cache (PDF)
        let pdfRes = try await cdn.loadDocument(BlazeDocumentRequest(path: "/docs/terms.pdf", documentType: .pdf))
        #expect(FileManager.default.fileExists(atPath: pdfRes.localURL.path))

        // Populate API RAM cache
        let apiReq = AnyBlazeRequest<ItemDTO>(method: .get, path: "/v1/me")
        _ = try await api.send(apiReq)
        #expect(api.cachedResponseCount == 1)
        _ = try await api.send(apiReq) // Should hit RAM cache, not network
        #expect(MockURLProtocol.recordedRequests(for: apiHost).count == 1)

        // Observe didPurgeMemoryNotification
        let cdnNotified = BlazeLock(false)
        let apiNotified = BlazeLock(false)
        let token1 = NotificationCenter.default.addObserver(
            forName: BlazeCDNClient.didPurgeMemoryNotification,
            object: cdn,
            queue: nil
        ) { _ in
            cdnNotified.setValue(true)
        }
        let token2 = NotificationCenter.default.addObserver(
            forName: BlazeClient.didPurgeMemoryNotification,
            object: api,
            queue: nil
        ) { _ in
            apiNotified.setValue(true)
        }
        defer {
            NotificationCenter.default.removeObserver(token1)
            NotificationCenter.default.removeObserver(token2)
        }

        // Simulate iOS low-memory / OOM warning
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        await Task.yield()

        #expect(cdnNotified.value == true)
        #expect(apiNotified.value == true)
        #expect(cdn.memoryPurgeCount >= 1)
        #expect(api.memoryPurgeCount >= 1)

        // All in-memory caches are purged
        #expect(cdn.imageCache.totalCount == 0)
        #expect(api.cachedResponseCount == 0)

        // Disk caches are preserved
        #expect(cdn.imagePipeline.cache.containsData(for: nukeReq) == true)
        #expect(FileManager.default.fileExists(atPath: pdfRes.localURL.path) == true)

        // Subsequent API request hits network cleanly after RAM purge
        _ = try await api.send(apiReq)
        #expect(MockURLProtocol.recordedRequests(for: apiHost).count == 2)
    }

    @Test("Handles 204 No Content with BlazeEmptyResponse and preserves multi-value headers")
    func emptyResponse204AndMultiValueHeaders() async throws {
        let host = "empty204-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: host) }

        MockURLProtocol.register(host: host) { req in
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 204,
                httpVersion: nil,
                headerFields: nil
            )!
            return (res, Data())
        }

        var headers = BlazeHeaders()
        headers.add("X-Tag", value: "alpha")
        headers.add("X-Tag", value: "beta")
        #expect(headers.values(for: "x-tag") == ["alpha", "beta"])
        #expect(headers.totalEntryCount == 2)

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableInterceptorLogging: false,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        let response = try await client.send(
            AnyBlazeRequest<BlazeEmptyResponse>(method: .delete, path: "/items/42", headers: headers)
        )
        #expect(response.statusCode == 204)
    }

    @Test("Decodes structured backend error envelopes without leaking bodies into logs or descriptions")
    func backendErrorBodyCaptureAndZeroLogLeak() async throws {
        let host = "errbody-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: host) }

        let secretPhrase = "SENSITIVE_PII_TOKEN_9981"
        MockURLProtocol.register(host: host) { req in
            let body = try JSONEncoder().encode(
                BackendValidationError(code: "INVALID_INPUT", message: secretPhrase)
            )
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 422,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (res, body)
        }

        let logSink = MemoryLogSink()
        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableInterceptorLogging: true,
                captureBackendErrorBody: true,
                protocolClasses: [MockURLProtocol.self],
                logOutputs: [logSink]
            ),
            startNetworkMonitor: false
        )

        do {
            _ = try await client.send(AnyBlazeRequest<ItemDTO>(method: .get, path: "/validate"))
            Issue.record("Expected BlazeError.backendFailure")
        } catch let error as BlazeError {
            #expect(error.statusCode == 422)
            #expect(!(error.errorDescription ?? "").contains(secretPhrase))

            let decoded = error.decodeBackendError(as: BackendValidationError.self)
            #expect(decoded?.code == "INVALID_INPUT")
            #expect(decoded?.message == secretPhrase)

            let logs = await logSink.messages.joined(separator: "\n")
            #expect(!logs.contains(secretPhrase))
            #expect(!logs.contains("INVALID_INPUT"))
        }
    }

    @Test("Supports ETag 304 revalidation, outbound Brotli body compression, and idempotency-safe retry defaults")
    func etagRevalidationBrotliBodyAndIdempotentRetry() async throws {
        let host = "cache-comp-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: host) }

        let callCount = BlazeLock(0)
        MockURLProtocol.register(host: host) { req in
            let path = req.url?.path ?? ""
            if path == "/etag" {
                let n = callCount.withLock { c -> Int in c += 1; return c }
                if n == 1 {
                    let body = try JSONEncoder().encode(ItemDTO(id: "etag-item", count: 10))
                    let res = HTTPURLResponse(
                        url: req.url!,
                        statusCode: 200,
                        httpVersion: nil,
                        headerFields: ["ETag": "\"v1\"", "Content-Type": "application/json"]
                    )!
                    return (res, body)
                } else {
                    #expect(req.value(forHTTPHeaderField: "If-None-Match") == "\"v1\"")
                    let res = HTTPURLResponse(
                        url: req.url!,
                        statusCode: 304,
                        httpVersion: nil,
                        headerFields: ["ETag": "\"v1\""]
                    )!
                    return (res, Data())
                }
            } else if path == "/non-idempotent-post" {
                let res = HTTPURLResponse(url: req.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
                return (res, Data())
            } else {
                // compressed + idempotent POST succeeds on 2nd attempt
                let n = callCount.withLock { c -> Int in c += 1; return c }
                if n == 1 {
                    let res = HTTPURLResponse(url: req.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
                    return (res, Data())
                }
                let body = try JSONEncoder().encode(ItemDTO(id: "created", count: 1))
                let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (res, body)
            }
        }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableInterceptorLogging: false,
                enableExponentialBackoffRetry: true,
                exponentialBackoffPolicy: BlazeExponentialBackoffPolicy(maxRetries: 2, baseDelay: 0.01, jitterFactor: 0),
                responseCacheMemoryLimitBytes: 16 * 1024 * 1024,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        // 1) ETag 304 revalidation
        let etagReq = AnyBlazeRequest<ItemDTO>(method: .get, path: "/etag", cachePolicy: .revalidateETag)
        let first = try await client.send(etagReq)
        let second = try await client.send(etagReq)
        #expect(first.value == ItemDTO(id: "etag-item", count: 10))
        #expect(second.value == ItemDTO(id: "etag-item", count: 10))

        // 2) POST without Idempotency-Key MUST NOT auto-retry
        do {
            _ = try await client.send(
                AnyBlazeRequest<ItemDTO>(method: .post, path: "/non-idempotent-post", body: .jsonObject(["x": .int(1)]))
            )
            Issue.record("Expected 503 failure")
        } catch let error as BlazeError {
            #expect(error.statusCode == 503)
        }
        let nonIdempotentCalls = MockURLProtocol.recordedRequests(for: host).filter { $0.url?.path == "/non-idempotent-post" }
        #expect(nonIdempotentCalls.count == 1)

        // 3) POST WITH Idempotency-Key & compressBody retries cleanly and compresses outbound payload with Brotli
        callCount.setValue(0)
        let idemReq = AnyBlazeRequest<ItemDTO>(
            method: .post,
            path: "/idempotent-post",
            body: .text(String(repeating: "blaze-outbound-compress-", count: 10)),
            compressBody: true,
            idempotencyKey: "idem-key-777"
        )
        let created = try await client.send(idemReq)
        #expect(created.value.id == "created")

        let idemCalls = MockURLProtocol.recordedRequests(for: host).filter { $0.url?.path == "/idempotent-post" }
        #expect(idemCalls.count == 2)
        #expect(idemCalls[0].headers["Idempotency-Key"] == "idem-key-777")
        #expect(idemCalls[0].headers["Content-Encoding"] == "br")
        let decompressed = try BlazeBrotliCodec.decompress(idemCalls[0].body ?? Data())
        #expect(String(data: decompressed, encoding: .utf8) == String(repeating: "blaze-outbound-compress-", count: 10))
    }

    @Test("Enforces redirect policy (.deny and .followSameHostOnly)")
    func redirectPolicies() {
        let originURL = URL(string: "https://api.example.com/v1/user")!
        var origRequest = URLRequest(url: originURL)
        origRequest.httpMethod = "GET"

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let dummyTask = session.dataTask(with: origRequest)
        let response = HTTPURLResponse(url: originURL, statusCode: 302, httpVersion: nil, headerFields: nil)!

        // 1) .deny blocks all redirects
        let denyDelegate = BlazeDefaultTrustDelegate(redirectPolicy: .deny)
        let denyResult = BlazeLock<URLRequest?>(origRequest)
        denyDelegate.urlSession(
            session,
            task: dummyTask,
            willPerformHTTPRedirection: response,
            newRequest: URLRequest(url: URL(string: "https://api.example.com/v2/user")!)
        ) { req in
            denyResult.setValue(req)
        }
        #expect(denyResult.value == nil)

        // 2) .followSameHostOnly allows same host, blocks cross-host
        let sameHostDelegate = BlazeDefaultTrustDelegate(redirectPolicy: .followSameHostOnly)
        let sameHostAllowed = BlazeLock<URLRequest?>(nil)
        sameHostDelegate.urlSession(
            session,
            task: dummyTask,
            willPerformHTTPRedirection: response,
            newRequest: URLRequest(url: URL(string: "https://api.example.com/v2/user")!)
        ) { req in
            sameHostAllowed.setValue(req)
        }
        #expect(sameHostAllowed.value?.url?.path == "/v2/user")

        let crossHostBlocked = BlazeLock<URLRequest?>(origRequest)
        sameHostDelegate.urlSession(
            session,
            task: dummyTask,
            willPerformHTTPRedirection: response,
            newRequest: URLRequest(url: URL(string: "https://evil.otherdomain.com/steal")!)
        ) { req in
            crossHostBlocked.setValue(req)
        }
        #expect(crossHostBlocked.value == nil)
    }

    @Test("Per-host circuit breaker fails fast when open and recovers after cooldown")
    func circuitBreakerTripsAndRecovers() async throws {
        let host = "cb-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: host) }

        let shouldFail = BlazeLock(true)
        MockURLProtocol.register(host: host) { req in
            if shouldFail.value {
                let res = HTTPURLResponse(url: req.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
                return (res, Data())
            }
            let body = try JSONEncoder().encode(ItemDTO(id: "recovered", count: 1))
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (res, body)
        }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableInterceptorLogging: false,
                enableExponentialBackoffRetry: false,
                circuitBreakerPolicy: BlazeCircuitBreakerPolicy(failureThreshold: 2, cooldownDuration: 0.12),
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        let req = AnyBlazeRequest<ItemDTO>(method: .get, path: "/health")
        _ = try? await client.send(req)
        _ = try? await client.send(req)

        // Breaker is now open; 3rd call must throw .circuitBreakerOpen without hitting network
        do {
            _ = try await client.send(req)
            Issue.record("Expected circuitBreakerOpen error")
        } catch let error as BlazeError {
            #expect(error == .circuitBreakerOpen(host: host))
        }
        #expect(MockURLProtocol.recordedRequests(for: host).count == 2)

        // Wait past cooldown, allow server recovery, verify halfOpen -> closed
        shouldFail.setValue(false)
        try await Task.sleep(for: .seconds(0.16))

        let recovered = try await client.send(req)
        #expect(recovered.value.id == "recovered")
        let state = await client.circuitBreaker?.currentState(for: host)
        #expect(state == .closed)
    }

    @Test("Per-host rate limiter bounds maximum concurrent in-flight requests")
    func rateLimiterCapsConcurrency() async throws {
        let host = "ratelimit-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: host) }

        let active = BlazeLock(0)
        let peak = BlazeLock(0)

        MockURLProtocol.register(host: host, delay: 0.05) { req in
            active.withLock { current in
                current += 1
                peak.withLock { p in
                    if current > p { p = current }
                }
            }
            defer { active.withLock { $0 -= 1 } }
            let body = try JSONEncoder().encode(ItemDTO(id: "ok", count: 1))
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (res, body)
        }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableInterceptorLogging: false,
                enableRequestCoalescing: false,
                rateLimiterPolicy: BlazeRateLimiterPolicy(maxConcurrentRequestsPerHost: 2),
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        try await withThrowingTaskGroup(of: ItemDTO.self) { group in
            for idx in 0..<6 {
                group.addTask {
                    try await client.request(AnyBlazeRequest<ItemDTO>(method: .get, path: "/item/\(idx)"))
                }
            }
            for try await _ in group {}
        }

        #expect(peak.value <= 2)
        #expect(MockURLProtocol.recordedRequests(for: host).count == 6)
    }

    @Test("Supports streaming file uploads, resumable downloads, and Server-Sent Events (SSE)")
    func streamingUploadDownloadAndSSE() async throws {
        let host = "stream-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: host) }

        MockURLProtocol.register(host: host) { req in
            let path = req.url?.path ?? ""
            if path == "/upload" {
                let body = try JSONEncoder().encode(ItemDTO(id: "uploaded", count: 7))
                let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (res, body)
            } else if path == "/download" {
                let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (res, Data("DOWNLOADED_BINARY_CONTENT".utf8))
            } else {
                let sseText = """
                id: evt-1
                event: message
                data: hello

                id: evt-2
                event: update
                data: line one
                data: line two

                """
                let res = HTTPURLResponse(
                    url: req.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "text/event-stream"]
                )!
                return (res, Data(sseText.utf8))
            }
        }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableInterceptorLogging: false,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        // 1) Streaming upload from file
        let uploadSource = FileManager.default.temporaryDirectory
            .appendingPathComponent("blaze-upload-src-\(UUID().uuidString).bin")
        try Data("LARGE_DISK_PAYLOAD_XYZ".utf8).write(to: uploadSource)
        defer { try? FileManager.default.removeItem(at: uploadSource) }

        let uploadReq = AnyBlazeRequest<ItemDTO>(
            method: .post,
            path: "/upload",
            contentType: .multipartFormData(boundary: "StreamBoundary"),
            body: .multipartParts([BlazeMultipartPart(name: "asset", mimeType: "application/octet-stream", fileURL: uploadSource)])
        )
        let uploaded = try await client.upload(uploadReq).value
        #expect(uploaded.value == ItemDTO(id: "uploaded", count: 7))
        let recordedUpload = MockURLProtocol.recordedRequests(for: host).first { $0.url?.path == "/upload" }
        let uploadWireString = String(data: recordedUpload?.body ?? Data(), encoding: .utf8) ?? ""
        #expect(uploadWireString.contains("LARGE_DISK_PAYLOAD_XYZ"))

        // 2) Streaming download to destination file
        let downloadDest = FileManager.default.temporaryDirectory
            .appendingPathComponent("blaze-download-dest-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: downloadDest) }

        let dlHandle = client.download(
            AnyBlazeRequest<BlazeEmptyResponse>(method: .get, path: "/download"),
            to: downloadDest
        )
        let dlResult = try await dlHandle.value
        #expect(dlResult.statusCode == 200)
        #expect(try Data(contentsOf: dlResult.fileURL) == Data("DOWNLOADED_BINARY_CONTENT".utf8))

        // 3) Server-Sent Events stream + split-chunk SSE parser verification
        var receivedSSE: [BlazeSSEEvent] = []
        for try await event in client.streamSSE(AnyBlazeRequest<BlazeEmptyResponse>(method: .get, path: "/events")) {
            receivedSSE.append(event)
        }
        #expect(receivedSSE == [
            BlazeSSEEvent(id: "evt-1", event: "message", data: "hello"),
            BlazeSSEEvent(id: "evt-2", event: "update", data: "line one\nline two")
        ])

        var parser = BlazeSSEParser()
        let split1 = try parser.feed(Data("id: 10\neve".utf8))
        let split2 = try parser.feed(Data("nt: ping\ndata: ok\n\n".utf8))
        #expect(split1.isEmpty)
        #expect(split2 == [BlazeSSEEvent(id: "10", event: "ping", data: "ok")])
    }

    @Test("CDN executes requestAdapters, single-flight 401 refresh, and LRU disk cache size eviction")
    func cdnAdapter401AndLRUDiskEviction() async throws {
        let cdnHost = "cdn-v12-\(UUID().uuidString).blaze.test"
        let namespace = "lru-\(UUID().uuidString)"
        defer { MockURLProtocol.unregister(host: cdnHost) }

        let refresher = CountingAuthRefresher()
        let adapter = TokenAdapter()
        let pdfAttempts = BlazeLock(0)

        MockURLProtocol.register(host: cdnHost) { req in
            let path = req.url?.path ?? ""
            if path == "/docs/auth.pdf" {
                let n = pdfAttempts.withLock { c -> Int in c += 1; return c }
                if n == 1 {
                    #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer initial-token")
                    adapter.tokenLock.setValue("refreshed-cdn-token")
                    let res = HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
                    return (res, Data())
                }
                #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer refreshed-cdn-token")
            }
            let payload = Data(repeating: 0x41, count: 65) // 65 bytes each + meta sidecar
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/pdf"]
            )!
            return (res, payload)
        }

        let cdn = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://\(cdnHost)")!,
                diskCacheNamespace: namespace,
                diskCacheSizeLimitBytes: 120,
                requestAdapters: [adapter],
                authRefreshHandler: refresher,
                enableMetricsTracking: false,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        defer { cdn.clearCaches() }

        let doc1 = try await cdn.loadDocument(BlazeDocumentRequest(path: "/docs/auth.pdf", documentType: .pdf))
        #expect(refresher.refreshCallsLock.value == 1)
        #expect(FileManager.default.fileExists(atPath: doc1.localURL.path))

        // Wait briefly so modification timestamp ordering is distinct, then write doc2 (65 bytes > 120 byte combined limit)
        try await Task.sleep(for: .seconds(0.05))
        let doc2 = try await cdn.loadDocument(BlazeDocumentRequest(path: "/docs/second.pdf", documentType: .pdf))

        #expect(FileManager.default.fileExists(atPath: doc2.localURL.path))
        #expect(cdn.binaryDiskCacheUsageBytes() <= 120)
        #expect(!FileManager.default.fileExists(atPath: doc1.localURL.path))
    }
}
