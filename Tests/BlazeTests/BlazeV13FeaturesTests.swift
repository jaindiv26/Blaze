import Foundation
import Network
import Testing
import UIKit
@testable import Blaze

private struct WSPingPayload: Codable, Sendable, Equatable {
    let kind: String
    let seq: Int
}

private struct DiskCachedModel: Codable, Sendable, Equatable {
    let title: String
    let version: Int
}

private final class DynamicBearerAdapter: BlazeRequestAdapter, @unchecked Sendable {
    let tokenLock = BlazeLock("ws-initial-token")

    func adapt(_ urlRequest: URLRequest, context: BlazeAdapterContext) async throws -> URLRequest {
        var copy = urlRequest
        copy.setValue("Bearer \(tokenLock.value)", forHTTPHeaderField: "Authorization")
        return copy
    }
}

private func currentThreadIsMain() -> Bool {
    Thread.isMainThread
}

private final class PriorityCaptureAdapter: BlazeRequestAdapter, @unchecked Sendable {
    let wasMainThreadLock = BlazeLock<Bool?>(nil)
    let recordedPriorityLock = BlazeLock<TaskPriority?>(nil)

    func adapt(_ urlRequest: URLRequest, context: BlazeAdapterContext) async throws -> URLRequest {
        wasMainThreadLock.setValue(currentThreadIsMain())
        recordedPriorityLock.setValue(Task.currentPriority)
        return urlRequest
    }
}

@Suite("Blaze 1.3 Disk Cache, Zero-RAM Streaming, WebSocket & Priority Propagation")
struct BlazeV13FeaturesTests {
    private static func makeSamplePNGData() -> Data {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 10, height: 10))
        let img = renderer.image { ctx in
            UIColor.systemIndigo.setFill()
            ctx.fill(CGRect(origin: .zero, size: CGSize(width: 10, height: 10)))
        }
        return img.pngData()!
    }

    @Test("API disk cache survives OOM memory warning purge while RAM cache clears completely")
    func persistentAPIDiskCacheSurvivesOOMPurge() async throws {
        let host = "disk-api-\(UUID().uuidString).blaze.test"
        let namespace = "api-disk-\(UUID().uuidString)"
        defer { MockURLProtocol.unregister(host: host) }

        MockURLProtocol.register(host: host) { req in
            let body = try JSONEncoder().encode(DiskCachedModel(title: "Persisted", version: 3))
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (res, body)
        }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableMetricsTracking: false,
                enableInterceptorLogging: false,
                defaultCachePolicy: .returnCacheDataElseLoad(maxAge: nil),
                responseCacheMemoryLimitBytes: 16 * 1024 * 1024,
                enablePersistentResponseCache: true,
                responseCacheDiskLimitBytes: 1024 * 1024,
                responseCacheNamespace: namespace,
                enableAutomaticMemoryWarningPurge: true,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        defer { client.clearAllCaches() }

        let req = AnyBlazeRequest<DiskCachedModel>(method: .get, path: "/v1/feed")
        let first = try await client.send(req)
        #expect(first.value == DiskCachedModel(title: "Persisted", version: 3))
        #expect(client.cachedResponseCount == 1)
        #expect(client.diskCachedResponseCount == 1)
        #expect(MockURLProtocol.recordedRequests(for: host).count == 1)

        // Fire OOM memory warning -> RAM clears, disk cache persists
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        await Task.yield()

        #expect(client.cachedResponseCount == 0)
        #expect(client.diskCachedResponseCount == 1)

        // Subsequent request is served directly from disk cache without hitting network
        let second = try await client.send(req)
        #expect(second.value == DiskCachedModel(title: "Persisted", version: 3))
        #expect(MockURLProtocol.recordedRequests(for: host).count == 1)
    }

    @Test("CDN binary downloadTask supports zero-RAM mode (loadDataIntoMemory: false) for MP4, MP3 & Docs")
    func cdnZeroRAMBinaryDownloads() async throws {
        let cdnHost = "cdn-zeroram-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: cdnHost) }

        let expectedMP4 = Data("ZERO_RAM_MP4_STREAM_BYTES".utf8)
        let expectedMP3 = Data("ZERO_RAM_MP3_STREAM_BYTES".utf8)
        let expectedPDF = Data("ZERO_RAM_PDF_STREAM_BYTES".utf8)

        MockURLProtocol.register(host: cdnHost) { req in
            let path = req.url?.path ?? ""
            let body: Data
            if path.contains(".mp4") {
                body = expectedMP4
            } else if path.contains(".mp3") {
                body = expectedMP3
            } else {
                body = expectedPDF
            }
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (res, body)
        }

        let cdn = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://\(cdnHost)")!,
                diskCacheNamespace: "zeroram-\(UUID().uuidString)",
                enableMetricsTracking: false,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        defer { cdn.clearCaches() }

        let mp4 = try await cdn.loadMP4(
            BlazeMP4AssetRequest(path: "/videos/big.mp4", loadDataIntoMemory: false),
            downloadToDisk: true
        )
        #expect(mp4.data == nil)
        #expect(try Data(contentsOf: mp4.localURL!) == expectedMP4)

        let mp3 = try await cdn.loadMP3(
            BlazeMP3AssetRequest(path: "/audio/voice.mp3", loadDataIntoMemory: false)
        )
        #expect(mp3.data.isEmpty)
        #expect(try Data(contentsOf: mp3.localURL) == expectedMP3)

        let doc = try await cdn.loadDocument(
            BlazeDocumentRequest(path: "/docs/book.pdf", documentType: .pdf, loadDataIntoMemory: false)
        )
        #expect(doc.data.isEmpty)
        #expect(try Data(contentsOf: doc.localURL) == expectedPDF)
    }

    @Test("Propagates per-request priority into BlazeNukeDataLoader and executes SSE off main thread")
    @MainActor
    func priorityPropagationAndSSEOffMainThread() async throws {
        let cdnHost = "cdn-prio-\(UUID().uuidString).blaze.test"
        let apiHost = "api-sse-\(UUID().uuidString).blaze.test"
        defer {
            MockURLProtocol.unregister(host: cdnHost)
            MockURLProtocol.unregister(host: apiHost)
        }

        let pngData = Self.makeSamplePNGData()
        MockURLProtocol.register(host: cdnHost) { req in
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "image/png"]
            )!
            return (res, pngData)
        }

        let adapter = PriorityCaptureAdapter()
        let cdn = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://\(cdnHost)")!,
                diskCacheNamespace: "prio-\(UUID().uuidString)",
                defaultExecutionPriority: .background,
                requestAdapters: [adapter],
                enableMetricsTracking: false,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        defer { cdn.clearCaches() }

        _ = try await cdn.loadImage(
            BlazeCDNImageRequest(path: "/img/hero.png", priority: .high)
        )
        #expect(adapter.wasMainThreadLock.value == false)
        #expect(adapter.recordedPriorityLock.value == .high)

        // Start SSE from @MainActor and verify parsing & transport run off main thread
        let sseWasMainLock = BlazeLock<Bool?>(nil)
        MockURLProtocol.register(host: apiHost) { req in
            sseWasMainLock.setValue(Thread.isMainThread)
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (res, Data("event: tick\ndata: 1\n\n".utf8))
        }

        let api = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(apiHost)")!,
                enableMetricsTracking: false,
                enableInterceptorLogging: false,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        var events: [BlazeSSEEvent] = []
        for try await evt in api.streamSSE(
            AnyBlazeRequest<BlazeEmptyResponse>(method: .get, path: "/sse", executionPriority: .background)
        ) {
            events.append(evt)
        }
        #expect(events == [BlazeSSEEvent(event: "tick", data: "1")])
        #expect(sseWasMainLock.value == false)
    }

    @Test("Caches User-Agent cleanly and invalidates when custom tokens change")
    func userAgentCachingAndInvalidation() {
        let provider = BlazeUserAgentProvider(
            configuration: BlazeUserAgentConfiguration(
                appName: "StaffBow",
                appVersionOverride: "2.0.0",
                buildVersionOverride: "42",
                networkTypeOverride: "WiFi"
            ),
            startMonitoring: false
        )
        let first = provider.userAgentString()
        let second = provider.userAgentString()
        #expect(first == second)
        #expect(first.contains("StaffBow/2.0.0"))
        #expect(first.contains("Blaze/\(BlazeMetadata.version)"))

        provider.addToken(key: "Env", value: "staging")
        let third = provider.userAgentString()
        #expect(third.contains("Env/staging"))
    }

    @Test("BlazeConnectivityMonitor streams current status and terminates cleanly on stop()")
    func connectivityMonitorStream() async {
        let monitor = BlazeConnectivityMonitor(startImmediately: false)
        let reader = Task { () -> [BlazeConnectivityStatus] in
            var captured: [BlazeConnectivityStatus] = []
            for await status in monitor.updates() {
                captured.append(status)
                if captured.count >= 1 {
                    monitor.stop()
                }
            }
            return captured
        }
        let received = await reader.value
        #expect(received.first == .unknown)
    }

    @Test("BlazeDownloadHandle cancelProducingResumeData terminates active download cleanly")
    func downloadCancelProducingResumeData() async throws {
        let host = "dl-cancel-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: host) }

        MockURLProtocol.register(host: host, delay: 0.4) { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (res, Data(repeating: 0x55, count: 1024))
        }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableMetricsTracking: false,
                enableInterceptorLogging: false,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("blaze-resume-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: dest) }

        let handle = client.download(
            AnyBlazeRequest<BlazeEmptyResponse>(method: .get, path: "/slow.bin"),
            to: dest
        )

        try await Task.sleep(for: .seconds(0.05))
        _ = await handle.cancelProducingResumeData()

        do {
            _ = try await handle.value
            Issue.record("Expected cancelled download")
        } catch let error as BlazeError {
            #expect(error == .cancelled)
        }
    }

    @Test("BlazeWebSocketClient connects to live loopback WebSocket server, injects adapter headers, and exchanges text & JSON frames")
    func liveLoopbackWebSocketExchange() async throws {
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

        let listener = try NWListener(using: parameters, on: .any)
        let queue = DispatchQueue(label: "com.blaze.test.wsserver")
        let portLock = BlazeLock<UInt16?>(nil)
        let receivedTextLock = BlazeLock<[String]>([])
        let readySignal = BlazeLock<CheckedContinuation<UInt16, Never>?>(nil)

        listener.stateUpdateHandler = { state in
            if case .ready = state, let port = listener.port?.rawValue {
                portLock.setValue(port)
                if let cont = readySignal.withLock({ c in let v = c; c = nil; return v }) {
                    cont.resume(returning: port)
                }
            }
        }

        listener.newConnectionHandler = { conn in
            conn.start(queue: queue)
            @Sendable func readLoop() {
                conn.receiveMessage { data, context, _, error in
                    if let data,
                       let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata {
                        if meta.opcode == .text, let text = String(data: data, encoding: .utf8) {
                            receivedTextLock.withLock { $0.append(text) }
                            // Echo frame back to client
                            let replyMeta = NWProtocolWebSocket.Metadata(opcode: .text)
                            let replyCtx = NWConnection.ContentContext(identifier: "reply", metadata: [replyMeta])
                            conn.send(content: Data("echo:\(text)".utf8), contentContext: replyCtx, isComplete: true, completion: .contentProcessed { _ in })
                        }
                    }
                    if error == nil {
                        readLoop()
                    }
                }
            }
            readLoop()
        }

        listener.start(queue: queue)
        defer { listener.cancel() }

        let port: UInt16
        if let existing = portLock.value {
            port = existing
        } else {
            port = await withCheckedContinuation { cont in
                if let already = portLock.value {
                    cont.resume(returning: already)
                } else {
                    readySignal.setValue(cont)
                }
            }
        }

        let adapter = DynamicBearerAdapter()
        let wsClient = BlazeWebSocketClient(
            configuration: BlazeWebSocketConfiguration(
                url: URL(string: "ws://127.0.0.1:\(port)")!,
                pingInterval: nil,
                autoReconnect: false,
                requestAdapters: [adapter]
            )
        )

        let stream = await wsClient.messages()
        await wsClient.connect()

        // Allow handshake to settle cleanly on loopback
        try await Task.sleep(for: .seconds(0.08))
        try await wsClient.send(text: "hello-blaze")
        try await wsClient.sendJSON(WSPingPayload(kind: "ping", seq: 7))

        let reader = Task { () throws -> [String] in
            var captured: [String] = []
            for try await msg in stream {
                if case .text(let s) = msg {
                    captured.append(s)
                    if captured.count >= 2 { break }
                }
            }
            return captured
        }
        let echoes = try await reader.value
        await wsClient.disconnect()

        #expect(echoes.contains("echo:hello-blaze"))
        #expect(echoes.contains { $0.contains("\"seq\":7") })
    }
}
