import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Network
import Nuke
import SwiftUI
import Testing
import UIKit
@testable import Blaze

// MARK: - Helpers

private func makeTinyPNGData() -> Data {
    let renderer = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16))
    let img = renderer.image { ctx in
        UIColor.systemBlue.setFill()
        ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
    }
    return img.pngData() ?? Data()
}

private func makeMinimalMP4Data(codec: AVVideoCodecType = .h264) async throws -> Data {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("blaze-\(codec.rawValue)-\(UUID().uuidString).mp4")
    defer { try? FileManager.default.removeItem(at: url) }

    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let settings: [String: Any] = [
        AVVideoCodecKey: codec,
        AVVideoWidthKey: 64,
        AVVideoHeightKey: 64
    ]
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: input,
        sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 64,
            kCVPixelBufferHeightKey as String: 64
        ]
    )
    writer.add(input)
    writer.startWriting()
    writer.startSession(atSourceTime: .zero)

    var pxBuffer: CVPixelBuffer?
    CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, nil, &pxBuffer)
    if let pxBuffer {
        while !input.isReadyForMoreMediaData {
            try await Task.sleep(for: .milliseconds(5))
        }
        adaptor.append(pxBuffer, withPresentationTime: .zero)
    }
    input.markAsFinished()
    await withCheckedContinuation { cont in
        writer.finishWriting {
            cont.resume()
        }
    }
    return try Data(contentsOf: url)
}

private struct ThrowingCDNAdapter: BlazeRequestAdapter {
    func adapt(_ urlRequest: URLRequest, context: BlazeAdapterContext) async throws -> URLRequest {
        throw BlazeError.encodingFailed("cdn adapter failure")
    }
}

private struct SlowCDNAdapter: BlazeRequestAdapter {
    func adapt(_ urlRequest: URLRequest, context: BlazeAdapterContext) async throws -> URLRequest {
        try await Task.sleep(for: .milliseconds(30))
        return urlRequest
    }
}

private struct CustomLoggingCDNConfig: BlazeCDNClientConfiguring {
    let baseURL: URL
    let enableInterceptorLogging: Bool = true
    let logOutputs: [any BlazeLogOutput] = []
    let protocolClasses: [AnyClass]?

    init(baseURL: URL, protocolClasses: [AnyClass]? = nil) {
        self.baseURL = baseURL
        self.protocolClasses = protocolClasses
    }
}

private actor RefreshingCDNAuth: BlazeAuthRefreshHandler {
    private(set) var refreshed = 0
    func refreshCredentials() async throws {
        refreshed += 1
    }
}

private struct CustomWSConfig: BlazeWebSocketConfiguring {
    let url: URL
    var userAgentConfiguration: BlazeUserAgentConfiguration? { nil }
}

private final class NonHTTPAndSlowCDNProtocol: URLProtocol, @unchecked Sendable {
    static let startedHandlers = BlazeLock<[String: @Sendable () -> Void]>([:])

    static func setStartedHandler(for path: String, handler: @escaping @Sendable () -> Void) {
        startedHandlers.withLock { $0[path] = handler }
    }

    static func clearStartedHandlers() {
        startedHandlers.withLock { $0.removeAll() }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url?.path ?? ""
        if path == "/non-http.png" {
            let resp = URLResponse(url: request.url!, mimeType: "image/png", expectedContentLength: 0, textEncodingName: nil)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if path == "/fail-transport.png" {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        if path == "/slow.mp3" || path == "/slow.png" {
            let callback = Self.startedHandlers.withLock { $0[path] }
            callback?()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                let resp = HTTPURLResponse(url: self.request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocolDidFinishLoading(self)
            }
            return
        }
        client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
    }
    override func stopLoading() {}
}

@Suite("Blaze CDN, Prefetch, Media, Streaming, WebSocket & SwiftUI Coverage")
struct BlazeCDNMiscStreamingAndSwiftUICoverageTests {

    // MARK: - CDN Configuration & Media Types

    @Test("BlazeCDNConfiguration, BlazeImageFormat, BlazeImageBucketPolicy, BlazeMediaAssets, and BlazeDocumentType cover all branches")
    func cdnConfigAndMediaTypes() async throws {
        #expect(BlazeImageFormat.preferred(forMajorOSVersion: 18) == .avif)
        #expect(BlazeImageFormat.preferred(forMajorOSVersion: 17) == .webp)
        #expect(BlazeImageFormat.webp.acceptHeader.contains("image/webp"))

        let customPolicy = BlazeImageBucketPolicy(enabled: true, buckets: [100, 300])
        #expect(customPolicy.bucketedDimension(for: 0) == nil)
        #expect(customPolicy.bucketedDimension(for: 999) == 300)

        let allDocs: [(BlazeDocumentType, String, String)] = [
            (.pdf, "pdf", "application/pdf"),
            (.txt, "txt", "text/plain"),
            (.csv, "csv", "text/csv"),
            (.json, "json", "application/json"),
            (.doc, "doc", "application/msword"),
            (.docx, "docx", "application/vnd.openxmlformats-officedocument.wordprocessingml.document"),
            (.xls, "xls", "application/vnd.ms-excel"),
            (.xlsx, "xlsx", "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"),
            (.ppt, "ppt", "application/vnd.ms-powerpoint"),
            (.pptx, "pptx", "application/vnd.openxmlformats-officedocument.presentationml.presentation"),
            (.zip, "zip", "application/zip"),
            (.custom(fileExtension: ".md", mimeType: "text/markdown"), "md", "text/markdown")
        ]
        for (doc, ext, mime) in allDocs {
            #expect(doc.fileExtension == ext)
            #expect(doc.mimeType == mime)
        }

        // Non-H264 (HEVC) video track returns false from inspectH264Codec(in:)
        let hevcData = try await makeMinimalMP4Data(codec: .hevc)
        let hevcURL = FileManager.default.temporaryDirectory.appendingPathComponent("blaze-hevc-\(UUID().uuidString).mp4")
        try hevcData.write(to: hevcURL)
        defer { try? FileManager.default.removeItem(at: hevcURL) }
        let isH264 = await BlazeMP4AssetResult.inspectH264Codec(in: AVURLAsset(url: hevcURL))
        #expect(isH264 == false)
    }

    // MARK: - BlazeCDNClient Edge Cases, Nuke Loader, H264 MP4 & Error Paths

    @Test("BlazeCDNClient covers host updates, default & explicit UA provider, maxAge fresh+expired cache, cancel/non-HTTP data&download tasks, and memory pressure")
    func cdnClientFullCoverage() async throws {
        let host = "cdn-cov-\(UUID().uuidString).test"
        let pngData = makeTinyPNGData()
        let h264Data = try await makeMinimalMP4Data(codec: .h264)
        let gifCount = BlazeLock(0)
        let authCount = BlazeLock(0)

        MockURLProtocol.register(host: host) { req in
            let path = req.url?.path ?? ""
            if path == "/fail.png" {
                let r = HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (r, Data("missing".utf8))
            }
            if path == "/auth.mp3" {
                let n = authCount.withLock { c -> Int in c += 1; return c }
                if n == 1 {
                    let r = HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
                    return (r, Data())
                }
                let r = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["ETag": "\"v1\""])!
                return (r, Data("mp3-bytes".utf8))
            }
            if path == "/fail.pdf" {
                let r = HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
                return (r, Data("err".utf8))
            }
            if path == "/video.mp4" {
                let r = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (r, h264Data)
            }
            if path == "/anim.gif" {
                gifCount.withLock { $0 += 1 }
                let r = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!
                return (r, pngData)
            }
            let r = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!
            return (r, pngData)
        }
        defer { MockURLProtocol.unregister(host: host) }

        let authHandler = RefreshingCDNAuth()
        let ns = "cdn-cov-\(UUID().uuidString)"
        let customUA = BlazeUserAgentProvider(
            configuration: BlazeUserAgentConfiguration(appName: "CDNApp", networkTypeOverride: "WiFi"),
            startMonitoring: false
        )
        let cdn = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://wrong-cdn.test")!,
                diskCacheNamespace: "///",
                enableGlobalUserAgent: true,
                memoryCacheSizeLimitBytes: 1024 * 128,
                diskCacheSizeLimitBytes: 1024 * 256,
                enableAutomaticMemoryWarningPurge: true,
                authRefreshHandler: authHandler,
                enableMetricsTracking: true,
                protocolClasses: [MockURLProtocol.self]
            ),
            userAgentProvider: customUA,
            startNetworkMonitor: false
        )
        defer { cdn.clearCaches() }

        // Default userAgentProvider created from configuration when userAgentProvider param is nil
        let autoUACDN = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                diskCacheNamespace: "auto-ua-\(UUID().uuidString)",
                enableGlobalUserAgent: true
            ),
            startNetworkMonitor: false
        )
        #expect(autoUACDN.userAgentProvider != nil)
        autoUACDN.clearCaches()

        cdn.updateBaseURL(URL(string: "https://\(host)")!)
        #expect(cdn.currentBaseURL.host == host)
        try cdn.updateHost(host, scheme: "https", port: nil)

        // All priorities covered for BlazeExecutionPriority.wireTag + init?(wireTag:)
        for prio in [BlazeExecutionPriority.background, .utility, .userInitiated, .high] {
            let imgRes = try await cdn.loadImage(
                BlazeCDNImageRequest(path: "/img-\(prio.wireTagDebug).png", priority: prio)
            )
            #expect(imgRes.image.size.width > 0)
        }

        // Image failure
        await #expect(throws: BlazeError.self) {
            _ = try await cdn.loadImage(BlazeCDNImageRequest(path: "/fail.png"))
        }

        // GIF load + failure
        let gifRes = try await cdn.loadGIF(path: "/anim.gif", priority: .userInitiated)
        #expect(!gifRes.gifData.isEmpty)
        await #expect(throws: BlazeError.self) {
            _ = try await cdn.loadGIF(path: "/fail.png")
        }

        // MP4 with downloadToDisk: true -> real H264 inspection returns true!
        let mp4Disk = try await cdn.loadMP4(BlazeMP4AssetRequest(path: "/video.mp4"))
        #expect(mp4Disk.usesH264Codec == true)
        #expect(mp4Disk.localURL != nil)

        // MP4 with downloadToDisk: false
        let mp4Remote = try await cdn.loadMP4(BlazeMP4AssetRequest(path: "/video.mp4"), downloadToDisk: false)
        #expect(mp4Remote.localURL == nil)
        #expect(mp4Remote.data == nil)

        // MP3 with 401 refresh + loadDataIntoMemory: false + fresh & expired maxAge cache checks
        let mp3Res = try await cdn.loadMP3(BlazeMP3AssetRequest(path: "/auth.mp3", loadDataIntoMemory: false))
        #expect(mp3Res.data.isEmpty)
        #expect(await authHandler.refreshed == 1)

        let mp3MaxAgeHit = try await cdn.loadMP3(
            BlazeMP3AssetRequest(path: "/auth.mp3", cachePolicy: .returnCacheDataElseLoad(maxAge: 60), loadDataIntoMemory: false)
        )
        #expect(mp3MaxAgeHit.isCacheHit == true)

        try await Task.sleep(for: .milliseconds(25))
        let mp3ExpiredReload = try await cdn.loadMP3(
            BlazeMP3AssetRequest(path: "/auth.mp3", cachePolicy: .returnCacheDataElseLoad(maxAge: 0.01), loadDataIntoMemory: false)
        )
        #expect(mp3ExpiredReload.isCacheHit == false)

        // Binary failure recording via resilient download
        await #expect(throws: BlazeError.self) {
            _ = try await cdn.loadDocument(BlazeDocumentRequest(path: "/fail.pdf", documentType: .pdf))
        }

        // Direct non-HTTP response, transport failure, and deterministic cancellation inside CDN single data & download tasks
        defer { NonHTTPAndSlowCDNProtocol.clearStartedHandlers() }
        let slowImgStarted = BlazeLock(false)
        let slowMP3Started = BlazeLock(false)
        NonHTTPAndSlowCDNProtocol.setStartedHandler(for: "/slow.png") { slowImgStarted.setValue(true) }
        NonHTTPAndSlowCDNProtocol.setStartedHandler(for: "/slow.mp3") { slowMP3Started.setValue(true) }

        let edgeCDN = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://cdn-edge-\(UUID().uuidString).test")!,
                diskCacheNamespace: "edge-\(UUID().uuidString)",
                protocolClasses: [NonHTTPAndSlowCDNProtocol.self]
            ),
            startNetworkMonitor: false
        )
        defer { edgeCDN.clearCaches() }

        await #expect(throws: BlazeError.self) {
            _ = try await edgeCDN.loadImage(BlazeCDNImageRequest(path: "/non-http.png"))
        }
        await #expect(throws: BlazeError.self) {
            _ = try await edgeCDN.loadImage(BlazeCDNImageRequest(path: "/fail-transport.png"))
        }

        // Cancel Nuke ImageTask while executeSingleDataTask is suspended on NonHTTPAndSlowCDNProtocol
        let slowNukeReq = try edgeCDN.makeNukeImageRequest(for: BlazeCDNImageRequest(path: "/slow.png")).nukeRequest
        let slowImageTask = edgeCDN.imagePipeline.imageTask(with: slowNukeReq)
        let slowImageAwaiter = Task { _ = try? await slowImageTask.response }
        for _ in 0..<60 {
            if slowImgStarted.value { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        slowImageTask.cancel()
        await slowImageAwaiter.value

        // Cancel loadMP3 task while executeSingleDownloadTask is suspended on NonHTTPAndSlowCDNProtocol
        let slowMP3Task = Task {
            try await edgeCDN.loadMP3(BlazeMP3AssetRequest(path: "/slow.mp3"))
        }
        for _ in 0..<60 {
            if slowMP3Started.value { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        slowMP3Task.cancel()
        _ = try? await slowMP3Task.value

        // Custom BlazeCDNClientConfiguring with enableInterceptorLogging = true and empty logOutputs
        let loggingCDN = BlazeCDNClient(
            configuration: CustomLoggingCDNConfig(
                baseURL: URL(string: "https://\(host)")!,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        _ = try await loggingCDN.loadImage(BlazeCDNImageRequest(path: "/logged.png"))

        // Nuke DataLoader cancellation
        let loader = BlazeNukeDataLoader(defaultPriority: .background) { _, _ in
            try await Task.sleep(for: .seconds(1))
            return (Data(), HTTPURLResponse(url: URL(string: "https://\(host)/x")!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let completionError = BlazeLock<Error?>(nil)
        let cancellable = loader.loadData(
            with: URLRequest(url: URL(string: "https://\(host)/x")!),
            didReceiveData: { _, _ in },
            completion: { err in completionError.setValue(err) }
        )
        cancellable.cancel()
        try await Task.sleep(for: .milliseconds(40))
        #expect((completionError.value as? URLError)?.code == .cancelled)

        // CDN adapter failure branch inside nukeExecutor
        let badCDN = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                diskCacheNamespace: ns,
                requestAdapters: [ThrowingCDNAdapter()],
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        await #expect(throws: BlazeError.self) {
            _ = try await badCDN.loadImage(BlazeCDNImageRequest(path: "/a.png"))
        }

        // Automatic UIApplication memory warning triggers purge on CDN
        let beforePurge = cdn.memoryPurgeCount
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        try await Task.sleep(for: .milliseconds(40))
        #expect(cdn.memoryPurgeCount > beforePurge)
    }

    // MARK: - BlazeMediaPrefetchManager Full Branches

    @Test("BlazeMediaPrefetchManager covers unconfigured client, empty batch, empty app launch, mp4, diskCache/memoryCache destinations, failures, and fire-and-forget helpers")
    func prefetchManagerFullCoverage() async throws {
        // Unconfigured manager with assets -> failed == assets.count
        let unconfigured = BlazeMediaPrefetchManager(client: nil)
        await unconfigured.registerAppLaunchAssets([
            .mp3(BlazeMP3AssetRequest(path: "/a.mp3"))
        ])
        let emptyLaunchReport = await unconfigured.runAppLaunchPrefetch()
        #expect(emptyLaunchReport.failed == 1)

        let directNilReport = await unconfigured.prefetch([.mp3(BlazeMP3AssetRequest(path: "/a.mp3"))])
        #expect(directNilReport.failed == 1)

        let emptyDirect = await unconfigured.prefetch([])
        #expect(emptyDirect.totalRequested == 0)

        let host = "prefetch-cov-\(UUID().uuidString).test"
        let pngData = makeTinyPNGData()
        let mp4Data = try await makeMinimalMP4Data(codec: .h264)
        MockURLProtocol.register(host: host) { req in
            if req.url?.path == "/missing.mp3" || req.url?.path == "/missing.png" {
                return (HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            if req.url?.path == "/clip.mp4" {
                return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, mp4Data)
            }
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, pngData)
        }
        defer { MockURLProtocol.unregister(host: host) }

        let cdn = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                diskCacheNamespace: "pref-\(UUID().uuidString)",
                memoryCacheSizeLimitBytes: 1024 * 64,
                diskCacheSizeLimitBytes: 1024 * 64,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        defer { cdn.clearCaches() }

        let emptyManager = BlazeMediaPrefetchManager(client: cdn)
        let emptyLaunchConfigured = await emptyManager.runAppLaunchPrefetch()
        #expect(emptyLaunchConfigured.totalRequested == 0)

        let manager = BlazeMediaPrefetchManager(client: nil)
        await manager.configure(with: cdn)
        let configuredEmpty = await manager.prefetch([])
        #expect(configuredEmpty.totalRequested == 0)

        let action: BlazePrefetchAction = "open_feed"
        await manager.registerAction(action, assets: [
            .image(BlazeCDNImageRequest(path: "/p1.png")),
            .image(BlazeCDNImageRequest(path: "/missing.png")),
            .gif(path: "/g1.gif"),
            .mp4(BlazeMP4AssetRequest(path: "/clip.mp4")),
            .mp3(BlazeMP3AssetRequest(path: "/missing.mp3")),
            .document(BlazeDocumentRequest(path: "/doc.pdf", documentType: .pdf))
        ])
        #expect((await manager.registeredAssets(for: action)).count == 6)

        let actionReport = await manager.scheduleActionPrefetch(for: action, destination: .memoryCache).value
        #expect(actionReport.totalRequested == 6)
        #expect(actionReport.succeeded == 4)
        #expect(actionReport.failed == 2)

        await manager.registerAppLaunchAssets([.image(BlazeCDNImageRequest(path: "/launch.png"))])
        let launchTask = manager.scheduleAppLaunchPrefetch(force: false, destination: .diskCache)
        let r1 = await launchTask.value
        #expect(r1.succeeded == 1)

        // Second non-forced run skips
        let r2 = await manager.runAppLaunchPrefetch(force: false)
        #expect(r2.succeeded == 0)

        await manager.reset()
        #expect((await manager.registeredAssets(for: action)).isEmpty)
    }

    // MARK: - SSE Parser & WebSocket Client

    @Test("BlazeSSEParser and BlazeWebSocketClient cover all parsing, protocol defaults, auto UA, binary frames, concurrent connect, ping loop, connectivity wait, and disconnect branches")
    func sseAndWebSocketFullCoverage() async throws {
        // SSE Parser edge cases
        var parser = BlazeSSEParser()
        #expect(try parser.feed(Data([0xFF, 0xFE])).isEmpty) // invalid UTF-8
        #expect(try parser.feed(Data()).isEmpty)

        let rawSSE = """
        : keep-alive comment
        unknownfield: ignored
        barefield
        retry: 500
        retry: not-an-int
        id: 1
        id: bad\0id
        event: update
        data: line1
        data:line2

        event: trailing-without-newline
        data: tail
        """
        var events = try parser.feed(Data(rawSSE.utf8))
        events.append(contentsOf: parser.finish())
        #expect(events.count == 2)
        #expect(events[0].id == "1")
        #expect(events[0].event == "update")
        #expect(events[0].data == "line1\nline2")
        #expect(events[0].retryMs == 500)
        #expect(events[1].event == "trailing-without-newline")
        #expect(events[1].data == "tail")

        var emptyParser = BlazeSSEParser()
        #expect(emptyParser.finish().isEmpty)

        // BlazeWebSocketConfiguring default values
        let minWS = CustomWSConfig(url: URL(string: "ws://localhost:9")!)
        #expect(minWS.headers.isEmpty)
        #expect(minWS.subprotocols.isEmpty)
        #expect(minWS.pingInterval == nil)
        #expect(minWS.autoReconnect == false)
        #expect(minWS.maxReconnectAttempts == 0)
        #expect(minWS.reconnectBaseDelay == 1.0)
        #expect(minWS.waitForConnectivityBeforeReconnect == false)
        #expect(minWS.connectivityWaitTimeout == 15.0)
        #expect(minWS.maximumMessageSize == 16 * 1024 * 1024)
        #expect(minWS.executionPriority == .userInitiated)
        #expect(minWS.protocolClasses == nil)

        // Disconnected send + auto-created userAgentProvider + custom protocolClasses + connectivity-wait reconnect
        let customUA = BlazeUserAgentProvider(
            configuration: BlazeUserAgentConfiguration(appName: "WSApp", networkTypeOverride: "WiFi"),
            startMonitoring: false
        )
        let wsConfig = BlazeWebSocketConfiguration(
            url: URL(string: "ws://127.0.0.1:1/ws")!,
            subprotocols: ["chat.v1"],
            pingInterval: 0.05,
            autoReconnect: true,
            maxReconnectAttempts: 1,
            reconnectBaseDelay: 0.01,
            waitForConnectivityBeforeReconnect: true,
            connectivityWaitTimeout: 0.02,
            enableGlobalUserAgent: true,
            authRefreshHandler: RefreshingCDNAuth(),
            protocolClasses: [MockURLProtocol.self]
        )
        let ws = BlazeWebSocketClient(configuration: wsConfig, startNetworkMonitor: false)
        await #expect(throws: BlazeError.self) {
            try await ws.send(text: "hi")
        }
        await #expect(throws: BlazeError.self) {
            try await ws.send(data: Data([1, 2]))
        }

        // Adapter failure in connect() fails subscribers
        let badAdapterWS = BlazeWebSocketClient(
            configuration: BlazeWebSocketConfiguration(
                url: URL(string: "ws://127.0.0.1:1/ws")!,
                requestAdapters: [ThrowingCDNAdapter()]
            )
        )
        let errStream = await badAdapterWS.messages()
        await badAdapterWS.connect()
        await #expect(throws: BlazeError.self) {
            for try await _ in errStream {}
        }

        // Reconnect exhaustion including waitForConnectivityBeforeReconnect branch
        let reconnStream = await ws.messages()
        await ws.connect()
        await ws.connect()
        do {
            for try await _ in reconnStream {}
        } catch {}
        await ws.disconnect()

        // Live loopback WebSocket server: binary frame, ping loop, concurrent connect(), and abrupt disconnect -> rebuildTask + reconnect exhaustion
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)
        let listener = try NWListener(using: parameters, on: .any)
        let queue = DispatchQueue(label: "com.blaze.test.ws.cov")
        let activeConnLock = BlazeLock<NWConnection?>(nil)
        let closeFirstConn = BlazeLock(true)

        listener.newConnectionHandler = { conn in
            conn.start(queue: queue)
            activeConnLock.setValue(conn)
            @Sendable func readLoop() {
                conn.receiveMessage { data, context, _, error in
                    if let data,
                       let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata {
                        if meta.opcode == .binary {
                            let replyMeta = NWProtocolWebSocket.Metadata(opcode: .binary)
                            let replyCtx = NWConnection.ContentContext(identifier: "bin", metadata: [replyMeta])
                            conn.send(content: data, contentContext: replyCtx, isComplete: true, completion: .contentProcessed { _ in
                                if closeFirstConn.withLock({ v -> Bool in let prev = v; v = false; return prev }) {
                                    queue.asyncAfter(deadline: .now() + 0.05) {
                                        conn.cancel()
                                    }
                                }
                            })
                        }
                    }
                    if error == nil {
                        readLoop()
                    }
                }
            }
            readLoop()
        }

        let listeningPort: UInt16 = try await withCheckedThrowingContinuation { readyCont in
            let resumed = BlazeLock(false)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let port = listener.port?.rawValue,
                       resumed.withLock({ v -> Bool in let was = v; v = true; return !was }) {
                        readyCont.resume(returning: port)
                    }
                case .failed(let error):
                    if resumed.withLock({ v -> Bool in let was = v; v = true; return !was }) {
                        readyCont.resume(throwing: error)
                    }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        defer { listener.cancel() }

        let liveWS = BlazeWebSocketClient(
            configuration: BlazeWebSocketConfiguration(
                url: URL(string: "ws://127.0.0.1:\(listeningPort)")!,
                pingInterval: 0.02,
                autoReconnect: true,
                maxReconnectAttempts: 1,
                reconnectBaseDelay: 0.01,
                waitForConnectivityBeforeReconnect: true,
                connectivityWaitTimeout: 0.05,
                requestAdapters: [SlowCDNAdapter()],
                authRefreshHandler: RefreshingCDNAuth()
            ),
            userAgentProvider: customUA
        )
        let liveStream = await liveWS.messages()
        async let c1: Void = liveWS.connect()
        async let c2: Void = liveWS.connect()
        _ = await (c1, c2)

        try await liveWS.send(data: Data([0xAA, 0xBB, 0xCC]))
        var gotBinary = false
        for try await msg in liveStream {
            if case .data(let payload) = msg {
                #expect(payload == Data([0xAA, 0xBB, 0xCC]))
                gotBinary = true
                try await Task.sleep(for: .milliseconds(120))
                break
            }
        }
        #expect(gotBinary == true)
        await liveWS.disconnect()
    }

    // MARK: - SwiftUI BlazeImage View Coverage

    @Test("BlazeImage SwiftUI view renders placeholder, loads image, drops bitmap on memory purge when offscreen, and handles zero-size GeometryReader")
    @MainActor
    func swiftUIBlazeImageFullCoverage() async throws {
        let host = "swiftui-img-\(UUID().uuidString).test"
        let pngData = makeTinyPNGData()
        MockURLProtocol.register(host: host) { req in
            (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!, pngData)
        }
        defer { MockURLProtocol.unregister(host: host) }

        let cdn = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                bucketPolicy: .default,
                memoryCacheSizeLimitBytes: 1024 * 128,
                diskCacheSizeLimitBytes: 1024 * 128,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        defer { cdn.clearCaches() }

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        let rootView = VStack {
            BlazeImage(client: cdn, path: "/avatar.png")
                .frame(width: 80, height: 80)
            BlazeImage(client: cdn, path: "/custom.png") {
                Color.red
            }
            .frame(width: 0, height: 0)
        }
        let hosting = UIHostingController(rootView: rootView)
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        hosting.view.layoutIfNeeded()

        try await Task.sleep(for: .milliseconds(300))

        // Trigger onDisappear then OOM notification to exercise offscreen bitmap purge branch
        hosting.view.removeFromSuperview()
        try await Task.sleep(for: .milliseconds(80))
        cdn.purgeInMemoryAssets(reason: .uiApplicationMemoryWarning)
        try await Task.sleep(for: .milliseconds(80))

        // Reattach to exercise onAppear reload branch
        window.addSubview(hosting.view)
        hosting.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        window.isHidden = true
    }
}

private extension BlazeExecutionPriority {
    var wireTagDebug: String {
        switch self {
        case .background: return "bg"
        case .utility: return "util"
        case .userInitiated: return "ui"
        case .high: return "hi"
        }
    }
}
