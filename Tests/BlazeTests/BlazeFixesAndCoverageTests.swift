import AVFoundation
import CryptoKit
import Foundation
import Network
import Nuke
import SwiftUI
import Testing
import UIKit
@testable import Blaze

// MARK: - Test Doubles

private struct MinimalPayloadCompressor: BlazePayloadCompressing {
    let contentEncodingToken = "x-mini"
    func compress(_ data: Data) throws -> Data { data }
    func decompress(_ data: Data) throws -> Data { data }
    func decompressIfNeeded(_ data: Data, contentEncoding: String?, wasDecodedByTransport: Bool) throws -> Data { data }
}

private actor MinimalCircuitBreaker: BlazeCircuitBreaking {
    func currentState(for host: String) -> BlazeCircuitBreaker.State { .closed }
    func checkAvailability(for host: String) throws {}
    func recordSuccess(for host: String) {}
    func recordFailure(for host: String, statusCode: Int?) {}
    func reset(host: String?) {}
}

private struct MinimalClientConfiguration: BlazeClientConfiguring {
    let baseURL: URL
}

private struct MinimalWebSocketConfig: BlazeWebSocketConfiguring {
    let url: URL
}

private struct CustomDecoderFailure: Error {}

private final class NonCopyingDateFormatter: DateFormatter, @unchecked Sendable {
    override func copy(with zone: NSZone? = nil) -> Any {
        NSObject()
    }
}

private struct NilEncodingFormModel: Encodable, Sendable {
    enum CodingKeys: String, CodingKey {
        case absent
        case present
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeNil(forKey: .absent)
        try container.encode("value", forKey: .present)
    }
}

private struct DelayingHookAdapter: BlazeRequestAdapter {
    let onAdapt: @Sendable () -> Void
    func adapt(_ urlRequest: URLRequest, context: BlazeAdapterContext) async throws -> URLRequest {
        onAdapt()
        try? await Task.sleep(for: .milliseconds(30))
        return urlRequest
    }
}

private struct SimpleOK: Codable, Sendable, Equatable {
    let ok: Bool
}

private struct DecodeDateModel: Codable, Sendable, Equatable {
    let createdAt: Date
}

private struct NestedArrayModel: Codable, Sendable, Equatable {
    struct Item: Codable, Sendable, Equatable {
        let count: Int
    }
    let items: [Item]
}

private struct NestedFormModel: Codable, Sendable {
    struct Inner: Codable, Sendable {
        let tag: String
    }
    let title: String
    let active: Bool
    let omitted: String?
    let meta: Inner
    let tags: [String]
}

private struct BasicGetRequest: BlazeRequest {
    typealias Response = SimpleOK
    let method: BlazeHTTPMethod = .get
    let path: String
    var query: BlazeQueryBuilder = BlazeQueryBuilder()
    var headers: BlazeHeaders = BlazeHeaders()
    var cachePolicy: BlazeAPICachePolicy? = nil
    var cacheScope: String? = nil
    var jsonDecodingOptions: BlazeJSONDecodingOptions? = nil
    var allowsRetry: Bool = true
    var executionPriority: BlazeExecutionPriority? = nil
}

private struct AlternateResponseModel: Codable, Sendable, Equatable {
    let name: String
}

private struct AlternateGetRequest: BlazeRequest {
    typealias Response = AlternateResponseModel
    let method: BlazeHTTPMethod = .get
    let path: String
    var cachePolicy: BlazeAPICachePolicy? = .returnCacheDataElseLoad(maxAge: nil)
    var cacheScope: String? = nil
}

private struct CustomDateGetRequest: BlazeRequest {
    typealias Response = DecodeDateModel
    let method: BlazeHTTPMethod = .get
    let path: String
    let jsonDecodingOptions: BlazeJSONDecodingOptions?
}

private struct UploadBodyRequest: BlazeRequest {
    typealias Response = SimpleOK
    let method: BlazeHTTPMethod = .post
    let path: String
    let body: BlazeRequestBody?
    let contentType: BlazeContentType
    let compressBody: Bool?

    init(
        path: String = "/upload",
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

private final class StubTransport: BlazeNetworkTransport, @unchecked Sendable {
    let handler: @Sendable (URLRequest, BlazeExecutionPriority) throws -> (Data, HTTPURLResponse, URLSessionTaskMetrics?)

    init(handler: @escaping @Sendable (URLRequest, BlazeExecutionPriority) throws -> (Data, HTTPURLResponse, URLSessionTaskMetrics?)) {
        self.handler = handler
    }

    func executeDataTask(
        _ urlRequest: URLRequest,
        priority: BlazeExecutionPriority,
        progressHandler: @escaping @Sendable (BlazeTransferProgress) -> Void
    ) async throws -> (data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?) {
        try handler(urlRequest, priority)
    }
}

private final class AuthRefreshSpy: BlazeAuthRefreshHandler, @unchecked Sendable {
    private let lock = BlazeLock(0)
    var count: Int { lock.value }

    func shouldAttemptRefresh(statusCode: Int, headers: BlazeHeaders, attempt: Int) -> Bool {
        statusCode == 401 && attempt == 0
    }

    func refreshCredentials() async throws {
        lock.withLock { $0 += 1 }
    }
}

private final class FixesMockURLProtocol: URLProtocol, @unchecked Sendable {
    enum Action: Sendable {
        case http(status: Int, headers: [String: String], body: Data, chunks: [Data]? = nil, delay: TimeInterval = 0)
        case nonHTTP
        case error(URLError.Code)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var routes: [String: @Sendable (URLRequest) -> Action] = [:]
    private let isCancelled = BlazeLock(false)

    static func register(host: String, handler: @escaping @Sendable (URLRequest) -> Action) {
        lock.lock()
        routes[host.lowercased()] = handler
        lock.unlock()
    }

    static func unregister(host: String) {
        lock.lock()
        routes.removeValue(forKey: host.lowercased())
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let host = (request.url?.host ?? "").lowercased()
        Self.lock.lock()
        let handler = Self.routes[host]
        Self.lock.unlock()

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }

        let action = handler(request)
        let deliver: @Sendable () -> Void = { [weak self] in
            guard let self, !self.isCancelled.value else { return }
            switch action {
            case .error(let code):
                self.client?.urlProtocol(self, didFailWithError: URLError(code))
            case .nonHTTP:
                let url = self.request.url ?? URL(string: "https://example.test")!
                let resp = URLResponse(url: url, mimeType: "application/octet-stream", expectedContentLength: 0, textEncodingName: nil)
                self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocolDidFinishLoading(self)
            case .http(let status, let headers, let body, let chunks, _):
                let url = self.request.url ?? URL(string: "https://example.test")!
                let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
                self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                if let chunks {
                    for c in chunks {
                        guard !self.isCancelled.value else { return }
                        self.client?.urlProtocol(self, didLoad: c)
                    }
                } else if !body.isEmpty {
                    self.client?.urlProtocol(self, didLoad: body)
                }
                self.client?.urlProtocolDidFinishLoading(self)
            }
        }

        if case .http(_, _, _, _, let delay) = action, delay > 0 {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: deliver)
        } else {
            deliver()
        }
    }

    override func stopLoading() {
        isCancelled.setValue(true)
    }
}

/// Loopback TCP server used for genuine cross-origin redirects & RFC 6455 WebSocket connections.
private final class LoopbackRedirectServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.blaze.test.redirect")
    private let portLock = BlazeLock<UInt16>(0)
    private let readySem = DispatchSemaphore(value: 0)
    let capturedHeadersLock = BlazeLock<[String: String]>([:])

    init(responder: @escaping @Sendable (String, [String: String]) -> String) throws {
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
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                let raw = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let lines = raw.components(separatedBy: "\r\n")
                let firstLine = lines.first ?? ""
                var headers: [String: String] = [:]
                for line in lines.dropFirst() where !line.isEmpty {
                    if let sep = line.firstIndex(of: ":") {
                        let k = line[..<sep].trimmingCharacters(in: .whitespaces).lowercased()
                        let v = line[line.index(after: sep)...].trimmingCharacters(in: .whitespaces)
                        headers[k] = v
                    }
                }
                self.capturedHeadersLock.setValue(headers)
                let reply = responder(firstLine, headers)
                conn.send(content: Data(reply.utf8), completion: .contentProcessed { _ in
                    conn.cancel()
                })
            }
        }
        listener.start(queue: queue)
        _ = readySem.wait(timeout: .now() + 2)
    }

    var port: UInt16 { portLock.value }
    func stop() { listener.cancel() }
}

private final class LoopbackWebSocketServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.blaze.test.ws")
    private let portLock = BlazeLock<UInt16>(0)
    private let readySem = DispatchSemaphore(value: 0)
    private let connectionCountLock = BlazeLock(0)
    let receivedPayloadsLock = BlazeLock<[String]>([])

    init(failFirstWith401: Bool = false) throws {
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
            let attemptNum = self.connectionCountLock.withLock { c -> Int in
                c += 1
                return c
            }
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                let raw = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                if failFirstWith401 && attemptNum == 1 {
                    let unauth = "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    conn.send(content: Data(unauth.utf8), completion: .contentProcessed { _ in
                        conn.cancel()
                    })
                    return
                }

                var wsKey = ""
                var reqProtocol: String?
                for line in raw.components(separatedBy: "\r\n") {
                    let lower = line.lowercased()
                    if lower.hasPrefix("sec-websocket-key:"), let sep = line.firstIndex(of: ":") {
                        wsKey = line[line.index(after: sep)...].trimmingCharacters(in: .whitespaces)
                    } else if lower.hasPrefix("sec-websocket-protocol:"), let sep = line.firstIndex(of: ":") {
                        let offered = line[line.index(after: sep)...].split(separator: ",").first
                        reqProtocol = offered.map { $0.trimmingCharacters(in: .whitespaces) }
                    }
                }
                let magic = wsKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
                let digest = Insecure.SHA1.hash(data: Data(magic.utf8))
                let accept = Data(digest).base64EncodedString()
                var response = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n"
                if let reqProtocol, !reqProtocol.isEmpty {
                    response += "Sec-WebSocket-Protocol: \(reqProtocol)\r\n"
                }
                response += "\r\n"

                conn.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                    // Send a masked=0 server text frame "hi"
                    var frame = Data([0x81, 0x02])
                    frame.append(Data("hi".utf8))
                    conn.send(content: frame, completion: .contentProcessed { _ in
                        self.queue.asyncAfter(deadline: .now() + 0.12) {
                            let closeFrame = Data([0x88, 0x02, 0x03, 0xE8]) // 1000 Normal Closure
                            conn.send(content: closeFrame, completion: .contentProcessed { _ in
                                conn.cancel()
                            })
                        }
                    })
                })

                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { inbound, _, _, _ in
                    if let inbound, let decoded = Self.decodeMaskedClientFrame(inbound) {
                        self.receivedPayloadsLock.withLock { $0.append(decoded) }
                    }
                }
            }
        }
        listener.start(queue: queue)
        _ = readySem.wait(timeout: .now() + 2)
    }

    private static func decodeMaskedClientFrame(_ data: Data) -> String? {
        guard data.count >= 6 else { return nil }
        let len = Int(data[1] & 0x7F)
        guard data.count >= 6 + len else { return nil }
        let mask = Array(data[2..<6])
        var unmasked = Data(capacity: len)
        for i in 0..<len {
            unmasked.append(data[6 + i] ^ mask[i % 4])
        }
        return String(data: unmasked, encoding: .utf8)
    }

    var wsURL: URL { URL(string: "ws://127.0.0.1:\(portLock.value)/socket")! }
    func stop() { listener.cancel() }
}

// MARK: - Test Suite

@Suite("Blaze Fixes, Edge Cases & 100% Coverage")
struct BlazeFixesAndCoverageTests {

    private static func makeTestImageData(size: CGSize = CGSize(width: 24, height: 24)) -> Data {
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { ctx in
            UIColor.systemIndigo.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
        return image.pngData()!
    }

    // MARK: - 1. Protocol Defaults, Compression & Decoding Errors

    @Test("Abstractions, Configuring defaults, Brotli decompression limits, DecodingError formatting & JSON options")
    func abstractionsCompressionAndParsingCoverage() async throws {
        // Default BlazePayloadCompressing extension overloads
        let miniComp = MinimalPayloadCompressor()
        let okData = Data("hello".utf8)
        #expect(try miniComp.decompress(okData, maxDecompressedSize: 10) == okData)
        #expect(throws: BlazeError.self) {
            _ = try miniComp.decompress(okData, maxDecompressedSize: 2)
        }
        #expect(try miniComp.decompressIfNeeded(okData, contentEncoding: "x-mini", wasDecodedByTransport: false, maxDecompressedSize: 10) == okData)
        #expect(throws: BlazeError.self) {
            _ = try miniComp.decompressIfNeeded(okData, contentEncoding: "x-mini", wasDecodedByTransport: false, maxDecompressedSize: 2)
        }

        // Default BlazeCircuitBreaking extension releaseProbe(for:)
        let miniBreaker = MinimalCircuitBreaker()
        await miniBreaker.releaseProbe(for: "example.test")

        // Default BlazeClientConfiguring.disableHTTP3OnSimulator
        let miniCfg = MinimalClientConfiguration(baseURL: URL(string: "https://mini.test")!)
        #expect(miniCfg.disableHTTP3OnSimulator == true)
        #expect(miniCfg.enableHTTP3 == false)

        // Default BlazeWebSocketConfiguring.maxBufferedOutboundMessages
        let miniWS = MinimalWebSocketConfig(url: URL(string: "wss://ws.test")!)
        #expect(miniWS.maxBufferedOutboundMessages == 0)

        // BlazeBrotliCodec decompression bomb protection (both mid-chunk and finalize)
        let bigPlain = Data(repeating: 0x41, count: 80_000)
        let bigCompressed = try BlazeBrotliCodec.compress(bigPlain)
        #expect(throws: BlazeError.self) {
            _ = try BlazeBrotliCodec.decompress(bigCompressed, maxDecompressedSize: 128)
        }
        let smallPlain = Data(String(repeating: "abcde", count: 40).utf8)
        let smallCompressed = try BlazeBrotliCodec.compress(smallPlain)
        #expect(throws: BlazeError.self) {
            _ = try BlazeBrotliCodec.decompress(smallCompressed, maxDecompressedSize: 20)
        }

        let compressor = BlazeBrotliCompressor(defaultMaxDecompressedSize: 1024)
        #expect(try compressor.decompress(smallCompressed, maxDecompressedSize: 512) == smallPlain)
        #expect(try compressor.decompressIfNeeded(smallCompressed, contentEncoding: "br", wasDecodedByTransport: false, maxDecompressedSize: 512) == smallPlain)
        #expect(throws: BlazeError.self) {
            _ = try compressor.decompress(bigCompressed)
        }

        // BlazeError.describeDecodingError across all DecodingError cases
        let parser = BlazeJSONParser()
        do {
            _ = try parser.decode(NestedArrayModel.self, from: Data("{\"items\":[{}]}".utf8))
            Issue.record("Expected keyNotFound failure")
        } catch let err as BlazeError {
            guard case .decodingFailed(let detail) = err else {
                Issue.record("Unexpected error: \(err)")
                return
            }
            #expect(detail.contains("[0].count"))
            #expect(detail.contains("Missing key 'count'"))
        }

        do {
            _ = try parser.decode(SimpleOK.self, from: Data("{\"ok\":\"wrong\"}".utf8))
        } catch let err as BlazeError {
            guard case .decodingFailed(let detail) = err else {
                Issue.record("Unexpected error: \(err)")
                return
            }
            #expect(detail.contains("Type mismatch"))
        }

        do {
            _ = try parser.decode([String].self, from: Data("[null]".utf8))
        } catch let err as BlazeError {
            guard case .decodingFailed(let detail) = err else {
                Issue.record("Unexpected error: \(err)")
                return
            }
            #expect(detail.contains("Missing value"))
        }

        // Non-DecodingError thrown inside JSONDecoder (.custom date strategy throwing CustomDecoderFailure)
        let throwingOptions = BlazeJSONDecodingOptions(
            dateDecodingStrategy: .custom { _ in throw CustomDecoderFailure() }
        )
        let customParser = parser.with(options: throwingOptions)
        #expect(throws: BlazeError.self) {
            _ = try customParser.decode(DecodeDateModel.self, from: Data("{\"createdAt\":123}".utf8))
        }

        // Valid secondsSince1970 options
        let secsParser = parser.with(options: BlazeJSONDecodingOptions(dateDecodingStrategy: .secondsSince1970))
        let decodedDate = try secsParser.decode(DecodeDateModel.self, from: Data("{\"createdAt\":1000}".utf8))
        #expect(decodedDate.createdAt == Date(timeIntervalSince1970: 1000))
    }

    // MARK: - 2. Query Builder, Form/Multipart Encoding & Encrypted Disk Cache

    @Test("BlazeQueryBuilder flags, URLComponents edge guard, nested formURLEncoded, missing multipart stream & encrypted BlazeAPIDiskCache")
    func queryBuilderContentTypeAndEncryptedCache() async throws {
        // Query flags + merging + sortedQueryString
        let flagBuilder = BlazeQueryBuilder()
            .addingFlag("   ")
            .addingFlag("zeta")
            .adding("alpha", "1")
        let mergedFlags = BlazeQueryBuilder()
            .addingFlag("beta")
            .merging(flagBuilder)
        #expect(mergedFlags.sortedQueryString == "alpha=1&beta&zeta")

        let builtWithFlags = try mergedFlags.buildURL(
            baseURL: URL(string: "https://api.test/v1/")!,
            relativePath: "items/?nativeFlag&k=v"
        )
        #expect(builtWithFlags.absoluteString.contains("nativeFlag"))
        #expect(builtWithFlags.absoluteString.contains("beta"))

        // Malformed Foundation URL whose URLComponents(url:resolvingAgainstBaseURL:) returns nil
        let unparseableURL = URL(dataRepresentation: Data("not valid://[url".utf8), relativeTo: nil)!
        #expect(throws: BlazeError.self) {
            _ = try BlazeQueryBuilder().buildURL(baseURL: unparseableURL, relativePath: "/x")
        }

        // Nested Encodable -> formURLEncoded
        let formEncoder = BlazeContentType.formURLEncoded.makeEncoder()
        let nestedModel = NestedFormModel(
            title: "hello world",
            active: true,
            omitted: nil,
            meta: .init(tag: "ios"),
            tags: ["a", "b"]
        )
        let encodedForm = try formEncoder.encode(.encodable(nestedModel))
        let formText = String(data: encodedForm, encoding: .utf8) ?? ""
        #expect(formText.contains("active=true"))
        #expect(formText.contains("title=hello+world"))
        #expect(formText.contains("meta="))
        #expect(formText.contains("tags="))
        #expect(!formText.contains("omitted"))

        // Non-existent file in multipart temp-file streaming triggers InputStream failure
        let missingFile = FileManager.default.temporaryDirectory.appendingPathComponent("does-not-exist-\(UUID().uuidString).bin")
        #expect(throws: BlazeError.self) {
            _ = try BlazeMultipartBodyEncoder().encodeToTemporaryFile(
                .multipartParts([BlazeMultipartPart(name: "file", fileURL: missingFile)])
            )
        }

        // AES-GCM encrypted BlazeAPIDiskCache roundtrip & tamper protection
        let key = SymmetricKey(size: .bits256)
        let ns = "enc-cache-\(UUID().uuidString)"
        let encryptedDisk = BlazeAPIDiskCache(namespace: ns, maxBytes: 1024 * 64, encryptionKey: key)
        defer { encryptedDisk.clearAll() }

        let entry = BlazeCachedAPIResponse(
            data: Data("{\"secret\":\"top-secret-json\"}".utf8),
            statusCode: 200,
            headers: ["Content-Type": "application/json"],
            url: URL(string: "https://api.test/secret"),
            cachedAt: Date(),
            etag: "\"v1\"",
            lastModified: nil
        )
        encryptedDisk.store(entry, for: "secret-key")
        let restored = encryptedDisk.entry(for: "secret-key")
        #expect(restored?.data == entry.data)

        // Wrong key cannot decrypt
        let wrongKeyCache = BlazeAPIDiskCache(namespace: ns, maxBytes: 1024 * 64, encryptionKey: SymmetricKey(size: .bits256))
        #expect(wrongKeyCache.entry(for: "secret-key") == nil)

        // Plaintext reader cannot decrypt ciphertext
        let unencryptedReader = BlazeAPIDiskCache(namespace: ns, maxBytes: 1024 * 64, encryptionKey: nil)
        #expect(unencryptedReader.entry(for: "secret-key") == nil)

        // Corrupt ciphertext file on disk -> decrypt returns nil cleanly
        let cacheRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("BlazeAPICache", isDirectory: true)
            .appendingPathComponent(ns, isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: cacheRoot, includingPropertiesForKeys: nil)
        for datFile in files where datFile.pathExtension == "dat" {
            try Data("corrupted-ciphertext".utf8).write(to: datFile)
        }
        #expect(encryptedDisk.entry(for: "secret-key") == nil)
    }

    // MARK: - 3. Resilience, Retry Policy, Coalescer & Host Manager

    @Test("Half-open breaker threshold, RateLimiter cancellation, ConnectivityWaiter, HostManager guards, CoalescedWaiter & Debouncer")
    func resilienceWaitersAndHostManager() async throws {
        // CircuitBreaker halfOpenSuccessThreshold = 2 and releaseProbe(for:)
        let breaker = BlazeCircuitBreaker(
            policy: BlazeCircuitBreakerPolicy(
                failureThreshold: 1,
                cooldownDuration: 0.05,
                failureStatusCodes: [500],
                halfOpenSuccessThreshold: 2
            )
        )
        await breaker.releaseProbe(for: "closed.test")
        await breaker.recordFailure(for: "half.test", statusCode: 500)
        #expect(await breaker.currentState(for: "half.test") == .open)

        try await Task.sleep(for: .milliseconds(70))
        #expect(await breaker.currentState(for: "half.test") == .halfOpen)

        try await breaker.checkAvailability(for: "half.test")
        await #expect(throws: BlazeError.self) {
            try await breaker.checkAvailability(for: "half.test")
        }
        await breaker.releaseProbe(for: "half.test")
        try await breaker.checkAvailability(for: "half.test")
        await breaker.recordSuccess(for: "half.test")
        #expect(await breaker.currentState(for: "half.test") == .halfOpen)
        try await breaker.checkAvailability(for: "half.test")
        await breaker.recordSuccess(for: "half.test")
        #expect(await breaker.currentState(for: "half.test") == .closed)

        // BlazeResilientResult.unwrappedSuccess() throws invalidResponse for .notModified
        let dummyCtx = BlazeInterceptorRequestContext(
            requestID: UUID(),
            method: .get,
            url: URL(string: "https://h.test/p")!,
            headers: BlazeHeaders(),
            attempt: 0
        )
        let notModifiedResult = BlazeResilientResult<Int>(
            resolution: .notModified,
            statusCode: 304,
            headers: BlazeHeaders(),
            transport: nil,
            rawMetrics: nil,
            retryCount: 0,
            networkTimeMs: 1,
            lastContext: dummyCtx
        )
        #expect(throws: BlazeError.invalidResponse) {
            _ = try notModifiedResult.unwrappedSuccess()
        }

        // BlazeRateLimiter cancels waiting continuation cleanly
        let limiter = BlazeRateLimiter(policy: BlazeRateLimiterPolicy(maxConcurrentRequestsPerHost: 1))
        try await limiter.acquire(host: "deinit.test")
        let waiterTask = Task {
            try await limiter.acquire(host: "deinit.test")
        }
        try await Task.sleep(for: .milliseconds(25))
        waiterTask.cancel()
        await #expect(throws: CancellationError.self) {
            try await waiterTask.value
        }
        await limiter.release(host: "deinit.test")

        // Retry-After cap (`maxRetryAfterDelay`)
        let cappedBackoff = BlazeExponentialBackoffPolicy(maxDelay: 10, honorRetryAfterHeader: true, maxRetryAfterDelay: 2.5)
        #expect(cappedBackoff.delay(forRetryAttempt: 0, retryAfterHeader: "9999") == 2.5)

        // BlazeHostManager malformed URL guards + invalid hostOverride -> components.url == nil
        let unparseable = URL(dataRepresentation: Data("not valid://[url".utf8), relativeTo: nil)!
        let badManager = BlazeHostManager(baseURL: unparseable)
        #expect(throws: BlazeError.self) {
            try badManager.updateHost("valid.test")
        }
        #expect(throws: BlazeError.self) {
            _ = try badManager.resolveBaseURL(baseURLOverride: nil, hostOverride: "valid.test")
        }
        let goodManager = BlazeHostManager(baseURL: URL(string: "https://good.test")!)
        #expect(throws: BlazeError.self) {
            _ = try goodManager.resolveBaseURL(baseURLOverride: nil, hostOverride: "[invalid-ipv6")
        }

        // CoalescedWaiter resume before attach hits `return false` + `continuation.resume(throwing: CancellationError())`
        let waiter = CoalescedWaiter<Int>()
        waiter.resume(with: .failure(CancellationError()))
        await #expect(throws: CancellationError.self) {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int, Error>) in
                waiter.attachOrCancel(cont)
            }
        }

        // BlazeDebouncer `duration: .zero` supersession
        let debouncer = BlazeDebouncer()
        for round in 0..<25 {
            let t1 = Task {
                try await debouncer.debounce(key: "zero-\(round)", duration: .zero) { 1 }
            }
            let t2 = Task {
                try await debouncer.debounce(key: "zero-\(round)", duration: .milliseconds(5)) { 2 }
            }
            _ = try? await t1.value
            _ = try? await t2.value
        }

        // BlazeInFlightCoalescer cancel after completion
        let coalescer = BlazeInFlightCoalescer()
        for round in 0..<15 {
            let c1 = Task {
                try await coalescer.run(key: "race-\(round)") {
                    try await Task.sleep(for: .milliseconds(2))
                    return 42
                }
            }
            try await Task.sleep(for: .milliseconds(1))
            c1.cancel()
            _ = try? await c1.value
        }

        // BlazeInterceptorRequestContext malformed URL fallback
        let badCtx = BlazeInterceptorRequestContext(
            requestID: UUID(),
            method: .get,
            url: unparseable,
            headers: BlazeHeaders(),
            attempt: 0
        )
        #expect(!badCtx.urlWithoutSensitiveQuery.contains("\n"))

        // BlazeUserAgentProvider dual-SIM radio selection helper
        #expect(
            BlazeUserAgentProvider.selectRadioTechnology(
                dataServiceIdentifier: "sim2",
                radioTechnologiesByService: ["sim1": "LTE", "sim2": "NR"]
            ) == "NR"
        )
        #expect(
            BlazeUserAgentProvider.selectRadioTechnology(
                dataServiceIdentifier: "missing",
                radioTechnologiesByService: ["sim1": "LTE"]
            ) == "LTE"
        )
        #expect(
            BlazeUserAgentProvider.selectRadioTechnology(
                dataServiceIdentifier: nil,
                radioTechnologiesByService: nil
            ) == nil
        )

        // BlazeMemoryPressureMonitor kernel dispatch handler invocation
        let kernelReasons = BlazeLock<[BlazeMemoryPurgeReason]>([])
        let monitor = BlazeMemoryPressureMonitor(enabled: true) { reason in
            kernelReasons.withLock { $0.append(reason) }
        }
        monitor.pressureEventHandler?()
        #expect(kernelReasons.value.contains(.systemMemoryPressure))
    }

    // MARK: - 4. Cross-Origin Redirect Scrubbing, Executor Probe Release & Background Fallbacks

    @Test("Cross-origin redirect scrubs auth/cookie headers, half-open probe release, custom transport, Cache-Control & background guards")
    func redirectsResilientProbesAndClientCaching() async throws {
        // Real loopback cross-origin redirect: 127.0.0.1 -> localhost strips sensitive headers
        let targetServer = try LoopbackRedirectServer { _, _ in
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"ok\":true}"
        }
        defer { targetServer.stop() }

        let targetPort = targetServer.port
        let originServer = try LoopbackRedirectServer { _, _ in
            "HTTP/1.1 302 Found\r\nLocation: http://localhost:\(targetPort)/final\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        }
        defer { originServer.stop() }

        let redirectClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "http://127.0.0.1:\(originServer.port)")!,
                redirectPolicy: .followAll
            ),
            startNetworkMonitor: false
        )
        var secReq = BasicGetRequest(path: "/start")
        secReq.headers = [
            "Authorization": "Bearer secret-jwt",
            "Proxy-Authorization": "Basic abc",
            "Cookie": "sid=xyz",
            "X-API-Key": "top-secret",
            "X-Public": "keep-me"
        ]
        let redirectRes = try await redirectClient.request(secReq)
        #expect(redirectRes.ok == true)
        let receivedHeaders = targetServer.capturedHeadersLock.value
        #expect(receivedHeaders["authorization"] == nil)
        #expect(receivedHeaders["proxy-authorization"] == nil)
        #expect(receivedHeaders["cookie"] == nil)
        #expect(receivedHeaders["x-api-key"] == nil)
        #expect(receivedHeaders["x-public"] == "keep-me")

        // Same-origin redirect keeps headers via delegate
        let tmpSession = URLSession(configuration: .ephemeral)
        defer { tmpSession.invalidateAndCancel() }
        let sameOriginDelegate = BlazeDefaultTrustDelegate(redirectPolicy: .followAll)
        let origTask = tmpSession.dataTask(with: URL(string: "https://same.test/a")!)
        let resp302 = HTTPURLResponse(url: URL(string: "https://same.test/a")!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: nil)!
        var sameNextReq = URLRequest(url: URL(string: "https://same.test/b")!)
        sameNextReq.setValue("Bearer keep", forHTTPHeaderField: "Authorization")
        let returnedSame = await withCheckedContinuation { cont in
            sameOriginDelegate.urlSession(tmpSession, task: origTask, willPerformHTTPRedirection: resp302, newRequest: sameNextReq) { r in
                cont.resume(returning: r)
            }
        }
        #expect(returnedSame?.value(forHTTPHeaderField: "Authorization") == "Bearer keep")

        // Background download completion recovery via taskDescription when downloadByTaskID was lost
        let recoveredDest = FileManager.default.temporaryDirectory
            .appendingPathComponent("bg-recover-\(UUID().uuidString).bin")
        let srcTmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("bg-src-\(UUID().uuidString).bin")
        try Data("recovered-bytes".utf8).write(to: srcTmpFile)
        defer {
            try? FileManager.default.removeItem(at: recoveredDest)
            try? FileManager.default.removeItem(at: srcTmpFile)
        }

        let recoveryResultLock = BlazeLock<BlazeDownloadResult?>(nil)
        let recoveryDelegate = BlazeDefaultTrustDelegate(onBackgroundDownloadCompleted: { res in
            recoveryResultLock.setValue(res)
        })
        let bgHost = "bg-dl-\(UUID().uuidString).test"
        FixesMockURLProtocol.register(host: bgHost) { _ in
            .http(status: 200, headers: ["X-BG": "ok"], body: Data("ok".utf8))
        }
        defer { FixesMockURLProtocol.unregister(host: bgHost) }
        let dlCfg = URLSessionConfiguration.ephemeral
        dlCfg.protocolClasses = [FixesMockURLProtocol.self]
        let dlSession = URLSession(configuration: dlCfg, delegate: recoveryDelegate, delegateQueue: nil)
        defer { dlSession.invalidateAndCancel() }

        let bgDlTask = dlSession.downloadTask(with: URL(string: "https://\(bgHost)/file")!)
        bgDlTask.taskDescription = recoveredDest.absoluteString
        bgDlTask.resume()
        for _ in 0..<50 {
            if (bgDlTask.response as? HTTPURLResponse)?.statusCode == 200 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        if bgDlTask.response is HTTPURLResponse {
            recoveryDelegate.urlSession(dlSession, downloadTask: bgDlTask, didFinishDownloadingTo: srcTmpFile)
            #expect(recoveryResultLock.value?.fileURL == recoveredDest)
            #expect(try Data(contentsOf: recoveredDest) == Data("recovered-bytes".utf8))
        }

        // Custom BlazeNetworkTransport + Cache-Control (no-store, no-cache, max-age=0, max-age=0.02) + jsonDecodingOptions + cacheScope + type isolation
        let transportCallCount = BlazeLock(0)
        let stubTransport = StubTransport { req, _ in
            transportCallCount.withLock { $0 += 1 }
            let path = req.url?.path ?? ""
            let url = req.url ?? URL(string: "https://stub.test")!
            if path == "/no-store" {
                let r = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Cache-Control": "no-store"])!
                return (Data("{\"ok\":true}".utf8), r, nil)
            }
            if path == "/no-cache" {
                let r = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Cache-Control": "no-cache"])!
                return (Data("{\"ok\":true}".utf8), r, nil)
            }
            if path == "/max-age-zero" {
                let r = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Cache-Control": "max-age=0"])!
                return (Data("{\"ok\":true}".utf8), r, nil)
            }
            if path == "/max-age-short" {
                let r = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Cache-Control": "max-age=0.02"])!
                return (Data("{\"ok\":true}".utf8), r, nil)
            }
            if path == "/alt" {
                let r = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
                return (Data("{\"ok\":true,\"name\":\"blaze\"}".utf8), r, nil)
            }
            if path == "/date" {
                let r = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
                return (Data("{\"createdAt\":500}".utf8), r, nil)
            }
            let r = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
            return (Data("{\"ok\":true}".utf8), r, nil)
        }

        let transportClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://stub.test")!,
                defaultCachePolicy: .returnCacheDataElseLoad(maxAge: nil),
                responseCacheMemoryLimitBytes: 1024 * 64,
                responseCacheNamespace: "stub-\(UUID().uuidString)"
            ),
            transport: stubTransport,
            startNetworkMonitor: false
        )
        defer { transportClient.clearAllCaches() }

        _ = try await transportClient.request(BasicGetRequest(path: "/no-store"))
        _ = try await transportClient.request(BasicGetRequest(path: "/no-cache"))
        _ = try await transportClient.request(BasicGetRequest(path: "/max-age-zero"))
        #expect(transportClient.cachedResponseCount == 0)

        _ = try await transportClient.request(BasicGetRequest(path: "/max-age-short"))
        try await Task.sleep(for: .milliseconds(35))
        _ = try await transportClient.request(BasicGetRequest(path: "/max-age-short"))

        _ = try await transportClient.request(BasicGetRequest(path: "/alt", cacheScope: "s1"))
        let altDecoded = try await transportClient.request(AlternateGetRequest(path: "/alt", cacheScope: "s2"))
        #expect(altDecoded.name == "blaze")

        let customDate = try await transportClient.request(
            CustomDateGetRequest(path: "/date", jsonDecodingOptions: BlazeJSONDecodingOptions(dateDecodingStrategy: .secondsSince1970))
        )
        #expect(customDate.createdAt == Date(timeIntervalSince1970: 500))

        // Defensive executePipeline(.notModified) without cachedForRevalidation throws invalidResponse
        let dummy304Req = BasicGetRequest(path: "/304-orphan")
        let built304URLReq = try transportClient.buildURLRequest(dummy304Req)
        await #expect(throws: BlazeError.invalidResponse) {
            _ = try await transportClient.executePipeline(
                request: dummy304Req,
                baseURLRequest: built304URLReq,
                requestID: UUID(),
                initMs: 0,
                cacheKey: nil,
                cachePolicy: .networkOnly,
                allow304Override: true
            ) { req in
                let resp = HTTPURLResponse(url: req.url!, statusCode: 304, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data(), resp, nil)
            }
        }

        // Half-open probe release via 401 refresh, cancellation, and decoding failure in BlazeResilientExecutor
        let breakerForExec = BlazeCircuitBreaker(
            policy: BlazeCircuitBreakerPolicy(failureThreshold: 1, cooldownDuration: 0.05, failureStatusCodes: [500])
        )
        let authSpy = AuthRefreshSpy()
        let execMode = BlazeLock<Int>(0)
        let execTransport = StubTransport { req, _ in
            let mode = execMode.value
            let url = req.url!
            switch mode {
            case 0:
                return (Data(), HTTPURLResponse(url: url, statusCode: 500, httpVersion: "HTTP/1.1", headerFields: nil)!, nil)
            case 1:
                return (Data(), HTTPURLResponse(url: url, statusCode: 401, httpVersion: "HTTP/1.1", headerFields: nil)!, nil)
            case 2:
                throw URLError(.cancelled)
            default:
                return (Data("bad-json".utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!, nil)
            }
        }
        let probeClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://probe.test")!,
                authRefreshHandler: authSpy
            ),
            circuitBreaker: breakerForExec,
            transport: execTransport,
            startNetworkMonitor: false
        )
        await #expect(throws: BlazeError.self) {
            _ = try await probeClient.request(BasicGetRequest(path: "/trip"))
        }
        try await Task.sleep(for: .milliseconds(65))
        execMode.setValue(1)
        await #expect(throws: BlazeError.self) {
            _ = try await probeClient.request(BasicGetRequest(path: "/auth-401-probe"))
        }
        #expect(authSpy.count == 1)
        #expect(await breakerForExec.currentState(for: "probe.test") == .halfOpen)

        execMode.setValue(2)
        await #expect(throws: BlazeError.cancelled) {
            _ = try await probeClient.request(BasicGetRequest(path: "/cancel-probe"))
        }
        #expect(await breakerForExec.currentState(for: "probe.test") == .halfOpen)

        execMode.setValue(3)
        await #expect(throws: BlazeError.self) {
            _ = try await probeClient.request(BasicGetRequest(path: "/bad-json-closes"))
        }

        // Background session upload & download + executeDataTask/streamBytes rejection
        let bgClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://bg-only.test")!,
                backgroundSessionIdentifier: "com.blaze.test.bg.cov.\(UUID().uuidString)"
            ),
            startNetworkMonitor: false
        )
        await #expect(throws: BlazeError.self) {
            _ = try await bgClient.executeDataTask(
                URLRequest(url: URL(string: "https://bg-only.test/x")!),
                priority: .utility,
                progressHandler: { _ in }
            )
        }
        await #expect(throws: BlazeError.self) {
            for try await _ in bgClient.streamBytes(BasicGetRequest(path: "/sse")) {}
        }
        let bgDLHandle = bgClient.download(
            BasicGetRequest(path: "/file"),
            to: FileManager.default.temporaryDirectory.appendingPathComponent("bg-dl-\(UUID().uuidString).bin")
        )
        try await Task.sleep(for: .milliseconds(15))
        bgDLHandle.cancel()
        _ = try? await bgDLHandle.value
    }

    // MARK: - 5. Uploads (Compressed), Stale Cleanup, SSE Edge Parsing & Auto-Reconnect, WebSocket

    @Test("Compressed uploads, stale upload file cleanup, SSE parser edge cases, SSE autoReconnect, and live LoopbackWebSocketServer")
    func uploadsCleanupSSEAndWebSocketCoverage() async throws {
        let host = "uploads-sse-\(UUID().uuidString).test"
        let sseAttempts = BlazeLock(0)
        let seenLastEventID = BlazeLock<String?>(nil)

        FixesMockURLProtocol.register(host: host) { req in
            let path = req.url?.path ?? ""
            if path == "/up-br" {
                let ok = req.value(forHTTPHeaderField: "Content-Encoding") == "br"
                return .http(status: 200, headers: ["Content-Type": "application/json"], body: Data("{\"ok\":\(ok)}".utf8))
            }
            if path == "/sse-bad-ct" {
                return .http(status: 200, headers: ["Content-Type": "application/json"], body: Data("{}".utf8))
            }
            if path == "/sse-400" {
                return .http(status: 400, headers: ["Content-Type": "text/event-stream"], body: Data())
            }
            if path == "/sse-reconnect" {
                let n = sseAttempts.withLock { c -> Int in c += 1; return c }
                if let lastID = req.value(forHTTPHeaderField: "Last-Event-ID") {
                    seenLastEventID.setValue(lastID)
                }
                if n == 1 {
                    return .http(
                        status: 200,
                        headers: ["Content-Type": "text/event-stream"],
                        body: Data(),
                        chunks: [Data("id: evt-1\nretry: 15\ndata: first".utf8)]
                    )
                }
                if n == 2 {
                    return .http(status: 503, headers: ["Content-Type": "text/event-stream"], body: Data())
                }
                return .http(
                    status: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    body: Data("id: evt-2\ndata: second\n\n".utf8)
                )
            }
            return .http(status: 200, headers: ["Content-Type": "application/json"], body: Data("{\"ok\":true}".utf8))
        }
        defer { FixesMockURLProtocol.unregister(host: host) }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                protocolClasses: [FixesMockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        // Pre-cancelled enqueue, upload & download cover `if cancelToken.isCancelled`
        let preEnq = client.enqueue(BasicGetRequest(path: "/ok"))
        preEnq.cancel()
        _ = try? await preEnq.value
        let preUp = client.upload(UploadBodyRequest(path: "/up-br", body: .data(Data("x".utf8)), compressBody: true))
        preUp.cancel()
        _ = try? await preUp.value
        let preDL = client.download(BasicGetRequest(path: "/ok"), to: FileManager.default.temporaryDirectory.appendingPathComponent("pre-\(UUID().uuidString)"))
        preDL.cancel()
        _ = try? await preDL.value

        // Compressed uploads: .fileURL, .multipartParts, .data
        let rawFile = FileManager.default.temporaryDirectory.appendingPathComponent("up-raw-\(UUID().uuidString).txt")
        try Data(String(repeating: "compress-me-", count: 20).utf8).write(to: rawFile)
        defer { try? FileManager.default.removeItem(at: rawFile) }

        let fileCompRes = try await client.upload(
            UploadBodyRequest(path: "/up-br", body: .fileURL(rawFile), contentType: .octetStream, compressBody: true)
        ).value
        #expect(fileCompRes.value.ok == true)

        let mpCompRes = try await client.upload(
            UploadBodyRequest(
                path: "/up-br",
                body: .multipartParts([BlazeMultipartPart(name: "p", data: Data("hello".utf8))]),
                contentType: .multipartFormData(),
                compressBody: true
            )
        ).value
        #expect(mpCompRes.value.ok == true)

        let dataCompRes = try await client.upload(
            UploadBodyRequest(path: "/up-br", body: .data(Data("payload".utf8)), contentType: .octetStream, compressBody: true)
        ).value
        #expect(dataCompRes.value.ok == true)

        // Stale temp file cleanup + missing directory path
        let staleTemp = FileManager.default.temporaryDirectory.appendingPathComponent("blaze-upload-stale-\(UUID().uuidString).tmp")
        try Data("old".utf8).write(to: staleTemp)
        try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: staleTemp.path)
        let removedCount = client.cleanupStaleTemporaryUploadFiles(olderThan: 60)
        #expect(removedCount >= 1)
        #expect(!FileManager.default.fileExists(atPath: staleTemp.path))
        let missingDir = FileManager.default.temporaryDirectory.appendingPathComponent("no-such-dir-\(UUID().uuidString)")
        #expect(client.cleanupStaleTemporaryUploadFiles(olderThan: 60, in: missingDir) == 0)

        // SSE Content-Type mismatch -> BlazeError.invalidResponse
        await #expect(throws: BlazeError.invalidResponse) {
            for try await _ in client.streamSSE(BasicGetRequest(path: "/sse-bad-ct")) {}
        }

        // SSE auto-reconnect with Last-Event-ID + 503 retry + parser.finish()
        var sseEvents: [BlazeSSEEvent] = []
        for try await ev in client.streamSSE(
            BasicGetRequest(path: "/sse-reconnect"),
            autoReconnect: true,
            maxReconnectAttempts: 2
        ) {
            sseEvents.append(ev)
        }
        #expect(sseEvents.map(\.data) == ["first", "second"])
        #expect(seenLastEventID.value == "evt-1")

        // SSE non-retryable 400 terminates even with autoReconnect = true
        await #expect(throws: BlazeError.self) {
            for try await _ in client.streamSSE(
                BasicGetRequest(path: "/sse-400"),
                autoReconnect: true,
                maxReconnectAttempts: 2
            ) {}
        }

        // SSE cancellation during reconnect sleep
        let cancelSSE = Task {
            for try await _ in client.streamSSE(
                BasicGetRequest(path: "/sse-reconnect"),
                autoReconnect: true,
                maxReconnectAttempts: 5
            ) {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        try await Task.sleep(for: .milliseconds(25))
        cancelSSE.cancel()
        _ = try? await cancelSSE.value

        // Direct BlazeSSEParser UTF-8 BOM, split multi-byte UTF-8 (2/3/4 byte), invalid lead byte, and split \r\n
        var parser = BlazeSSEParser()
        #expect(try parser.feed(Data([0xEF])).isEmpty)
        #expect(try parser.feed(Data([0xBB])).isEmpty)
        #expect(try parser.feed(Data([0xBF])).isEmpty)
        #expect(try parser.feed(Data("data: ".utf8) + Data([0xF0, 0x9F])).isEmpty)
        #expect(try parser.feed(Data([0x9A, 0x80]) + Data([0xC3])).isEmpty)
        #expect(try parser.feed(Data([0xBC]) + Data([0xE2, 0x82])).isEmpty)
        let evs = try parser.feed(Data([0xAC]) + Data("\r".utf8))
        #expect(evs.isEmpty)
        let flushed = try parser.feed(Data("\n\n".utf8))
        #expect(flushed.first?.data == "🚀ü€")

        var parser2 = BlazeSSEParser()
        #expect(try parser2.feed(Data([0xFF])).isEmpty)
        #expect(parser2.finish().isEmpty)

        // Live LoopbackWebSocketServer: 401 -> authRefresh -> connect -> subprotocol -> buffered flush -> ping -> closeCode
        let wsServer = try LoopbackWebSocketServer(failFirstWith401: true)
        defer { wsServer.stop() }
        let wsAuthSpy = AuthRefreshSpy()
        let wsConfig = BlazeWebSocketConfiguration(
            url: wsServer.wsURL,
            subprotocols: ["chat.v1"],
            pingInterval: 0.04,
            autoReconnect: true,
            maxReconnectAttempts: 2,
            reconnectBaseDelay: 0.05,
            waitForConnectivityBeforeReconnect: false,
            maxBufferedOutboundMessages: 2,
            enableGlobalUserAgent: false,
            authRefreshHandler: wsAuthSpy
        )
        let wsClient = BlazeWebSocketClient(configuration: wsConfig)
        #expect(await wsClient.connectionState == .disconnected)
        #expect(await wsClient.closeCode == nil)

        try await wsClient.send(text: "kept-text")
        try await wsClient.send(data: Data("kept-data".utf8))
        await #expect(throws: BlazeError.self) {
            try await wsClient.send(text: "overflow-rejected")
        }

        let stateStream = await wsClient.stateUpdates()
        let msgStream = await wsClient.messages()
        let statesLock = BlazeLock<[BlazeWebSocketState]>([])
        let msgsLock = BlazeLock<[BlazeWebSocketMessage]>([])

        let stateWatcher = Task {
            for await state in stateStream {
                statesLock.withLock { $0.append(state) }
            }
        }
        let msgWatcher = Task {
            do {
                for try await msg in msgStream {
                    msgsLock.withLock { $0.append(msg) }
                }
            } catch {}
        }

        await wsClient.connect()
        for _ in 0..<80 {
            if statesLock.value.contains(where: { if case .connected = $0 { return true }; return false }) {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(wsAuthSpy.count == 1)
        #expect(statesLock.value.contains(.connected(negotiatedProtocol: "chat.v1")))

        try await Task.sleep(for: .milliseconds(180))
        _ = await wsClient.closeCode
        await wsClient.disconnect(code: .normalClosure, reason: nil)
        stateWatcher.cancel()
        await msgWatcher.value
    }

    // MARK: - 6. BlazeCDNClient, Prefetcher Cancel & BlazeImageView

    @Test("BlazeCDNClient cacheKeyProvider, downsampleToTargetSize, loadMP4 non-disk, prefetcher cancelAll & BlazeImage onFailure")
    func cdnFixesAndCoverage() async throws {
        let host = "cdn-fix-\(UUID().uuidString).test"
        let pngData = Self.makeTestImageData(size: CGSize(width: 40, height: 40))

        FixesMockURLProtocol.register(host: host) { req in
            let path = req.url?.path ?? ""
            if path.contains("/slow") {
                return .http(status: 200, headers: ["Content-Type": "application/pdf"], body: Data("%PDF".utf8), delay: 0.4)
            }
            if path.contains("/fail") {
                return .http(status: 500, headers: [:], body: Data())
            }
            if path.hasSuffix(".pdf") {
                return .http(status: 200, headers: ["Content-Type": "application/pdf", "ETag": "\"d1\""], body: Data("%PDF-1.7\nDOC\n".utf8))
            }
            if path.hasSuffix(".mp3") {
                return .http(status: 200, headers: ["Content-Type": "audio/mpeg"], body: Data("ID3".utf8))
            }
            if path.hasSuffix(".mp4") {
                return .http(status: 200, headers: ["Content-Type": "video/mp4"], body: Data("ftyp".utf8))
            }
            return .http(status: 200, headers: ["Content-Type": "image/png"], body: pngData)
        }
        defer { FixesMockURLProtocol.unregister(host: host) }

        let ns = "cdn-fix-\(UUID().uuidString)"
        let cfg = BlazeCDNConfiguration(
            baseURL: URL(string: "https://\(host)")!,
            bucketPolicy: .default,
            defaultCachePolicy: .returnCacheDataElseLoad(maxAge: nil),
            diskCacheNamespace: ns,
            cacheKeyProvider: { url in
                var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
                let items = comps?.queryItems?.filter { $0.name != "sig" }
                comps?.queryItems = items
                return comps?.string ?? url.absoluteString
            },
            disableHTTP3OnSimulator: true,
            memoryCacheSizeLimitBytes: 8 * 1024 * 1024,
            diskCacheSizeLimitBytes: 16 * 1024 * 1024,
            maxConcurrentPrefetches: 2,
            protocolClasses: [FixesMockURLProtocol.self]
        )
        let cdn = BlazeCDNClient(configuration: cfg, startNetworkMonitor: false)
        defer { cdn.clearCaches() }

        #expect(BlazeImageFormat.preferred(forMajorOSVersion: 17) == .webp)
        #expect(BlazeImageFormat.preferred(forMajorOSVersion: 18) == .avif)

        let imgReq = BlazeCDNImageRequest(
            path: "/avatar.png",
            targetPixelSize: CGSize(width: 20, height: 20),
            downsampleToTargetSize: true,
            query: BlazeQueryBuilder().adding("sig", "one")
        )
        let imgRes = try await cdn.loadImage(imgReq)
        #expect(imgRes.image.size.width > 0)

        let imgReq2 = BlazeCDNImageRequest(
            path: "/avatar.png",
            targetPixelSize: CGSize(width: 20, height: 20),
            downsampleToTargetSize: false,
            query: BlazeQueryBuilder().adding("sig", "two")
        )
        _ = try await cdn.loadImage(imgReq2)

        let streamMP4 = try await cdn.loadMP4(BlazeMP4AssetRequest(path: "/clip.mp4"), downloadToDisk: false)
        #expect(streamMP4.localURL == nil)

        let doc1 = try await cdn.loadDocument(
            BlazeDocumentRequest(
                path: "/guide.pdf",
                documentType: .pdf,
                query: BlazeQueryBuilder().adding("sig", "alpha"),
                cachePolicy: .returnCacheDataElseLoad(maxAge: nil)
            )
        )
        #expect(doc1.isCacheHit == false)
        let doc2 = try await cdn.loadDocument(
            BlazeDocumentRequest(
                path: "/guide.pdf",
                documentType: .pdf,
                query: BlazeQueryBuilder().adding("sig", "beta"),
                cachePolicy: .returnCacheDataElseLoad(maxAge: nil)
            )
        )
        #expect(doc2.isCacheHit == true)

        var badURLReq = URLRequest(url: URL(string: "https://\(host)/missing")!)
        badURLReq.url = nil
        await #expect(throws: BlazeError.self) {
            _ = try await cdn.fetchAndCacheBinaryToDisk(
                urlRequest: badURLReq,
                fileExtension: "bin",
                cachePolicy: .reloadIgnoringCache,
                priority: .utility
            )
        }

        let cancelDLTask = Task<BlazeDocumentResult, Error> {
            try await cdn.loadDocument(BlazeDocumentRequest(path: "/slow.pdf", documentType: .pdf, cachePolicy: .reloadIgnoringCache))
        }
        try await Task.sleep(for: .milliseconds(30))
        cancelDLTask.cancel()
        _ = try? await cancelDLTask.value

        let preCancelDL = Task<BlazeDocumentResult, Error> {
            try await cdn.loadDocument(BlazeDocumentRequest(path: "/guide.pdf", documentType: .pdf))
        }
        preCancelDL.cancel()
        _ = try? await preCancelDL.value

        try? FileManager.default.removeItem(at: cdn.diskCacheDirectory)
        #expect(cdn.binaryDiskCacheUsageBytes() == 0)

        let prefetcher = BlazeMediaPrefetchManager(client: cdn)
        let batchTask = Task {
            await prefetcher.prefetch([
                .mp4(BlazeMP4AssetRequest(path: "/slow.mp4")),
                .mp3(BlazeMP3AssetRequest(path: "/slow.mp3")),
                .document(BlazeDocumentRequest(path: "/slow.pdf", documentType: .pdf))
            ])
        }
        try await Task.sleep(for: .milliseconds(25))
        await prefetcher.cancelAllPrefetches()
        _ = await batchTask.value

        let failedOnView = BlazeLock(false)
        let retainedWindowLock = BlazeLock<UIWindow?>(nil)
        let retainedVCLock = BlazeLock<[UIViewController]>([])
        await MainActor.run {
            let view = BlazeImage(
                client: cdn,
                path: "/fail.png",
                onFailure: { _ in
                    failedOnView.setValue(true)
                }
            ) {
                Color.clear
            }
            let hostVC = UIHostingController(rootView: view)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 80, height: 80))
            window.rootViewController = hostVC
            window.makeKeyAndVisible()
            hostVC.view.setNeedsLayout()
            hostVC.view.layoutIfNeeded()
            retainedVCLock.setValue([hostVC])
            retainedWindowLock.setValue(window)
        }
        defer {
            Task { @MainActor in
                retainedWindowLock.value?.isHidden = true
                retainedWindowLock.setValue(nil)
                retainedVCLock.setValue([])
            }
        }
        for _ in 0..<80 {
            if failedOnView.value { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(failedOnView.value == true)
    }

    // MARK: - 7. Exhaustive Edge-Case Branch Coverage

    @Test("Remaining edge-case branches across Parsing, Query, ContentType, Cache, Resilience, WebSocket, and CDN")
    func remainingEdgeCaseBranches() async throws {
        // 1. BlazeDateFormatterBox non-copying fallback + BlazeBrotliCodec finalize limit
        let nonCopying = NonCopyingDateFormatter()
        let box = BlazeDateFormatterBox(nonCopying)
        #expect(box.makeFormatter() === nonCopying)

        let bigPlain = Data(repeating: 0x42, count: 80_000)
        let bigCompressed = try BlazeBrotliCodec.compress(bigPlain)
        #expect(throws: BlazeError.self) {
            _ = try BlazeBrotliCodec.decompress(bigCompressed, maxDecompressedSize: 70_000)
        }

        // 2. BlazeQueryBuilder sortedQueryItems duplicate flags/value + trailing slash on empty relative path + resolveURL fallback
        let dupBuilder = BlazeQueryBuilder().addingFlag("dup").addingFlag("dup").adding("dup", "a")
        #expect(dupBuilder.sortedQueryItems.map(\.value) == [nil, nil, "a"])
        let dupRevBuilder = BlazeQueryBuilder().adding("dup", "a").addingFlag("dup")
        #expect(dupRevBuilder.sortedQueryItems.map(\.value) == [nil, "a"])

        let trailingURL = try BlazeQueryBuilder().buildURL(
            baseURL: URL(string: "https://api.test/v1/")!,
            relativePath: ""
        )
        #expect(trailingURL.absoluteString == "https://api.test/v1/")

        var badComps = URLComponents()
        badComps.scheme = "https"
        badComps.host = "h"
        badComps.path = "no-slash"
        let fallbackURL = URL(string: "https://fallback.test")!
        #expect(BlazeQueryBuilder.resolveURL(from: badComps, fallback: fallbackURL) == fallbackURL)

        // 3. BlazeContentType formFields on JSON, encodable nil (NSNull), invalid URL InputStream in multipart
        let jsonFromForm = try BlazeJSONBodyEncoder().encode(.formFields([("k", "1"), ("k", "2")]))
        let jsonDict = try JSONDecoder().decode([String: String].self, from: jsonFromForm)
        #expect(jsonDict["k"] == "2")

        let formNilEncoded = try BlazeFormURLEncodedBodyEncoder().encode(.encodable(NilEncodingFormModel()))
        #expect(String(data: formNilEncoded, encoding: .utf8) == "present=value")

        #expect(throws: BlazeError.self) {
            _ = try BlazeMultipartBodyEncoder().encodeToTemporaryFile(
                .multipartParts([BlazeMultipartPart(name: "x", fileURL: URL(string: "https://invalid.test/file")!)])
            )
        }

        // 4. BlazeInterceptor sanitizeURLComponents fallback + BlazeUserAgentProvider empty Bundle fallback
        var sanitizeComps = URLComponents()
        sanitizeComps.scheme = "https"
        sanitizeComps.host = "example.com"
        sanitizeComps.path = "no-leading-slash"
        #expect(BlazeInterceptorRequestContext.sanitizeURLComponents(sanitizeComps) == "no-leading-slash")

        let bundleURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("empty-bundle-\(UUID().uuidString).bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bundleURL) }
        try Data("<plist version=\"1.0\"><dict/></plist>".utf8)
            .write(to: bundleURL.appendingPathComponent("Info.plist"))
        if let emptyBundle = Bundle(url: bundleURL) {
            let meta = BlazeUserAgentProvider.makeSystemMetadata(from: emptyBundle)
            #expect(meta.bundleAppVersion == "1.0.0")
            #expect(meta.bundleBuildVersion == "1")
        }

        // 5. BlazeAPIDiskCache resolveCacheRoot, "..." namespace, short AES key, missing directory & broken symlink pruning
        let tmpFallback = FileManager.default.temporaryDirectory
        #expect(BlazeAPIDiskCache.resolveCacheRoot(preferred: [], fallback: tmpFallback) == tmpFallback)

        let dotDiskCache = BlazeAPIDiskCache(namespace: "...", maxBytes: 120)
        defer { try? FileManager.default.removeItem(at: dotDiskCache.directory) }
        #expect(dotDiskCache.directory.lastPathComponent == "default")

        let shortKeyCache = BlazeAPIDiskCache(
            namespace: "short-key-\(UUID().uuidString)",
            maxBytes: 120,
            encryptionKey: SymmetricKey(data: Data([1, 2, 3]))
        )
        defer { try? FileManager.default.removeItem(at: shortKeyCache.directory) }
        let sampleEntry = BlazeCachedAPIResponse(
            data: Data("{\"ok\":true}".utf8),
            statusCode: 200,
            headers: BlazeHeaders(),
            url: URL(string: "https://api.test/ok"),
            cachedAt: Date(),
            etag: nil,
            lastModified: nil
        )
        shortKeyCache.store(sampleEntry, for: "k")
        #expect(shortKeyCache.entryCount == 0)

        dotDiskCache.store(sampleEntry, for: "keep")
        let keepDat = dotDiskCache.directory.appendingPathComponent("orphan-new.dat")
        try Data(repeating: 0x5A, count: 140).write(to: keepDat)
        let brokenDat = dotDiskCache.directory.appendingPathComponent("broken.dat")
        try FileManager.default.createSymbolicLink(
            at: brokenDat,
            withDestinationURL: URL(fileURLWithPath: "/nonexistent/blaze-target-\(UUID().uuidString)")
        )
        let oldestDat = dotDiskCache.directory.appendingPathComponent("oldest.dat")
        try Data(repeating: 0x5B, count: 40).write(to: oldestDat)
        try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: oldestDat.path)
        dotDiskCache.pruneIfNeeded(excluding: keepDat)

        try? FileManager.default.removeItem(at: dotDiskCache.directory)
        #expect(dotDiskCache.entryCount == 0)
        dotDiskCache.pruneIfNeeded(excluding: keepDat)

        // 6. BlazeRuntimeSupport & BlazeClient hostless/cache/204/205/nil-URL branches
        var nilURLReq = URLRequest(url: fallbackURL)
        nilURLReq.url = nil
        let fileBase = URL(string: "file:///api/resource")!
        let resolvedNilEndpoint = BlazeRuntimeSupport.targetEndpoint(for: nilURLReq, fallbackBaseURL: fileBase)
        #expect(resolvedNilEndpoint.host.isEmpty)
        #expect(BlazeRuntimeSupport.unwrapData(nil).isEmpty)
        #expect(BlazeRuntimeSupport.unwrapData(Data([9])) == Data([9]))
        #expect(BlazeRuntimeSupport.resolvesHTTP3Capable(enableHTTP3: true, disableHTTP3OnSimulator: false, protocolClasses: nil) == true)
        #expect(BlazeRuntimeSupport.resolvesHTTP3Capable(enableHTTP3: true, disableHTTP3OnSimulator: true, protocolClasses: nil) == false)
        #expect(BlazeRuntimeSupport.resolvesHTTP3Capable(enableHTTP3: true, disableHTTP3OnSimulator: true, protocolClasses: []) == false)
        #expect(BlazeRuntimeSupport.resolvesHTTP3Capable(enableHTTP3: true, disableHTTP3OnSimulator: true, protocolClasses: [FixesMockURLProtocol.self]) == true)

        let failFileHostClient = BlazeClient(
            configuration: BlazeConfiguration(baseURL: URL(string: "file:///local")!),
            startNetworkMonitor: false
        )
        await #expect(throws: BlazeError.self) {
            _ = try await failFileHostClient.request(UploadBodyRequest(path: "bad path with spaces %", body: .text("x")))
        }

        let cacheHost = "cache-fresh-\(UUID().uuidString).test"
        FixesMockURLProtocol.register(host: cacheHost) { req in
            let path = req.url?.path ?? ""
            if path == "/no-cache" {
                return .http(status: 200, headers: ["Cache-Control": "no-cache", "ETag": "\"nc\""], body: Data("{\"ok\":true}".utf8))
            }
            if path == "/max-age-zero" {
                return .http(status: 200, headers: ["Cache-Control": "max-age=0", "ETag": "\"mz\""], body: Data("{\"ok\":true}".utf8))
            }
            if path == "/empty-204" {
                return .http(status: 204, headers: [:], body: Data("ignored".utf8))
            }
            if path == "/empty-205" {
                return .http(status: 205, headers: [:], body: Data("ignored".utf8))
            }
            return .http(status: 200, headers: [:], body: Data("{\"ok\":true}".utf8))
        }
        defer { FixesMockURLProtocol.unregister(host: cacheHost) }

        let cacheClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(cacheHost)")!,
                defaultCachePolicy: .revalidateETag,
                responseCacheMemoryLimitBytes: 1024 * 64,
                responseCacheNamespace: "fresh-\(UUID().uuidString)",
                protocolClasses: [FixesMockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        defer { cacheClient.clearAllCaches() }

        var reqWithHeaders = BasicGetRequest(path: "/no-cache")
        reqWithHeaders.headers = ["X-Variant": "1"]
        reqWithHeaders.cachePolicy = .revalidateETag
        _ = try await cacheClient.request(reqWithHeaders)
        reqWithHeaders.cachePolicy = .returnCacheDataElseLoad(maxAge: nil)
        _ = try await cacheClient.request(reqWithHeaders)

        var maxAgeZeroReq = BasicGetRequest(path: "/max-age-zero")
        maxAgeZeroReq.cachePolicy = .revalidateETag
        _ = try await cacheClient.request(maxAgeZeroReq)
        maxAgeZeroReq.cachePolicy = .returnCacheDataElseLoad(maxAge: nil)
        _ = try await cacheClient.request(maxAgeZeroReq)

        struct Empty204Request: BlazeRequest {
            typealias Response = BlazeEmptyResponse
            let method: BlazeHTTPMethod = .get
            let path: String
        }
        _ = try await cacheClient.request(Empty204Request(path: "/empty-204"))
        _ = try await cacheClient.request(Empty204Request(path: "/empty-205"))

        await #expect(throws: BlazeError.self) {
            _ = try await cacheClient.executePipeline(
                request: BasicGetRequest(path: "/nil-url"),
                baseURLRequest: nilURLReq,
                requestID: UUID(),
                initMs: 0,
                cacheKey: nil,
                cachePolicy: .networkOnly
            ) { _ in
                throw URLError(.badURL)
            }
        }

        // 7. BlazeClient+Transfers: broken upload symlink, valid plist resumeData, post-adapt cancel & SSE retry sleep cancel
        let staleDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("blaze-stale-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staleDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staleDir) }
        try FileManager.default.createSymbolicLink(
            at: staleDir.appendingPathComponent("blaze-upload-broken"),
            withDestinationURL: URL(fileURLWithPath: "/nonexistent/upload-target-\(UUID().uuidString)")
        )
        #expect(cacheClient.cleanupStaleTemporaryUploadFiles(olderThan: 60, in: staleDir) == 0)

        // Valid & invalid plist resumeData reaching isValidResumeData before cancellation
        let resumeDict: [String: Any] = ["NSURLSessionDownloadURL": "https://\(cacheHost)/empty-204"]
        let plistResumeData = try PropertyListSerialization.data(fromPropertyList: resumeDict, format: .binary, options: 0)
        let resumeDest = FileManager.default.temporaryDirectory.appendingPathComponent("resume-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: resumeDest) }
        let resumeDL = cacheClient.download(BasicGetRequest(path: "/empty-204"), to: resumeDest, resumeData: plistResumeData)
        try await Task.sleep(for: .milliseconds(10))
        resumeDL.cancel()
        _ = try? await resumeDL.value

        let otherPlist = try PropertyListSerialization.data(fromPropertyList: ["foo": "bar"], format: .binary, options: 0)
        let invalidResumeDL = cacheClient.download(BasicGetRequest(path: "/empty-204"), to: resumeDest, resumeData: otherPlist)
        try await Task.sleep(for: .milliseconds(10))
        invalidResumeDL.cancel()
        _ = try? await invalidResumeDL.value

        // Real TCP loopback upload so URLSessionUploadTask emits didSendBodyData progress (lines 78-80)
        let uploadServer = try LoopbackRedirectServer { _, _ in
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"ok\":true}"
        }
        defer { uploadServer.stop() }
        let uploadClient = BlazeClient(
            configuration: BlazeConfiguration(baseURL: URL(string: "http://127.0.0.1:\(uploadServer.port)")!),
            startNetworkMonitor: false
        )
        let uploadHandle = uploadClient.upload(
            UploadBodyRequest(path: "/up-real", body: .data(Data(repeating: 0x55, count: 4096)), contentType: .octetStream)
        )
        let uploadedProgress = BlazeLock<[BlazeTransferProgress]>([])
        let progWatcher = Task {
            for await p in uploadHandle.progress {
                uploadedProgress.withLock { $0.append(p) }
            }
        }
        let realUploadResp = try await uploadHandle.value
        #expect(realUploadResp.value.ok == true)
        await progWatcher.value

        // BlazeRuntimeSupport diskEntrySize/diskEntryAttributes nil fallbacks
        let nonexistentFile = FileManager.default.temporaryDirectory.appendingPathComponent("nonexistent-\(UUID().uuidString).dat")
        #expect(BlazeRuntimeSupport.diskEntrySize(for: nonexistentFile) == 0)
        let missingAttrs = BlazeRuntimeSupport.diskEntryAttributes(for: nonexistentFile)
        #expect(missingAttrs.size == 0)
        #expect(missingAttrs.modifiedAt == .distantPast)
        #expect(BlazeRuntimeSupport.targetEndpoint(for: nil, fallbackBaseURL: fallbackURL).url == fallbackURL)
        let hostlessClient = BlazeClient(
            configuration: BlazeConfiguration(baseURL: URL(string: "urn:blaze:local")!),
            startNetworkMonitor: false
        )
        await #expect(throws: BlazeError.self) {
            _ = try await hostlessClient.request(BasicGetRequest(path: "bad path %"))
        }

        let adaptHost = "adapt-cancel-\(UUID().uuidString).test"
        FixesMockURLProtocol.register(host: adaptHost) { _ in
            .http(status: 200, headers: ["Content-Type": "text/event-stream"], body: Data(), chunks: [Data("retry: 800\ndata: one\n\n".utf8)])
        }
        defer { FixesMockURLProtocol.unregister(host: adaptHost) }

        let cancelCallbackLock = BlazeLock<(@Sendable () -> Void)?>(nil)
        let adaptCancelClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(adaptHost)")!,
                protocolClasses: [FixesMockURLProtocol.self],
                requestAdapters: [DelayingHookAdapter {
                    cancelCallbackLock.value?()
                }]
            ),
            startNetworkMonitor: false
        )
        let postAdaptTask = Task {
            try await Task.sleep(for: .milliseconds(5))
            for try await _ in adaptCancelClient.streamBytes(BasicGetRequest(path: "/sse")) {}
        }
        cancelCallbackLock.setValue { postAdaptTask.cancel() }
        _ = try? await postAdaptTask.value
        cancelCallbackLock.setValue(nil)

        let preCancelClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(adaptHost)")!,
                protocolClasses: [FixesMockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        for _ in 0..<25 {
            let immediateStream = preCancelClient.streamBytes(BasicGetRequest(path: "/sse"))
            let immediateTask = Task {
                for try await _ in immediateStream {}
            }
            immediateTask.cancel()
            _ = try? await immediateTask.value
        }

        let sseSleepTask = Task {
            for try await _ in preCancelClient.streamSSE(
                BasicGetRequest(path: "/sse"),
                autoReconnect: true,
                maxReconnectAttempts: 3
            ) {}
        }
        try await Task.sleep(for: .milliseconds(35))
        sseSleepTask.cancel()
        _ = try? await sseSleepTask.value

        // BlazeHeaders multi-value subscript getter + cancelled BlazeClient.executePipeline
        var multiHeaders = BlazeHeaders()
        multiHeaders.add("X-Multi", value: "a")
        multiHeaders.add("X-Multi", value: "b")
        #expect(multiHeaders["X-Multi"] == "a, b")

        let cancelledPipelineTask = Task {
            while !Task.isCancelled { await Task.yield() }
            return try await cacheClient.executePipeline(
                request: BasicGetRequest(path: "/ok"),
                baseURLRequest: URLRequest(url: URL(string: "https://\(cacheHost)/ok")!),
                requestID: UUID(),
                initMs: 0,
                cacheKey: nil,
                cachePolicy: .networkOnly
            ) { _ in
                throw CancellationError()
            }
        }
        cancelledPipelineTask.cancel()
        _ = try? await cancelledPipelineTask.value

        // streamSSE retry: 0 with consumer break -> exits while !Task.isCancelled cleanly
        let sseRetryZeroHost = "sse-r0-\(UUID().uuidString).test"
        FixesMockURLProtocol.register(host: sseRetryZeroHost) { _ in
            .http(status: 200, headers: ["Content-Type": "text/event-stream"], body: Data("retry: 0\ndata: ping\n\n".utf8))
        }
        defer { FixesMockURLProtocol.unregister(host: sseRetryZeroHost) }
        let sseRetryZeroClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(sseRetryZeroHost)")!,
                protocolClasses: [FixesMockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        let r0Task = Task {
            for try await _ in sseRetryZeroClient.streamSSE(
                BasicGetRequest(path: "/sse"),
                autoReconnect: true,
                maxReconnectAttempts: 5
            ) {
                break
            }
        }
        _ = try? await r0Task.value

        // 8. Resilience, ConnectivityWaiter, Coalescer & AuthRefreshCoordinator pre-attach cancellation coverage
        let cancelledWaiterTask = Task {
            while !Task.isCancelled { await Task.yield() }
            try await BlazeConnectivityWaiter.waitUntilReachable(timeout: 0.2, startMonitor: false)
        }
        cancelledWaiterTask.cancel()
        _ = try? await cancelledWaiterTask.value

        let zeroTimeoutCancelTask = Task {
            while !Task.isCancelled { await Task.yield() }
            try await BlazeConnectivityWaiter.waitUntilReachable(timeout: 0, startMonitor: false)
        }
        zeroTimeoutCancelTask.cancel()
        _ = try? await zeroTimeoutCancelTask.value
        for _ in 0..<15 {
            let t = Task {
                try await BlazeConnectivityWaiter.waitUntilReachable(timeout: 0.0001, startMonitor: true)
            }
            _ = try? await t.value
        }

        let rateLimiter = BlazeRateLimiter(
            policy: BlazeRateLimiterPolicy(maxConcurrentRequestsPerHost: 1, maxRequestsPerWindow: 1, windowDuration: 0.06)
        )
        await rateLimiter.release(host: "unused.test")
        try await rateLimiter.acquire(host: "w.test")
        await rateLimiter.release(host: "w.test")
        try await rateLimiter.acquire(host: "w.test")
        await rateLimiter.release(host: "w.test")

        try await rateLimiter.acquire(host: "c.test")
        for idx in 0..<45 {
            let delayUs = (idx % 15) * 50
            let waiter = Task {
                try await rateLimiter.acquire(host: "c.test")
            }
            if delayUs > 0 { try? await Task.sleep(for: .microseconds(delayUs)) }
            waiter.cancel()
            _ = try? await waiter.value
        }
        await rateLimiter.release(host: "c.test")

        let coalescer = BlazeInFlightCoalescer()
        for idx in 0..<50 {
            let key = "tight-race-\(idx % 5)"
            let delayUs = (idx % 10) * 60
            let t = Task {
                try await coalescer.run(key: key) {
                    try await Task.sleep(for: .microseconds(300))
                    return idx
                }
            }
            if delayUs > 0 { try? await Task.sleep(for: .microseconds(delayUs)) }
            t.cancel()
            _ = try? await t.value
        }

        // streamSSE loop cancellation swept across microsecond boundaries to cover post-sleep Task.isCancelled exit
        for idx in 0..<25 {
            let delayMs = (idx % 5) * 4 + 2
            let sseTask = Task {
                for try await _ in preCancelClient.streamSSE(
                    BasicGetRequest(path: "/sse"),
                    autoReconnect: true,
                    maxReconnectAttempts: 3
                ) {}
            }
            try await Task.sleep(for: .milliseconds(delayMs))
            sseTask.cancel()
            _ = try? await sseTask.value
        }

        let authCoordinator = BlazeAuthRefreshCoordinator()
        let authSpy = AuthRefreshSpy()
        try await authCoordinator.refreshIfNeeded(using: authSpy, seenGeneration: nil)
        try await authCoordinator.refreshIfNeeded(using: authSpy, seenGeneration: 0)
        #expect(authSpy.count == 1)

        // 9. BlazeWebSocketClient performReconnectStep, handleDelegateOpen, sendPingSafely timeout/cancel race & BlazeSSEParser trailing UTF-8
        var sseParser = BlazeSSEParser()
        #expect(try sseParser.feed(Data([0x80, 0x80, 0x80])).isEmpty)
        let idEvents = try sseParser.feed(Data("id: first\ndata: a\n\nid:\ndata: b\n\n".utf8))
        #expect(idEvents.map(\.id) == ["first", nil])

        let pingBox = BlazePingContinuationBox()
        pingBox.resume(didFail: true)
        let pingAttached = await withCheckedContinuation { cont in
            if !pingBox.attach(cont) {
                cont.resume(returning: false)
            }
        }
        #expect(pingAttached == false)

        let dummyWSSession = URLSession(configuration: .ephemeral)
        defer { dummyWSSession.invalidateAndCancel() }
        let dummyWSTask = dummyWSSession.webSocketTask(with: URL(string: "ws://127.0.0.1:9/socket")!)
        for idx in 0..<40 {
            let delayUs = (idx % 8) * 30
            let pt = Task {
                await BlazeWebSocketClient.sendPingSafely(dummyWSTask, timeout: 0)
            }
            if delayUs > 0 { try? await Task.sleep(for: .microseconds(delayUs)) }
            pt.cancel()
            _ = await pt.value
        }
        dummyWSTask.cancel()

        let wsReconnectClient = BlazeWebSocketClient(
            configuration: BlazeWebSocketConfiguration(
                url: URL(string: "ws://127.0.0.1:9/socket")!,
                waitForConnectivityBeforeReconnect: true,
                connectivityWaitTimeout: 0.2
            )
        )
        await wsReconnectClient.handleDelegateOpen(taskID: -999, negotiatedProtocol: nil)
        let cancelledReconnectTask = Task<URLSessionWebSocketTask?, Never> {
            while !Task.isCancelled { await Task.yield() }
            return await wsReconnectClient.performReconnectStep(
                attempt: 1,
                classifiedError: .networkFailure(URLError(.notConnectedToInternet)),
                httpStatus: nil,
                seenAuthGeneration: 0
            )
        }
        cancelledReconnectTask.cancel()
        #expect(await cancelledReconnectTask.value == nil)

        // 10. BlazeCDNClient & BlazeMediaPrefetchManager edge branches
        let cdnHost = "cdn-edge-\(UUID().uuidString).test"
        let thirtyFourCounter = BlazeLock(0)
        FixesMockURLProtocol.register(host: cdnHost) { req in
            let path = req.url?.path ?? ""
            if path.contains("slow") {
                return .http(status: 200, headers: ["Content-Type": "application/pdf"], body: Data("%PDF".utf8), delay: 0.3)
            }
            if path.contains("reval") {
                let n = thirtyFourCounter.withLock { c -> Int in c += 1; return c }
                if n == 1 {
                    return .http(status: 200, headers: ["ETag": "\"v1\""], body: Data("%PDF-v1".utf8))
                }
                if n == 2 {
                    return .http(status: 304, headers: ["ETag": "\"v2\""], body: Data())
                }
                return .http(status: 304, headers: [:], body: Data())
            }
            return .http(status: 200, headers: ["Content-Type": "audio/mpeg"], body: Data("ID3".utf8))
        }
        defer { FixesMockURLProtocol.unregister(host: cdnHost) }

        let cdnCfg = BlazeCDNConfiguration(
            baseURL: URL(string: "https://\(cdnHost)")!,
            diskCacheNamespace: "cdn-edge-\(UUID().uuidString)",
            cacheKeyProvider: { $0.absoluteString },
            memoryCacheSizeLimitBytes: 1024 * 64,
            diskCacheSizeLimitBytes: 150,
            protocolClasses: [FixesMockURLProtocol.self]
        )
        let cdn = BlazeCDNClient(configuration: cdnCfg, startNetworkMonitor: false)
        defer { cdn.clearCaches() }

        let pipelineDelegate = BlazeNukePipelineDelegate(cacheKeyProvider: { $0.absoluteString })
        #expect(pipelineDelegate.cacheKey(for: ImageRequest(url: URL(string: "https://\(cdnHost)/a.png")!), pipeline: cdn.imagePipeline) != nil)
        #expect(pipelineDelegate.cacheKey(for: ImageRequest(urlRequest: nilURLReq), pipeline: cdn.imagePipeline) == nil)
        #expect(BlazeCDNClient.httpHeaderFields(from: nilURLReq).isEmpty)
        let missingReadURL = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString).bin")
        #expect(BlazeCDNClient.readOptionalDiskData(at: missingReadURL, loadIntoMemory: true).isEmpty)
        #expect(BlazeCDNClient.readOptionalDiskData(at: missingReadURL, loadIntoMemory: false).isEmpty)

        // loadMP3 & loadDocument with loadDataIntoMemory = false
        let mp3Res = try await cdn.loadMP3(BlazeMP3AssetRequest(path: "/track.mp3", loadDataIntoMemory: false))
        #expect(mp3Res.data.isEmpty)
        let docNoMem = try await cdn.loadDocument(BlazeDocumentRequest(path: "/reval.pdf", documentType: .pdf, cachePolicy: .revalidateETag, loadDataIntoMemory: false))
        #expect(docNoMem.data.isEmpty)

        // Revalidation without .meta sidecar + 304 with ETag + 304 without ETag
        let cachedURL = cdn.buildCDNURLRequest(url: URL(string: "https://\(cdnHost)/reval.pdf")!).url!
        let cachedPDFPath = cdn.cachedFileURL(for: cachedURL, fileExtension: "pdf")
        try? FileManager.default.removeItem(at: cachedPDFPath.appendingPathExtension("meta"))
        _ = try await cdn.loadDocument(BlazeDocumentRequest(path: "/reval.pdf", documentType: .pdf, cachePolicy: .revalidateETag))
        _ = try await cdn.loadDocument(BlazeDocumentRequest(path: "/reval.pdf", documentType: .pdf, cachePolicy: .revalidateETag))

        // pruneBinaryDiskCacheIfNeeded with .staging- file, broken symlink & keepFile exclusion
        let stagingFile = cdn.diskCacheDirectory.appendingPathComponent(".staging-ignore.tmp")
        try Data("stage".utf8).write(to: stagingFile)
        let symlinkFile = cdn.diskCacheDirectory.appendingPathComponent("broken-cdn.bin")
        try FileManager.default.createSymbolicLink(
            at: symlinkFile,
            withDestinationURL: URL(fileURLWithPath: "/nonexistent/cdn-target-\(UUID().uuidString)")
        )
        let oldBin = cdn.diskCacheDirectory.appendingPathComponent("old-bin.bin")
        try Data(repeating: 0x11, count: 200).write(to: oldBin)
        try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: oldBin.path)
        cdn.pruneBinaryDiskCacheIfNeeded(excluding: cachedPDFPath)

        // BlazeMediaPrefetchManager nil client triggerActionPrefetch + direct task cancellation
        let nilPrefetcher = BlazeMediaPrefetchManager(client: nil)
        let nilReport = await nilPrefetcher.triggerActionPrefetch(for: "missing")
        #expect(nilReport.totalRequested == 0)

        let preCancelBinaryTask = Task {
            while !Task.isCancelled { await Task.yield() }
            return try await cdn.fetchAndCacheBinaryToDisk(
                urlRequest: URLRequest(url: URL(string: "https://\(cdnHost)/track.mp3")!),
                fileExtension: "mp3",
                cachePolicy: .reloadIgnoringCache,
                priority: .utility
            )
        }
        preCancelBinaryTask.cancel()
        _ = try? await preCancelBinaryTask.value

        let prefetcher = BlazeMediaPrefetchManager(client: cdn)
        let directCancelTask = Task {
            await prefetcher.prefetch([.document(BlazeDocumentRequest(path: "/slow.pdf", documentType: .pdf))])
        }
        try await Task.sleep(for: .milliseconds(25))
        directCancelTask.cancel()
        _ = await directCancelTask.value
    }
}
