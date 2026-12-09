import Foundation
import Network
import Testing
import UIKit
#if canImport(CoreTelephony) && !targetEnvironment(macCatalyst)
@preconcurrency import CoreTelephony
#endif
@testable import Blaze

// MARK: - Helpers & Test Doubles

private struct EmptyModel: Codable, Sendable, Equatable {}

private struct SimplePayload: Codable, Sendable, Equatable {
    let ok: Bool
}

private struct GetWithBodyInvalidRequest: BlazeRequest {
    typealias Response = SimplePayload
    let method: BlazeHTTPMethod = .get
    let path = "/invalid-body"
    var body: BlazeRequestBody? { .text("illegal") }
}

private struct SimpleGetRequest: BlazeRequest {
    typealias Response = SimplePayload
    let method: BlazeHTTPMethod = .get
    let path: String
    var query: BlazeQueryBuilder = BlazeQueryBuilder()
    var headers: BlazeHeaders = BlazeHeaders()
    var cachePolicy: BlazeAPICachePolicy? = nil
    var allowsRetry: Bool = true
    var debounceInterval: Duration? = nil
    var cancellationKey: String? = nil
    var idempotencyKey: String? = nil
    var hostOverride: String? = nil
    var baseURLOverride: URL? = nil
}

private struct PostCompressedRequest: BlazeRequest {
    typealias Response = SimplePayload
    let method: BlazeHTTPMethod = .post
    let path: String
    let body: BlazeRequestBody?
    let contentType: BlazeContentType
    let compressBody: Bool?

    init(
        path: String = "/compressed-check",
        body: BlazeRequestBody?,
        contentType: BlazeContentType = .json,
        compressBody: Bool? = nil
    ) {
        self.path = path
        self.body = body
        self.contentType = contentType
        self.compressBody = compressBody
    }
}

private struct ThrowingAdapter: BlazeRequestAdapter {
    func adapt(_ urlRequest: URLRequest, context: BlazeAdapterContext) async throws -> URLRequest {
        throw BlazeError.encodingFailed("adapter failed")
    }
}

private struct SlowAdapter: BlazeRequestAdapter {
    let delay: Duration
    func adapt(_ urlRequest: URLRequest, context: BlazeAdapterContext) async throws -> URLRequest {
        try await Task.sleep(for: delay)
        return urlRequest
    }
}

private actor CountingMetricSink: BlazeMetricSink {
    private(set) var recorded: [BlazeAPIMetric] = []
    func didRecordMetric(_ metric: BlazeAPIMetric) async {
        recorded.append(metric)
    }
}

private struct FailingAuthRefreshHandler: BlazeAuthRefreshHandler {
    func shouldAttemptRefresh(statusCode: Int, headers: BlazeHeaders, attempt: Int) -> Bool {
        statusCode == 401 && attempt == 0
    }

    func refreshCredentials() async throws {
        throw BlazeError.backendFailure(statusCode: 401, headers: BlazeHeaders())
    }
}

private actor SucceedingAuthRefreshHandler: BlazeAuthRefreshHandler {
    private(set) var refreshes = 0
    func refreshCredentials() async throws {
        refreshes += 1
    }
}

private final class DummyChallengeSender: NSObject, URLAuthenticationChallengeSender, @unchecked Sendable {
    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
    func cancel(_ challenge: URLAuthenticationChallenge) {}
}

/// Flexible mock `URLProtocol` allowing non-HTTP `URLResponse`, chunked streams, delays, and custom failures.
private final class FlexibleMockURLProtocol: URLProtocol, @unchecked Sendable {
    enum Mode: Sendable {
        case http(statusCode: Int, headers: [String: String], body: Data, chunks: [Data]? = nil, delay: TimeInterval = 0)
        case nonHTTPResponse(body: Data)
        case fail(URLError.Code)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var respondersByHost: [String: @Sendable (URLRequest) -> Mode] = [:]
    private let cancelled = BlazeLock(false)

    static func register(host: String, responder: @escaping @Sendable (URLRequest) -> Mode) {
        lock.lock()
        respondersByHost[host.lowercased()] = responder
        lock.unlock()
    }

    static func unregister(host: String) {
        lock.lock()
        respondersByHost.removeValue(forKey: host.lowercased())
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let host = (request.url?.host ?? "").lowercased()
        Self.lock.lock()
        let responder = Self.respondersByHost[host]
        Self.lock.unlock()

        guard let responder else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }

        let mode = responder(request)
        let execute: @Sendable () -> Void = { [weak self] in
            guard let self, !self.cancelled.value else { return }
            switch mode {
            case .fail(let code):
                self.client?.urlProtocol(self, didFailWithError: URLError(code))
            case .nonHTTPResponse(let body):
                let resp = URLResponse(
                    url: self.request.url ?? URL(string: "https://example.com")!,
                    mimeType: "application/octet-stream",
                    expectedContentLength: body.count,
                    textEncodingName: nil
                )
                self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                if !body.isEmpty {
                    self.client?.urlProtocol(self, didLoad: body)
                }
                self.client?.urlProtocolDidFinishLoading(self)
            case .http(let statusCode, let headers, let body, let chunks, _):
                let resp = HTTPURLResponse(
                    url: self.request.url ?? URL(string: "https://example.com")!,
                    statusCode: statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: headers
                )!
                self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                if let chunks {
                    for chunk in chunks {
                        guard !self.cancelled.value else { return }
                        self.client?.urlProtocol(self, didLoad: chunk)
                    }
                } else if !body.isEmpty {
                    self.client?.urlProtocol(self, didLoad: body)
                }
                self.client?.urlProtocolDidFinishLoading(self)
            }
        }

        if case .http(_, _, _, _, let delay) = mode, delay > 0 {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: execute)
        } else {
            execute()
        }
    }

    override func stopLoading() {
        cancelled.setValue(true)
    }
}

/// Minimal loopback TCP HTTP server for triggering genuine `URLSessionTaskMetrics` and resumable downloads.
private final class LoopbackHTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.blaze.test.loopback")
    private let portLock = BlazeLock<UInt16>(0)
    private let readySem = DispatchSemaphore(value: 0)

    init(
        statusLine: String = "200 OK",
        body: Data,
        headers: [String: String] = ["Content-Type": "application/json"],
        partialFirstChunkDelay: TimeInterval = 0
    ) throws {
        let fullBody = body
        self.listener = try NWListener(using: .tcp, on: .any)
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .ready = state, let port = self.listener.port?.rawValue {
                self.portLock.setValue(port)
                self.readySem.signal()
            } else if case .failed = state {
                self.readySem.signal()
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            guard let self else { return }
            conn.start(queue: self.queue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 131072) { data, _, _, _ in
                let reqText = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                var rangeStart: Int?
                for line in reqText.split(separator: "\r\n") {
                    if line.lowercased().hasPrefix("range: bytes=") {
                        let spec = line.dropFirst("range: bytes=".count)
                        if let dash = spec.firstIndex(of: "-") {
                            rangeStart = Int(spec[..<dash])
                        }
                    }
                }

                if let start = rangeStart, start < fullBody.count {
                    let slice = fullBody[start...]
                    let hdr = "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(start)-\(fullBody.count - 1)/\(fullBody.count)\r\nContent-Length: \(slice.count)\r\nAccept-Ranges: bytes\r\nETag: \"v1\"\r\nConnection: close\r\n\r\n"
                    var payload = Data(hdr.utf8)
                    payload.append(slice)
                    conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
                    return
                }

                var headerText = "HTTP/1.1 \(statusLine)\r\nContent-Length: \(fullBody.count)\r\nAccept-Ranges: bytes\r\nETag: \"v1\"\r\nConnection: close\r\n"
                for (k, v) in headers {
                    headerText += "\(k): \(v)\r\n"
                }
                headerText += "\r\n"

                if partialFirstChunkDelay > 0, fullBody.count > 64 {
                    var headPayload = Data(headerText.utf8)
                    headPayload.append(fullBody.prefix(64))
                    let rest = Data(fullBody.dropFirst(64))
                    conn.send(content: headPayload, completion: .contentProcessed { _ in
                        self.queue.asyncAfter(deadline: .now() + partialFirstChunkDelay) {
                            conn.send(content: rest, completion: .contentProcessed { _ in
                                conn.cancel()
                            })
                        }
                    })
                } else {
                    var full = Data(headerText.utf8)
                    full.append(fullBody)
                    conn.send(content: full, completion: .contentProcessed { _ in
                        conn.cancel()
                    })
                }
            }
        }
        listener.start(queue: queue)
        _ = readySem.wait(timeout: .now() + 2)
    }

    var baseURL: URL {
        URL(string: "http://127.0.0.1:\(portLock.value)")!
    }

    func stop() {
        listener.cancel()
    }
}

@Suite("Blaze Client, Transport, Cache, Resilience & Agent Coverage")
struct BlazeClientTransportAndResilienceCoverageTests {

    // MARK: - Host Manager

    @Test("BlazeHostManager covers currentHost, updateBaseURL, updateHost scheme/port/errors, and resolveBaseURL overrides")
    func hostManagerFullCoverage() throws {
        let manager = BlazeHostManager(baseURL: URL(string: "https://api.v1.test")!)
        #expect(manager.currentHost == "api.v1.test")

        let overrideURL = URL(string: "https://override.test:8443/prefix")!
        #expect(try manager.resolveBaseURL(baseURLOverride: overrideURL, hostOverride: nil) == overrideURL)
        #expect(try manager.resolveBaseURL(baseURLOverride: overrideURL, hostOverride: "   ") == overrideURL)
        #expect(try manager.resolveBaseURL(baseURLOverride: nil, hostOverride: "edge.test").host == "edge.test")

        #expect(throws: BlazeError.self) {
            try manager.updateHost("   ")
        }
        #expect(throws: BlazeError.self) {
            try manager.updateHost("bad host with spaces")
        }

        try manager.updateHost("api.v2.test", scheme: "http", port: 8080)
        #expect(manager.currentBaseURL.absoluteString == "http://api.v2.test:8080")

        let replaced = URL(string: "https://replaced.test")!
        manager.updateBaseURL(replaced)
        #expect(manager.currentBaseURL == replaced)
    }

    // MARK: - Trust Delegate Direct Branch Coverage

    @Test("BlazeDefaultTrustDelegate covers challenges, redirect policies, non-HTTP, download move failures, and background completion")
    func trustDelegateFullCoverage() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let task = session.dataTask(with: URL(string: "https://origin.test/path")!)
        let redirectResp = HTTPURLResponse(
            url: URL(string: "https://origin.test/path")!,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        let sameHostReq = URLRequest(url: URL(string: "https://origin.test/next")!)
        let crossHostReq = URLRequest(url: URL(string: "https://other.test/next")!)

        // Redirect policies: .followAll, .deny, .followSameHostOnly (same + different host)
        for (policy, req, expectedNil): (BlazeRedirectPolicy, URLRequest, Bool) in [
            (.followAll, crossHostReq, false),
            (.deny, sameHostReq, true),
            (.followSameHostOnly, sameHostReq, false),
            (.followSameHostOnly, crossHostReq, true)
        ] {
            let delegate = BlazeDefaultTrustDelegate(redirectPolicy: policy)
            let result = await withCheckedContinuation { cont in
                delegate.urlSession(session, task: task, willPerformHTTPRedirection: redirectResp, newRequest: req) { r in
                    cont.resume(returning: r)
                }
            }
            #expect((result == nil) == expectedNil)
        }

        // TLS challenges
        let delegate = BlazeDefaultTrustDelegate()
        let space = URLProtectionSpace(
            host: "origin.test",
            port: 443,
            protocol: NSURLProtectionSpaceHTTPS,
            realm: nil,
            authenticationMethod: NSURLAuthenticationMethodDefault
        )
        let challenge = URLAuthenticationChallenge(
            protectionSpace: space,
            proposedCredential: nil,
            previousFailureCount: 0,
            failureResponse: nil,
            error: nil,
            sender: DummyChallengeSender()
        )
        let disp1 = await withCheckedContinuation { cont in
            delegate.urlSession(session, didReceive: challenge) { d, _ in cont.resume(returning: d) }
        }
        let disp2 = await withCheckedContinuation { cont in
            delegate.urlSession(session, task: task, didReceive: challenge) { d, _ in cont.resume(returning: d) }
        }
        #expect(disp1 == .performDefaultHandling)
        #expect(disp2 == .performDefaultHandling)

        // Upload progress handler dispatch
        let sentBox = BlazeLock<Int64>(0)
        delegate.registerProgressHandler(forTaskIdentifier: task.taskIdentifier) { prog in
            sentBox.setValue(prog.bytesTransferred)
        }
        delegate.urlSession(session, task: task, didSendBodyData: 50, totalBytesSent: 50, totalBytesExpectedToSend: 100)
        #expect(sentBox.value == 50)
        _ = delegate.consumeMetrics(forTaskIdentifier: task.taskIdentifier)

        // didReceive response with unregistered stream -> .allow
        let dispositionUnreg = await withCheckedContinuation { cont in
            delegate.urlSession(session, dataTask: task, didReceive: redirectResp) { d in cont.resume(returning: d) }
        }
        #expect(dispositionUnreg == .allow)

        // Download registration missing / didCompleteWithError(nil) -> .invalidResponse
        let dummyDL = session.downloadTask(with: URL(string: "https://origin.test/f.bin")!)
        delegate.urlSession(session, downloadTask: dummyDL, didFinishDownloadingTo: FileManager.default.temporaryDirectory)

        await #expect(throws: BlazeError.invalidResponse) {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<BlazeDownloadResult, Error>) in
                let reg = BlazeDefaultTrustDelegate.DownloadRegistration(
                    requestID: UUID(),
                    destinationURL: FileManager.default.temporaryDirectory.appendingPathComponent("unused-\(UUID().uuidString)"),
                    progress: { _ in },
                    continuation: cont
                )
                delegate.registerDownload(forTaskIdentifier: dummyDL.taskIdentifier, registration: reg)
                delegate.urlSession(session, task: dummyDL, didCompleteWithError: nil)
            }
        }

        // Background session events completion callback (tested via ephemeral delegate + async main drain)
        let bgFlag = BlazeLock(false)
        let bgClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://bg.test")!,
                enableInterceptorLogging: true,
                backgroundSessionIdentifier: "com.blaze.test.bg.\(UUID().uuidString)",
                sharedContainerIdentifier: "group.blaze.test",
                logOutputs: []
            ),
            startNetworkMonitor: false
        )
        bgClient.handleBackgroundSessionEvents {
            bgFlag.setValue(true)
        }
        bgClient.trustDelegate.urlSessionDidFinishEvents(forBackgroundURLSession: session)
        for _ in 0..<50 {
            if bgFlag.value { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(bgFlag.value == true)
    }

    // MARK: - BlazeClient Edge Paths, Compression, Cache MaxAge/If-Modified-Since, Metrics & Loopback HTTP

    @Test("BlazeClient covers updateBaseURL, userAgent injection, sendDebounced defaults, compression toggles, cache maxAge & 304, build/decode errors, and real URLSessionTaskMetrics")
    func clientPipelineAndLoopbackMetrics() async throws {
        let host = "client-cov-\(UUID().uuidString).test"
        FlexibleMockURLProtocol.register(host: host) { req in
            let path = req.url?.path ?? ""
            if path == "/compressed-check" {
                let hasBrotliEncoding = req.value(forHTTPHeaderField: "Content-Encoding") == "br"
                let ok = hasBrotliEncoding || (req.httpBody?.isEmpty ?? true)
                return .http(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data("{\"ok\":\(ok)}".utf8))
            }
            if path == "/bad-json" {
                return .http(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data("not-json".utf8))
            }
            if path == "/if-modified" {
                if req.value(forHTTPHeaderField: "If-Modified-Since") != nil {
                    return .http(statusCode: 304, headers: ["X-Reval": "yes"], body: Data())
                }
                return .http(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json", "Last-Modified": "Wed, 21 Oct 2015 07:28:00 GMT"],
                    body: Data("{\"ok\":true}".utf8)
                )
            }
            if path == "/non-http" {
                return .nonHTTPResponse(body: Data("x".utf8))
            }
            return .http(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data("{\"ok\":true}".utf8))
        }
        defer { FlexibleMockURLProtocol.unregister(host: host) }

        let sink = CountingMetricSink()
        let customUA = BlazeUserAgentProvider(
            configuration: BlazeUserAgentConfiguration(appName: "TestApp", networkTypeOverride: "WiFi"),
            startMonitoring: false
        )
        let config = BlazeConfiguration(
            baseURL: URL(string: "https://wrong.test")!,
            enableRequestBodyCompression: false,
            enableMetricsTracking: true,
            defaultDebounceInterval: .milliseconds(20),
            defaultCachePolicy: .networkOnly,
            responseCacheMemoryLimitBytes: 1024 * 64,
            enablePersistentResponseCache: true,
            responseCacheDiskLimitBytes: 1024 * 128,
            responseCacheNamespace: "client-cov-\(UUID().uuidString)",
            enableAutomaticMemoryWarningPurge: false,
            protocolClasses: [FlexibleMockURLProtocol.self],
            metricSinks: [sink]
        )
        let client = BlazeClient(configuration: config, userAgentProvider: customUA, startNetworkMonitor: false)
        defer { client.clearAllCaches() }

        // updateBaseURL
        client.updateBaseURL(URL(string: "https://\(host)")!)
        #expect(client.currentBaseURL.host == host)

        // sendDebounced with default params (key: nil, duration: nil)
        let debounced = try await client.sendDebounced(SimpleGetRequest(path: "/debounced"))
        #expect(debounced.value.ok == true)
        if let metric = debounced.metric {
            let rendered = await client.recordRenderingTime(requestID: metric.requestID, durationMs: 4.5)
            #expect(rendered?.renderingTimeMs == 4.5)
            let renderOut = await client.measureRender(requestID: metric.requestID) { 99 }
            #expect(renderOut == 99)
        }

        // Request body compression ON, OFF, and empty body skip
        let compRes = try await client.request(
            PostCompressedRequest(body: .text("{\"k\":\"value\"}"), compressBody: true)
        )
        #expect(compRes.ok == true)

        let uncompRes = try await client.request(
            PostCompressedRequest(path: "/upload", body: .text("{\"k\":\"value\"}"), compressBody: false)
        )
        #expect(uncompRes.ok == true)

        let emptyBodyReq = PostCompressedRequest(body: .data(Data()), compressBody: true)
        let builtEmpty = try client.buildURLRequest(emptyBodyReq)
        #expect(builtEmpty.value(forHTTPHeaderField: "Content-Encoding") == nil)

        // Invalid GET with body inside performRequest -> records failure metric
        await #expect(throws: BlazeError.self) {
            _ = try await client.request(GetWithBodyInvalidRequest())
        }

        // Decoding error inside executePipeline -> records failure metric
        await #expect(throws: BlazeError.self) {
            _ = try await client.request(SimpleGetRequest(path: "/bad-json"))
        }

        // Non-HTTP response -> BlazeError.invalidResponse
        await #expect(throws: BlazeError.invalidResponse) {
            _ = try await client.request(SimpleGetRequest(path: "/non-http"))
        }

        // Expired cache maxAge triggers network reload
        let maxAgeReq = SimpleGetRequest(path: "/max-age", cachePolicy: .returnCacheDataElseLoad(maxAge: 0.02))
        _ = try await client.request(maxAgeReq)
        #expect(client.cachedResponseCount >= 1)
        #expect(client.diskCachedResponseCount >= 1)
        try await Task.sleep(for: .milliseconds(40))
        _ = try await client.request(maxAgeReq) // expired -> reloads

        // If-Modified-Since revalidation (304 path without ETag)
        let imsReq = SimpleGetRequest(path: "/if-modified", cachePolicy: .revalidateETag)
        let firstIMS = try await client.send(imsReq)
        #expect(firstIMS.value.ok == true)
        let secondIMS = try await client.send(imsReq)
        #expect(secondIMS.headers["X-Reval"] == "yes")

        // Real loopback NWListener HTTP server for genuine URLSessionTaskMetrics + transport decoding check
        let server = try LoopbackHTTPServer(body: Data("{\"ok\":true}".utf8))
        defer { server.stop() }
        let logOutput = CapturingLogOutput()
        let realMetricsClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: server.baseURL,
                enableMetricsTracking: true,
                enableInterceptorLogging: true,
                logOutputs: [logOutput]
            ),
            startNetworkMonitor: false
        )
        let realResp = try await realMetricsClient.send(SimpleGetRequest(path: "/real"))
        #expect(realResp.value.ok == true)
        #expect(realResp.metric?.transport?.networkProtocolName != nil)
        #expect(realResp.metric?.transport?.wireBytesReceived ?? 0 > 0)
        #expect((await logOutput.entries).last?.formattedMessage.contains("proto=") == true)
    }

    // MARK: - Uploads, Downloads, SSE & Byte Streaming Edge Cases

    @Test("BlazeClient+Transfers covers upload body modes, upload errors/cancel, download non-HTTP/error/move failure/cancel/resume, and streamBytes edge cases")
    func clientTransfersEdgeCases() async throws {
        let host = "transfers-cov-\(UUID().uuidString).test"
        let tempUploadFile = FileManager.default.temporaryDirectory.appendingPathComponent("blaze-up-\(UUID().uuidString).txt")
        try Data("upload-file-bytes".utf8).write(to: tempUploadFile)
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        FlexibleMockURLProtocol.register(host: host) { req in
            let path = req.url?.path ?? ""
            if path == "/non-http" {
                return .nonHTTPResponse(body: Data())
            }
            if path == "/err500" {
                return .http(statusCode: 500, headers: ["X-Fail": "1"], body: Data("fail-body".utf8))
            }
            if path == "/slow" {
                return .http(statusCode: 200, headers: [:], body: Data("slow".utf8), delay: 0.4)
            }
            if path == "/chunks" {
                return .http(statusCode: 200, headers: [:], body: Data(), chunks: [Data("a".utf8), Data("b".utf8), Data("c".utf8)])
            }
            return .http(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data("{\"ok\":true}".utf8))
        }
        defer { FlexibleMockURLProtocol.unregister(host: host) }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                protocolClasses: [FlexibleMockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        // Upload with .fileURL
        let fileUp = try await client.upload(
            PostCompressedRequest(path: "/up", body: .fileURL(tempUploadFile), contentType: .octetStream)
        ).value
        #expect(fileUp.value.ok == true)

        // Upload with .data (triggers temp file creation and cleanup)
        let dataUp = try await client.upload(
            PostCompressedRequest(path: "/up", body: .data(Data("{\"a\":1}".utf8)), contentType: .json)
        ).value
        #expect(dataUp.value.ok == true)

        // Upload with .multipartParts while contentType defaults to .json (hits fallback BlazeMultipartBodyEncoder)
        let mpUp = try await client.upload(
            PostCompressedRequest(path: "/up", body: .multipartParts([BlazeMultipartPart(name: "f", data: Data("x".utf8))]), contentType: .json)
        ).value
        #expect(mpUp.value.ok == true)

        // Upload with nil body -> throws encodingFailed
        await #expect(throws: BlazeError.self) {
            _ = try await client.upload(SimpleGetRequest(path: "/up")).value
        }

        // Upload non-HTTP response -> throws invalidResponse
        struct UploadNonHTTP: BlazeRequest {
            typealias Response = SimplePayload
            let method: BlazeHTTPMethod = .post
            let path = "/non-http"
            let body: BlazeRequestBody? = .data(Data("1".utf8))
        }
        await #expect(throws: BlazeError.invalidResponse) {
            _ = try await client.upload(UploadNonHTTP()).value
        }

        // Upload cancellation
        struct UploadSlow: BlazeRequest {
            typealias Response = SimplePayload
            let method: BlazeHTTPMethod = .post
            let path = "/slow"
            let body: BlazeRequestBody? = .data(Data("1".utf8))
        }
        let cancelledUp = client.upload(UploadSlow())
        cancelledUp.cancel()
        await #expect(throws: BlazeError.cancelled) {
            _ = try await cancelledUp.value
        }

        // Download non-HTTP
        let destRoot = FileManager.default.temporaryDirectory.appendingPathComponent("blaze-dl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: destRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: destRoot) }

        await #expect(throws: BlazeError.invalidResponse) {
            _ = try await client.download(SimpleGetRequest(path: "/non-http"), to: destRoot.appendingPathComponent("a.bin")).value
        }

        // Download 500 error (reads bodyData)
        await #expect(throws: BlazeError.self) {
            _ = try await client.download(SimpleGetRequest(path: "/err500"), to: destRoot.appendingPathComponent("b.bin")).value
        }

        // Download move failure: file at parent path forces createDirectory/moveItem failure
        let fileAsParent = destRoot.appendingPathComponent("file-as-parent")
        try Data("x".utf8).write(to: fileAsParent)
        await #expect(throws: BlazeError.self) {
            _ = try await client.download(SimpleGetRequest(path: "/ok"), to: fileAsParent.appendingPathComponent("child.bin")).value
        }

        // Download overwrite existing file
        let overwriteURL = destRoot.appendingPathComponent("overwrite.bin")
        try Data("old".utf8).write(to: overwriteURL)
        let dlRes = try await client.download(SimpleGetRequest(path: "/ok"), to: overwriteURL).value
        #expect(dlRes.statusCode == 200)

        // Download with cancel() and corrupt resumeData safe fallback
        let dlSlow = client.download(SimpleGetRequest(path: "/slow"), to: destRoot.appendingPathComponent("slow.bin"))
        dlSlow.cancel()
        await #expect(throws: BlazeError.cancelled) {
            _ = try await dlSlow.value
        }

        let dlCorruptResume = client.download(
            SimpleGetRequest(path: "/ok"),
            to: destRoot.appendingPathComponent("resumed-fallback.bin"),
            resumeData: Data("not-valid-resume-plist".utf8)
        )
        let corruptFallbackRes = try await dlCorruptResume.value
        #expect(corruptFallbackRes.statusCode == 200)

        // Real resumable download over loopback server producing valid resumeData and resuming
        let bigPayload = Data(repeating: 0x5A, count: 4096)
        let resumeServer = try LoopbackHTTPServer(body: bigPayload, partialFirstChunkDelay: 0.35)
        defer { resumeServer.stop() }
        let resumeClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: resumeServer.baseURL,
                enableMetricsTracking: false,
                enableInterceptorLogging: false
            ),
            startNetworkMonitor: false
        )
        let dlPart1 = resumeClient.download(
            SimpleGetRequest(path: "/big.bin"),
            to: destRoot.appendingPathComponent("part1.bin")
        )
        try await Task.sleep(for: .milliseconds(80))
        let producedResumeData = await dlPart1.cancelProducingResumeData()
        _ = try? await dlPart1.value
        if let producedResumeData {
            let resumedDest = destRoot.appendingPathComponent("part2.bin")
            let dlPart2 = resumeClient.download(
                SimpleGetRequest(path: "/big.bin"),
                to: resumedDest,
                resumeData: producedResumeData
            )
            let resumedResult = try await dlPart2.value
            #expect((200..<300).contains(resumedResult.statusCode))
            #expect(try Data(contentsOf: resumedDest) == bigPayload)
        } else {
            // Also exercise valid-plist resume branch explicitly if network timing finished early
            let validPlistDict: [String: Any] = ["NSURLSessionDownloadURL": "\(resumeServer.baseURL.absoluteString)/big.bin"]
            let plistData = try PropertyListSerialization.data(fromPropertyList: validPlistDict, format: .binary, options: 0)
            let resumedDest = destRoot.appendingPathComponent("part2-plist.bin")
            let dlPlist = resumeClient.download(
                SimpleGetRequest(path: "/big.bin"),
                to: resumedDest,
                resumeData: plistData
            )
            let plistRes = try? await dlPlist.value
            _ = plistRes
        }

        // streamBytes: chunks with early break (onTermination), 500 error, non-HTTP, pre-cancelled task, and invalid request
        var receivedChunks = 0
        for try await chunk in client.streamBytes(SimpleGetRequest(path: "/chunks")) {
            receivedChunks += chunk.count
            break
        }
        #expect(receivedChunks > 0)

        await #expect(throws: BlazeError.self) {
            for try await _ in client.streamBytes(SimpleGetRequest(path: "/err500")) {}
        }

        await #expect(throws: BlazeError.invalidResponse) {
            for try await _ in client.streamBytes(SimpleGetRequest(path: "/non-http")) {}
        }

        await #expect(throws: BlazeError.self) {
            for try await _ in client.streamBytes(GetWithBodyInvalidRequest()) {}
        }

        let cancelledStreamTask = Task {
            for try await _ in client.streamBytes(SimpleGetRequest(path: "/slow")) {}
        }
        cancelledStreamTask.cancel()
        _ = try? await cancelledStreamTask.value
    }

    // MARK: - API Response Cache

    @Test("BlazeTwoTierResponseCache & BlazeAPIDiskCache cover maxBytes 0, LRU evictions, overwrites, and missing meta")
    func apiResponseCacheFullCoverage() throws {
        let zeroCache = BlazeTwoTierResponseCache(memoryLimitBytes: 0, diskLimitBytes: 0, namespace: "...")
        let sample = BlazeCachedAPIResponse(
            data: Data("12345".utf8),
            statusCode: 200,
            headers: BlazeHeaders(),
            url: nil,
            cachedAt: Date(),
            etag: "W/1",
            lastModified: nil
        )
        zeroCache.store(sample, for: "k1")
        #expect(zeroCache.inMemoryEntryCount == 0)
        #expect(zeroCache.diskEntryCount == 0)
        #expect(zeroCache.entry(for: "k1") == nil)

        let ns = "cache-cov-\(UUID().uuidString)"
        let memCache = BlazeResponseCache(maxBytes: 10)
        memCache.store(sample, for: "a")
        memCache.store(sample, for: "a")
        memCache.store(sample, for: "b")
        memCache.store(sample, for: "c")
        #expect(memCache.currentByteCount <= 10)
        #expect(memCache.entry(for: "a") == nil)
        #expect(memCache.entry(for: "b") != nil)

        let diskCache = BlazeAPIDiskCache(namespace: ns, maxBytes: 500)
        defer { diskCache.clearAll() }
        let bigPayload = Data(repeating: 0x42, count: 180)
        for i in 1...4 {
            let entry = BlazeCachedAPIResponse(
                data: bigPayload,
                statusCode: 200,
                headers: BlazeHeaders(),
                url: nil,
                cachedAt: Date(),
                etag: nil,
                lastModified: nil
            )
            diskCache.store(entry, for: "key-\(i)")
        }
        #expect(diskCache.entryCount >= 1 && diskCache.entryCount < 4)

        let zeroDisk = BlazeAPIDiskCache(namespace: "zero-\(ns)", maxBytes: 0)
        zeroDisk.store(sample, for: "x")
        #expect(zeroDisk.entry(for: "x") == nil)
        zeroDisk.clearAll()
    }

    // MARK: - Retry Policy & Connectivity Waiter

    @Test("BlazeExponentialBackoffPolicy, BlazeNetworkRetryPolicy, and BlazeConnectivityWaiter cover all parsing, wait, timeout, and cancellation branches")
    func retryPolicyAndConnectivityWaiterCoverage() async throws {
        #expect(BlazeExponentialBackoffPolicy.parseRetryAfter("") == nil)
        #expect(BlazeExponentialBackoffPolicy.parseRetryAfter("   ") == nil)
        #expect(BlazeExponentialBackoffPolicy.parseRetryAfter("not-a-date") == nil)
        #expect(BlazeExponentialBackoffPolicy.parseRetryAfter("7.5") == 7.5)

        let refDate = Date(timeIntervalSince1970: 1_445_412_470)
        let rfc1123 = BlazeExponentialBackoffPolicy.parseRetryAfter("Wed, 21 Oct 2015 07:28:00 GMT", relativeTo: refDate)
        #expect(rfc1123 != nil && abs(rfc1123! - 10.0) < 0.01)
        let rfc850 = BlazeExponentialBackoffPolicy.parseRetryAfter("Wednesday, 21-Oct-15 07:28:00 GMT", relativeTo: refDate)
        #expect(rfc850 != nil && abs(rfc850! - 10.0) < 0.01)
        let asctime = BlazeExponentialBackoffPolicy.parseRetryAfter("Wed Oct 21 07:28:00 2015", relativeTo: refDate)
        #expect(asctime != nil && abs(asctime! - 10.0) < 0.01)

        let noHeaderBackoff = BlazeExponentialBackoffPolicy(
            maxRetries: 2,
            baseDelay: 0.5,
            multiplier: 2.0,
            maxDelay: 5.0,
            jitterFactor: 0.0,
            honorRetryAfterHeader: false
        )
        #expect(noHeaderBackoff.delay(forRetryAttempt: 0, retryAfterHeader: "100") == 0.5)
        #expect(noHeaderBackoff.shouldRetry(statusCode: 503, currentAttempt: 0))
        #expect(!noHeaderBackoff.shouldRetry(statusCode: 404, currentAttempt: 0))

        try await BlazeConnectivityWaiter.waitUntilReachable(timeout: 0)
        try await BlazeConnectivityWaiter.waitUntilReachable(timeout: 1.0, startMonitor: true)
        try await BlazeConnectivityWaiter.waitUntilReachable(timeout: 0.03, startMonitor: false)
        let waiterTask = Task {
            try await BlazeConnectivityWaiter.waitUntilReachable(timeout: 2.0, startMonitor: false)
        }
        try await Task.sleep(for: .milliseconds(20))
        waiterTask.cancel()
        await #expect(throws: CancellationError.self) {
            try await waiterTask.value
        }
    }

    // MARK: - Resilience: Circuit Breaker, Rate Limiter, Connectivity Monitor & Executor

    @Test("BlazeCircuitBreaker, BlazeRateLimiter, BlazeConnectivityMonitor, and BlazeResilientExecutor cover all state transitions")
    func resilienceFullCoverage() async throws {
        let breaker = BlazeCircuitBreaker(
            policy: BlazeCircuitBreakerPolicy(failureThreshold: 2, cooldownDuration: 0.06, failureStatusCodes: [500, 503])
        )
        #expect(await breaker.currentState(for: "svc.test") == .closed)

        await breaker.recordFailure(for: "svc.test", statusCode: 404)
        #expect(await breaker.currentState(for: "svc.test") == .closed)

        await breaker.recordFailure(for: "svc.test", statusCode: 500)
        await breaker.recordFailure(for: "svc.test", statusCode: 503)
        #expect(await breaker.currentState(for: "svc.test") == .open)

        await #expect(throws: BlazeError.self) {
            try await breaker.checkAvailability(for: "svc.test")
        }

        try await Task.sleep(for: .milliseconds(80))
        #expect(await breaker.currentState(for: "svc.test") == .halfOpen)

        try await breaker.checkAvailability(for: "svc.test")
        await #expect(throws: BlazeError.self) {
            try await breaker.checkAvailability(for: "svc.test")
        }
        await breaker.recordFailure(for: "svc.test", statusCode: nil)
        #expect(await breaker.currentState(for: "svc.test") == .open)

        await breaker.reset(host: "svc.test")
        #expect(await breaker.currentState(for: "svc.test") == .closed)
        await breaker.recordFailure(for: "other.test", statusCode: 500)
        await breaker.reset(host: nil)

        let limiter = BlazeRateLimiter(
            policy: BlazeRateLimiterPolicy(maxConcurrentRequestsPerHost: 1, maxRequestsPerWindow: 2, windowDuration: 0.1)
        )
        try await limiter.acquire(host: "rl.test")

        let queuedCancelled = Task {
            try await limiter.acquire(host: "rl.test")
        }
        try await Task.sleep(for: .milliseconds(15))
        queuedCancelled.cancel()
        _ = try? await queuedCancelled.value

        let queuedSuccess = Task {
            try await limiter.acquire(host: "rl.test")
            await limiter.release(host: "rl.test")
        }
        try await Task.sleep(for: .milliseconds(15))
        await limiter.release(host: "rl.test")
        try await queuedSuccess.value

        let windowLimiter = BlazeRateLimiter(
            policy: BlazeRateLimiterPolicy(maxConcurrentRequestsPerHost: 4, maxRequestsPerWindow: 1, windowDuration: 0.25)
        )
        try await windowLimiter.acquire(host: "w.test")
        await windowLimiter.release(host: "w.test")
        let windowSleepCancel = Task {
            try await windowLimiter.acquire(host: "w.test")
        }
        try await Task.sleep(for: .milliseconds(25))
        windowSleepCancel.cancel()
        await #expect(throws: BlazeError.cancelled) {
            try await windowSleepCancel.value
        }

        #expect(BlazeConnectivityStatus.mapStatus(isConnected: false, isWiFi: true, isCellular: false, isWiredEthernet: false, isExpensive: false, isConstrained: false).interfaceType == .none)
        #expect(BlazeConnectivityStatus.mapStatus(isConnected: true, isWiFi: true, isCellular: false, isWiredEthernet: false, isExpensive: false, isConstrained: false).interfaceType == .wifi)
        #expect(BlazeConnectivityStatus.mapStatus(isConnected: true, isWiFi: false, isCellular: true, isWiredEthernet: false, isExpensive: true, isConstrained: true).interfaceType == .cellular)
        #expect(BlazeConnectivityStatus.mapStatus(isConnected: true, isWiFi: false, isCellular: false, isWiredEthernet: true, isExpensive: false, isConstrained: false).interfaceType == .wiredEthernet)
        #expect(BlazeConnectivityStatus.mapStatus(isConnected: true, isWiFi: false, isCellular: false, isWiredEthernet: false, isExpensive: false, isConstrained: false).interfaceType == .other)

        let monitor = BlazeConnectivityMonitor(startImmediately: false)
        monitor.start()
        monitor.start()
        let stream1 = monitor.updates()
        let collectedLock = BlazeLock<[BlazeConnectivityStatus]>([])
        let consumer = Task {
            for await status in stream1 {
                collectedLock.withLock { $0.append(status) }
            }
        }
        try await Task.sleep(for: .milliseconds(25))
        let wifiStatus = BlazeConnectivityStatus(isConnected: true, interfaceType: .wifi, isExpensive: false, isConstrained: false)
        monitor.applyStatus(wifiStatus)
        monitor.applyStatus(wifiStatus)
        try await Task.sleep(for: .milliseconds(25))
        monitor.stop()
        monitor.start()
        await consumer.value
        #expect(collectedLock.value.contains(wifiStatus))

        var afterStopCount = 0
        for await _ in monitor.updates() {
            afterStopCount += 1
        }
        #expect(afterStopCount == 1)

        // Auth refresh failure path resets refreshTask cleanly
        let coordinator = BlazeAuthRefreshCoordinator()
        await #expect(throws: BlazeError.self) {
            try await coordinator.refreshIfNeeded(using: FailingAuthRefreshHandler())
        }

        let host = "exec-cov-\(UUID().uuidString).test"
        FlexibleMockURLProtocol.register(host: host) { _ in
            .http(statusCode: 200, headers: [:], body: Data("{\"ok\":true}".utf8))
        }
        defer { FlexibleMockURLProtocol.unregister(host: host) }

        let badAdapterClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                protocolClasses: [FlexibleMockURLProtocol.self],
                requestAdapters: [ThrowingAdapter()]
            ),
            startNetworkMonitor: false
        )
        await #expect(throws: BlazeError.self) {
            _ = try await badAdapterClient.request(SimpleGetRequest(path: "/x"))
        }

        let attemptCount = BlazeLock(0)
        let offlineHost = "offline-\(UUID().uuidString).test"
        FlexibleMockURLProtocol.register(host: offlineHost) { _ in
            let n = attemptCount.withLock { c -> Int in c += 1; return c }
            if n == 1 {
                return .fail(.notConnectedToInternet)
            }
            return .http(statusCode: 200, headers: [:], body: Data("{\"ok\":true}".utf8))
        }
        defer { FlexibleMockURLProtocol.unregister(host: offlineHost) }

        let offlineClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(offlineHost)")!,
                enableNetworkAutoRetry: true,
                networkRetryPolicy: BlazeNetworkRetryPolicy(
                    maxRetries: 2,
                    delay: 0.01,
                    waitForConnectivityBeforeRetry: true,
                    connectivityWaitTimeout: 0.2
                ),
                circuitBreakerPolicy: .default,
                protocolClasses: [FlexibleMockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        let recovered = try await offlineClient.request(SimpleGetRequest(path: "/recover"))
        #expect(recovered.ok == true)
    }

    // MARK: - Memory Pressure, Logging, Metrics, Debouncer & User-Agent

    @Test("BlazeMemoryPressureMonitor, BlazeInterceptor, BlazeMetrics, BlazeDebouncer, and BlazeUserAgentProvider cover all branches")
    func utilitiesFullCoverage() async throws {
        let disabledMonitor = BlazeMemoryPressureMonitor(enabled: false) { _ in }
        disabledMonitor.trigger(.manual)

        let reasons = BlazeLock<[BlazeMemoryPurgeReason]>([])
        let enabledMonitor = BlazeMemoryPressureMonitor(enabled: true) { reason in
            reasons.withLock { $0.append(reason) }
        }
        enabledMonitor.trigger(.systemMemoryPressure)
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        try await Task.sleep(for: .milliseconds(30))
        #expect(reasons.value.contains(.systemMemoryPressure))
        #expect(reasons.value.contains(.uiApplicationMemoryWarning))

        let osLog = BlazeOSLogOutput()
        let reqID = UUID()
        let ctx = BlazeInterceptorRequestContext(
            requestID: reqID,
            method: .get,
            url: URL(string: "https://log.test/items?token=secret#frag")!,
            headers: ["X-Test": "1"],
            attempt: 0
        )
        let metric = BlazeAPIMetric(
            requestID: reqID,
            method: .get,
            host: "log.test",
            path: "/items",
            statusCode: 200,
            outcome: .success,
            initTimeMs: 1,
            networkTimeMs: 2,
            parsingTimeMs: 3,
            renderingTimeMs: 4,
            retryCount: 1,
            transport: BlazeTransportMetrics(networkProtocolName: "h3", dnsLookupMs: 1, tcpConnectMs: 1, tlsHandshakeMs: 1, ttfbMs: 1, wireBytesReceived: 10, decodedBytesReceived: 20, redirectCount: 0)
        )
        let successEntry = BlazeNetworkLogEntry(context: ctx, status: .success, httpStatusCode: 200, errorType: nil, metric: metric)
        let failEntry = BlazeNetworkLogEntry(context: ctx, status: .failure, httpStatusCode: 500, errorType: .backend, metric: nil)
        await osLog.write(successEntry)
        await osLog.write(failEntry)
        #expect(successEntry.formattedMessage.contains("render=4.00ms"))
        #expect(successEntry.formattedMessage.contains("proto=h3"))
        #expect(metric.totalTimeMs == 10)
        #expect(metric.id == reqID)

        let disabledLogger = BlazeNetworkLogger(isEnabled: false, outputs: [])
        await disabledLogger.willSend(context: ctx)
        await disabledLogger.didComplete(entry: successEntry)

        let disabledTracker = BlazeMetricTracker(isEnabled: false)
        await disabledTracker.record(metric)
        #expect(await disabledTracker.recordRenderingTime(requestID: reqID, durationMs: 5) == nil)

        let smallTracker = BlazeMetricTracker(isEnabled: true, maxStoredMetrics: 2)
        let stream = await smallTracker.metricsStream()
        let streamTask = Task {
            for await _ in stream {
                break
            }
        }
        await smallTracker.record(metric)
        await streamTask.value
        for _ in 0..<3 {
            await smallTracker.record(
                BlazeAPIMetric(requestID: UUID(), method: .get, host: "h", path: "/p", statusCode: 200, outcome: .success, initTimeMs: 0, networkTimeMs: 1, parsingTimeMs: 0, retryCount: 0)
            )
        }
        #expect((await smallTracker.allMetrics()).count == 2)
        #expect(await smallTracker.recordRenderingTime(requestID: UUID(), durationMs: 1) == nil)
        _ = await smallTracker.measureRender(requestID: UUID()) { 1 }

        let debouncer = BlazeDebouncer()
        let failingDebounced = Task {
            try await debouncer.debounce(key: "k-fail", duration: .milliseconds(5)) {
                throw URLError(.timedOut)
            }
        }
        await #expect(throws: BlazeError.self) {
            _ = try await failingDebounced.value
        }

        let cancelByKeyTask = Task {
            try await debouncer.debounce(key: "k-cancel", duration: .seconds(5)) { 1 }
        }
        try await Task.sleep(for: .milliseconds(15))
        await debouncer.cancel(key: "k-cancel")
        await #expect(throws: BlazeError.cancelled) {
            _ = try await cancelByKeyTask.value
        }

        let cancelAllTask = Task {
            try await debouncer.debounce(key: "k-all", duration: .seconds(5)) { 1 }
        }
        try await Task.sleep(for: .milliseconds(15))
        await debouncer.cancelAll()
        await #expect(throws: BlazeError.cancelled) {
            _ = try await cancelAllTask.value
        }

        let ua = BlazeUserAgentProvider(
            configuration: BlazeUserAgentConfiguration(networkTypeOverride: nil),
            startMonitoring: false
        )
        ua.addToken(key: "  ", value: "ignored")
        ua.addToken(key: "Tier", value: "Pro")
        ua.addCustomSuffix("   ")
        ua.addCustomSuffix("Scale/3.0")
        ua.updateConfiguration { $0.networkTypeOverride = "WiFi" }
        #expect(ua.networkType == "WiFi")
        #expect(ua.userAgentString().contains("Tier/Pro"))
        #expect(ua.userAgentString().contains("Scale/3.0"))
        #expect(!BlazeUserAgentProvider.osBuildVersion().isEmpty)

        #expect(BlazeUserAgentProvider.resolveNetworkType(isSatisfied: false, isWiFi: true, isWiredEthernet: false, isCellular: false) == "Offline")
        #expect(BlazeUserAgentProvider.resolveNetworkType(isSatisfied: true, isWiFi: true, isWiredEthernet: false, isCellular: false) == "WiFi")
        #expect(BlazeUserAgentProvider.resolveNetworkType(isSatisfied: true, isWiFi: false, isWiredEthernet: true, isCellular: false) == "Ethernet")
        _ = BlazeUserAgentProvider.resolveNetworkType(isSatisfied: true, isWiFi: false, isWiredEthernet: false, isCellular: true)
        #expect(BlazeUserAgentProvider.resolveNetworkType(isSatisfied: true, isWiFi: false, isWiredEthernet: false, isCellular: false) == "4G")
        #expect(BlazeUserAgentProvider.resolveCellularGeneration(radioTechnology: nil) == "4G")
        #if canImport(CoreTelephony) && !targetEnvironment(macCatalyst)
        #expect(BlazeUserAgentProvider.resolveCellularGeneration(radioTechnology: CTRadioAccessTechnologyNR) == "5G")
        #expect(BlazeUserAgentProvider.resolveCellularGeneration(radioTechnology: CTRadioAccessTechnologyLTE) == "4G")
        #expect(BlazeUserAgentProvider.resolveCellularGeneration(radioTechnology: CTRadioAccessTechnologyWCDMA) == "3G")
        #expect(BlazeUserAgentProvider.resolveCellularGeneration(radioTechnology: CTRadioAccessTechnologyGPRS) == "2G")
        #expect(BlazeUserAgentProvider.resolveCellularGeneration(radioTechnology: "UnknownRadio") == "4G")
        #endif
    }

    // MARK: - Final Edge Cases Across Lock, Debouncer, Executor, Client & Transfers

    @Test("Final edge cases across BlazeLock, BlazeDebouncer, BlazeMetrics, BlazeResilience, BlazeResilientExecutor, BlazeClient, Transfers, and Transport")
    func finalEdgeAndDataRaceCoverage() async throws {
        // 1. BlazeTaskHolder: cancel BEFORE register hits `if shouldCancel { task.cancel() }`
        let rawSession = URLSession(configuration: .ephemeral)
        defer { rawSession.invalidateAndCancel() }
        let rawDataTask = rawSession.dataTask(with: URL(string: "https://example.test/task")!)
        let holder = BlazeTaskHolder<URLSessionDataTask>()
        holder.cancel()
        holder.register(rawDataTask)

        // 2. BlazeAPIMetric with nil renderingTimeMs hits `?? 0`
        let noRenderMetric = BlazeAPIMetric(
            requestID: UUID(),
            method: .get,
            host: "h",
            path: "/p",
            statusCode: 200,
            outcome: .success,
            initTimeMs: 1,
            networkTimeMs: 2,
            parsingTimeMs: 3,
            renderingTimeMs: nil,
            retryCount: 0
        )
        #expect(noRenderMetric.totalTimeMs == 6)

        // 3. BlazeCancelToken cancel before attach + double cancel + BlazeRequestRegistry.activeCount
        let token = BlazeCancelToken()
        token.cancel()
        token.cancel()
        let tokenCallbackFired = BlazeLock(false)
        token.attach { tokenCallbackFired.setValue(true) }
        #expect(tokenCallbackFired.value == true)
        let registry = BlazeRequestRegistry()
        registry.register(id: UUID(), key: nil) {}
        #expect(registry.activeCount == 1)

        // 4. BlazeDebouncer external caller cancel during sleep + cancel during execution
        let debouncer = BlazeDebouncer()
        let extSleepCancel = Task {
            try await debouncer.debounce(key: "ext-sleep", duration: .seconds(5)) { 1 }
        }
        try await Task.sleep(for: .milliseconds(15))
        extSleepCancel.cancel()
        await #expect(throws: BlazeError.cancelled) {
            _ = try await extSleepCancel.value
        }

        let extExecCancel = Task {
            try await debouncer.debounce(key: "ext-exec", duration: .milliseconds(5)) {
                try await Task.sleep(for: .seconds(5))
                return 1
            }
        }
        try await Task.sleep(for: .milliseconds(35))
        extExecCancel.cancel()
        await #expect(throws: BlazeError.cancelled) {
            _ = try await extExecCancel.value
        }

        // 5. BlazeConnectivityMonitor.currentStatus
        let connMonitor = BlazeConnectivityMonitor(startImmediately: false)
        #expect(connMonitor.currentStatus == .unknown)

        // 6. BlazeClient default userAgentConfiguration creation (without custom userAgentProvider) + real POST & 64KB file upload over LoopbackHTTPServer
        let loopbackServer = try LoopbackHTTPServer(body: Data("{\"ok\":true}".utf8))
        defer { loopbackServer.stop() }
        let uaAutoClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: loopbackServer.baseURL,
                enableMetricsTracking: false,
                enableInterceptorLogging: false,
                enableGlobalUserAgent: true,
                userAgentConfiguration: BlazeUserAgentConfiguration(appName: "AutoUA", networkTypeOverride: "WiFi")
            ),
            startNetworkMonitor: false
        )
        #expect(uaAutoClient.userAgentProvider != nil)

        // Real POST body sends didSendBodyData + enqueue early progress stream termination
        let payloadData = Data(repeating: 0x41, count: 65536)
        let postHandle = uaAutoClient.enqueue(
            PostCompressedRequest(path: "/post-progress", body: .data(payloadData), contentType: .octetStream, compressBody: false)
        )
        let postProgressTask = Task {
            for await _ in postHandle.progress {
                break
            }
        }
        let postResp = try await postHandle.value
        #expect(postResp.value.ok == true)
        await postProgressTask.value

        let tempUploadFile = FileManager.default.temporaryDirectory.appendingPathComponent("blaze-real-up-\(UUID().uuidString).bin")
        try payloadData.write(to: tempUploadFile)
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }
        let uploadHandle = uaAutoClient.upload(
            PostCompressedRequest(path: "/upload-progress", body: .fileURL(tempUploadFile), contentType: .octetStream)
        )
        let uploadProgressCount = BlazeLock(0)
        let uploadProgressTask = Task {
            for await prog in uploadHandle.progress {
                uploadProgressCount.withLock { $0 += 1 }
                if prog.bytesTransferred > 0 { break }
            }
        }
        let uploadResp = try await uploadHandle.value
        #expect(uploadResp.value.ok == true)
        await uploadProgressTask.value

        // 7. RateLimiter release on throw + CircuitBreaker recordSuccess on 304 + 304 without cached response + retry sleep cancel + streamBytes error/EOF/adapt-cancel
        let resHost = "res-edge-\(UUID().uuidString).test"
        FlexibleMockURLProtocol.register(host: resHost) { req in
            let path = req.url?.path ?? ""
            if path == "/fail-timeout" {
                return .fail(.timedOut)
            }
            if path == "/retry503" {
                return .http(statusCode: 503, headers: [:], body: Data())
            }
            if path == "/unrequested304" {
                return .http(statusCode: 304, headers: [:], body: Data())
            }
            if path == "/slow-upload" {
                return .http(statusCode: 200, headers: [:], body: Data("{\"ok\":true}".utf8), delay: 0.4)
            }
            if path == "/etag304" {
                if req.value(forHTTPHeaderField: "If-None-Match") == "\"v1\"" {
                    return .http(statusCode: 304, headers: ["ETag": "\"v1\""], body: Data())
                }
                return .http(statusCode: 200, headers: ["Content-Type": "application/json", "ETag": "\"v1\""], body: Data("{\"ok\":true}".utf8))
            }
            if path == "/eof-chunks" {
                return .http(statusCode: 200, headers: [:], body: Data(), chunks: [Data("one".utf8), Data("two".utf8)])
            }
            return .http(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data("{\"ok\":true}".utf8))
        }
        defer { FlexibleMockURLProtocol.unregister(host: resHost) }

        let edgeClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(resHost)")!,
                enableExponentialBackoffRetry: true,
                exponentialBackoffPolicy: BlazeExponentialBackoffPolicy(maxRetries: 2, baseDelay: 0.5, jitterFactor: 0),
                responseCacheMemoryLimitBytes: 1024 * 64,
                responseCacheNamespace: "edge-cov-\(UUID().uuidString)",
                circuitBreakerPolicy: .default,
                rateLimiterPolicy: BlazeRateLimiterPolicy(maxConcurrentRequestsPerHost: 2),
                protocolClasses: [FlexibleMockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        defer { edgeClient.clearAllCaches() }

        // Rate limiter release in catch branch
        await #expect(throws: BlazeError.self) {
            _ = try await edgeClient.request(SimpleGetRequest(path: "/fail-timeout"))
        }

        // Server returns 304 without cachedForRevalidation -> backendFailure(statusCode: 304)
        do {
            _ = try await edgeClient.request(SimpleGetRequest(path: "/unrequested304", cachePolicy: .networkOnly))
            Issue.record("Expected 304 backendFailure error")
        } catch let error as BlazeError {
            if case .backendFailure(let statusCode, _, _) = error {
                #expect(statusCode == 304)
            } else {
                Issue.record("Expected backendFailure(304), got \(error)")
            }
        }

        // Cancel during backoff retry sleep -> hits CancellationError -> BlazeError.classify (BlazeClient.swift:556)
        let retryCancelTask = Task {
            try await edgeClient.request(SimpleGetRequest(path: "/retry503"))
        }
        try await Task.sleep(for: .milliseconds(35))
        retryCancelTask.cancel()
        await #expect(throws: BlazeError.cancelled) {
            _ = try await retryCancelTask.value
        }

        // Circuit breaker recordSuccess in 304 ETag branch
        let etagReq = SimpleGetRequest(path: "/etag304", cachePolicy: .revalidateETag)
        _ = try await edgeClient.send(etagReq)
        let etag304 = try await edgeClient.send(etagReq)
        #expect(etag304.value.ok == true)

        // Upload & Download cancelled via client.cancelRequests(withKey:)
        struct EdgeUploadReq: BlazeRequest {
            typealias Response = SimplePayload
            let method: BlazeHTTPMethod = .post
            let path: String
            var cancellationKey: String? = nil
            let body: BlazeRequestBody? = .data(Data("hi".utf8))
        }
        let keyedUpload = edgeClient.upload(EdgeUploadReq(path: "/slow-upload", cancellationKey: "up-key"))
        await edgeClient.cancelRequests(withKey: "up-key")
        await #expect(throws: BlazeError.cancelled) {
            _ = try await keyedUpload.value
        }

        let edgeDest = FileManager.default.temporaryDirectory.appendingPathComponent("edge-dl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: edgeDest, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: edgeDest) }

        let keyedDL = edgeClient.download(
            SimpleGetRequest(path: "/slow-upload", cancellationKey: "dl-key"),
            to: edgeDest.appendingPathComponent("keyed.bin")
        )
        await edgeClient.cancelRequests(withKey: "dl-key")
        await #expect(throws: BlazeError.cancelled) {
            _ = try await keyedDL.value
        }

        // Upload transport error & mid-flight cancellation in executeUploadTask + isCancelled check
        await #expect(throws: BlazeError.self) {
            _ = try await edgeClient.upload(EdgeUploadReq(path: "/fail-timeout")).value
        }
        let slowUpHandle = edgeClient.upload(EdgeUploadReq(path: "/slow-upload"))
        try await Task.sleep(for: .milliseconds(30))
        slowUpHandle.cancel()
        await #expect(throws: BlazeError.cancelled) {
            _ = try await slowUpHandle.value
        }

        // Download handle.isCancelled + valid/invalid resumeData plist variants
        let dlHandle = edgeClient.download(SimpleGetRequest(path: "/slow-upload"), to: edgeDest.appendingPathComponent("a.bin"))
        dlHandle.cancel()
        #expect(dlHandle.isCancelled == true)
        _ = try? await dlHandle.value

        // Plist missing resume keys -> isValidResumeData returns false and falls back cleanly
        let unrelatedPlist: [String: Any] = ["Unrelated": "Value"]
        let missingKeysPlist = try PropertyListSerialization.data(
            fromPropertyList: unrelatedPlist,
            format: .binary,
            options: 0
        )
        let missingHandle = edgeClient.download(
            SimpleGetRequest(path: "/ok"),
            to: edgeDest.appendingPathComponent("b.bin"),
            resumeData: missingKeysPlist
        )
        let missingKeysRes = try await missingHandle.value
        #expect(missingKeysRes.statusCode == 200)

        // Plist with NSURLSessionResumeCurrentRequest (archived URLRequest)
        let urlReqObj = URLRequest(url: URL(string: "https://\(resHost)/ok")!) as NSURLRequest
        let archivedReq = try NSKeyedArchiver.archivedData(
            withRootObject: urlReqObj,
            requiringSecureCoding: true
        )
        let reqPlistDict: [String: Any] = ["NSURLSessionResumeCurrentRequest": archivedReq]
        let reqPlist = try PropertyListSerialization.data(
            fromPropertyList: reqPlistDict,
            format: .binary,
            options: 0
        )
        let reqPlistHandle = edgeClient.download(
            SimpleGetRequest(path: "/ok"),
            to: edgeDest.appendingPathComponent("c.bin"),
            resumeData: reqPlist
        )
        _ = try? await reqPlistHandle.value

        // streamBytes with transport error (.fail(.timedOut) -> didCompleteWithError)
        await #expect(throws: BlazeError.self) {
            for try await _ in edgeClient.streamBytes(SimpleGetRequest(path: "/fail-timeout")) {}
        }

        // Full streamBytes to natural EOF (BlazeSessionTransport stream finish(nil))
        var eofBytes = Data()
        for try await chunk in edgeClient.streamBytes(SimpleGetRequest(path: "/eof-chunks")) {
            eofBytes.append(chunk)
        }
        #expect(String(data: eofBytes, encoding: .utf8) == "onetwo")

        // streamBytes cancelled while inside SlowAdapter -> post-adapt cancellation branch
        let slowAdaptClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(resHost)")!,
                protocolClasses: [FlexibleMockURLProtocol.self],
                requestAdapters: [SlowAdapter(delay: .milliseconds(80))]
            ),
            startNetworkMonitor: false
        )
        let streamAdaptCancelTask = Task {
            for try await _ in slowAdaptClient.streamBytes(SimpleGetRequest(path: "/eof-chunks")) {}
        }
        try await Task.sleep(for: .milliseconds(20))
        streamAdaptCancelTask.cancel()
        _ = try? await streamAdaptCancelTask.value

        // streamBytes with ThrowingAdapter
        let badAdaptStreamClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(resHost)")!,
                protocolClasses: [FlexibleMockURLProtocol.self],
                requestAdapters: [ThrowingAdapter()]
            ),
            startNetworkMonitor: false
        )
        await #expect(throws: BlazeError.self) {
            for try await _ in badAdaptStreamClient.streamBytes(SimpleGetRequest(path: "/eof-chunks")) {}
        }
    }
}

private actor CapturingLogOutput: BlazeLogOutput {
    private(set) var entries: [BlazeNetworkLogEntry] = []
    func write(_ entry: BlazeNetworkLogEntry) async {
        entries.append(entry)
    }
}
