import CryptoKit
import Foundation
import Network
import Nuke
import Security
import SwiftUI
import Testing
import UIKit
@testable import Blaze

// MARK: - Test Doubles & DER Helpers

private struct AuditOKResponse: Codable, Sendable, Equatable {
    let value: String
}

private struct AuditGetRequest: BlazeRequest {
    typealias Response = AuditOKResponse
    let method: BlazeHTTPMethod = .get
    let path: String
    var query: BlazeQueryBuilder = BlazeQueryBuilder()
    var headers: BlazeHeaders = BlazeHeaders()
    var cachePolicy: BlazeAPICachePolicy? = nil
    var executionPriority: BlazeExecutionPriority? = nil
}

private struct AuditFormUploadRequest: BlazeRequest {
    typealias Response = AuditOKResponse
    let method: BlazeHTTPMethod = .post
    let path: String
    let body: BlazeRequestBody?
    let contentType: BlazeContentType
    var headers: BlazeHeaders = BlazeHeaders()
}

private struct AuditDateModel: Codable, Sendable, Equatable {
    let ts: Date
}

private final class SpyBlazeInterceptor: BlazeInterceptor, @unchecked Sendable {
    private let lock = BlazeLock<(sent: [BlazeInterceptorRequestContext], responses: [BlazeInterceptorResponseContext], completed: [BlazeNetworkLogEntry])>(([], [], []))

    func willSend(context: BlazeInterceptorRequestContext) async {
        lock.withLock { $0.sent.append(context) }
    }

    func didReceiveResponse(context: BlazeInterceptorResponseContext) async {
        lock.withLock { $0.responses.append(context) }
    }

    func didComplete(entry: BlazeNetworkLogEntry) async {
        lock.withLock { $0.completed.append(entry) }
    }

    var sentCount: Int { lock.value.sent.count }
    var receivedResponses: [BlazeInterceptorResponseContext] { lock.value.responses }
    var completedCount: Int { lock.value.completed.count }
}

private actor SlowAuditAuthRefresher: BlazeAuthRefreshHandler {
    private let delay: Duration
    private(set) var calls = 0
    private(set) var wasCancelled = false
    private(set) var token = "initial-token"

    init(delay: Duration = .milliseconds(120)) {
        self.delay = delay
    }

    func refreshCredentials() async throws {
        calls += 1
        do {
            try await Task.sleep(for: delay)
            token = "refreshed-token-\(calls)"
        } catch is CancellationError {
            wasCancelled = true
            throw CancellationError()
        }
    }

    func currentToken() -> String {
        token
    }
}

private struct AuditTokenAdapter: BlazeRequestAdapter {
    let tokenLock: BlazeLock<String>

    func adapt(_ urlRequest: URLRequest, context: BlazeAdapterContext) async throws -> URLRequest {
        var req = urlRequest
        req.setValue("Bearer \(tokenLock.value)", forHTTPHeaderField: "Authorization")
        return req
    }
}

private actor SpyCircuitBreaker: BlazeCircuitBreaking {
    private(set) var successes = 0
    private(set) var failures = 0

    func currentState(for host: String) -> BlazeCircuitBreaker.State { .closed }
    func checkAvailability(for host: String) throws {}
    func recordSuccess(for host: String) { successes += 1 }
    func recordFailure(for host: String, statusCode: Int?) { failures += 1 }
    func releaseProbe(for host: String) {}
    func reset(host: String?) {
        successes = 0
        failures = 0
    }
}

private actor SpyRateLimiter: BlazeRateLimiting {
    private(set) var acquired = 0
    private(set) var released = 0

    func acquire(host: String) async throws {
        acquired += 1
    }

    func release(host: String) {
        released += 1
    }
}

private final class LoopbackWebSocketEchoServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "blaze.audit.ws.server")
    private let portLock = BlazeLock<UInt16>(0)
    private let readySem = DispatchSemaphore(value: 0)
    private let failFirstLock: BlazeLock<Bool>

    var wsURL: URL {
        URL(string: "ws://127.0.0.1:\(portLock.value)/ws")!
    }

    init(failFirstHandshake: Bool) throws {
        self.failFirstLock = BlazeLock(failFirstHandshake)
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
            self?.handleConnection(conn)
        }
        listener.start(queue: queue)
        _ = readySem.wait(timeout: .now() + 2)
    }

    func stop() {
        listener.cancel()
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        let bufferLock = BlazeLock(Data())

        @Sendable func readHandshake() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
                guard let self, let data, !data.isEmpty else {
                    conn.cancel()
                    return
                }
                let combined = bufferLock.withLock { buf -> Data in
                    buf.append(data)
                    return buf
                }
                guard let range = combined.range(of: Data("\r\n\r\n".utf8)) else {
                    readHandshake()
                    return
                }
                let shouldFail = self.failFirstLock.withLock { flag -> Bool in
                    if flag {
                        flag = false
                        return true
                    }
                    return false
                }
                if shouldFail {
                    let response = "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    conn.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                        conn.cancel()
                    })
                    return
                }
                let headerText = String(decoding: combined[..<range.lowerBound], as: UTF8.self)
                let key = headerText
                    .split(separator: "\r\n")
                    .first { $0.lowercased().hasPrefix("sec-websocket-key:") }
                    .map { String($0.dropFirst("sec-websocket-key:".count)).trimmingCharacters(in: .whitespaces) } ?? ""
                let magic = key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
                let accept = Data(Insecure.SHA1.hash(data: Data(magic.utf8))).base64EncodedString()
                let response = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
                conn.send(content: Data(response.utf8), completion: .contentProcessed { _ in })
            }
        }
        readHandshake()
    }
}

private enum AuditDERBuilder {
    static func derLength(_ length: Int) -> [UInt8] {
        if length < 0x80 {
            return [UInt8(length)]
        }
        var bytes: [UInt8] = []
        var value = length
        while value > 0 {
            bytes.insert(UInt8(value & 0xFF), at: 0)
            value >>= 8
        }
        return [0x80 | UInt8(bytes.count)] + bytes
    }

    static func tlv(_ tag: UInt8, _ payload: Data) -> Data {
        var out = Data([tag])
        out.append(contentsOf: derLength(payload.count))
        out.append(payload)
        return out
    }

    static func makeSelfSignedCertificate(
        host: String,
        keyType: CFString = kSecAttrKeyTypeECSECPrimeRandom,
        keySize: Int = 256
    ) throws -> (certificate: SecCertificate, privateKey: SecKey, publicKey: SecKey) {
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: keyType,
            kSecAttrKeySizeInBits: keySize
        ]
        var keyError: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, &keyError),
              let publicKey = SecKeyCopyPublicKey(privateKey),
              let spki = BlazeCertificatePinning.spkiData(for: publicKey) else {
            throw BlazeError.encodingFailed("Failed to generate key pair for certificate test")
        }

        let ecdsaSHA256Alg = Data([0x30, 0x0a, 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02])
        let cnOID = Data([0x06, 0x03, 0x55, 0x04, 0x03])
        let cnValue = tlv(0x0C, Data(host.utf8))
        let name = tlv(0x30, tlv(0x31, tlv(0x30, cnOID + cnValue)))
        let notBefore = tlv(0x17, Data("261201000000Z".utf8))
        let notAfter = tlv(0x17, Data("270601000000Z".utf8))
        let validity = tlv(0x30, notBefore + notAfter)

        // SubjectAlternativeName dNSName + ExtendedKeyUsage serverAuth (Apple TLS compliant <=398d)
        let sanValue = tlv(0x30, tlv(0x82, Data(host.utf8)))
        let sanExt = tlv(0x30, Data([0x06, 0x03, 0x55, 0x1D, 0x11]) + tlv(0x04, sanValue))
        let ekuExt = tlv(0x30, Data([0x06, 0x03, 0x55, 0x1D, 0x25]) + tlv(0x04, tlv(0x30, Data([0x06, 0x08, 0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01]))))
        let extensions = tlv(0xA3, tlv(0x30, sanExt + ekuExt))

        var tbsPayload = Data()
        tbsPayload.append(tlv(0xA0, tlv(0x02, Data([0x02])))) // v3
        tbsPayload.append(tlv(0x02, Data([0x01]))) // serial 1
        tbsPayload.append(ecdsaSHA256Alg)
        tbsPayload.append(name) // issuer
        tbsPayload.append(validity)
        tbsPayload.append(name) // subject
        tbsPayload.append(spki)
        tbsPayload.append(extensions)
        let tbs = tlv(0x30, tbsPayload)

        var signError: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(
            privateKey,
            .ecdsaSignatureMessageX962SHA256,
            tbs as CFData,
            &signError
        ) as Data? else {
            throw BlazeError.encodingFailed("Failed to sign self-signed DER certificate")
        }

        let sigBitString = tlv(0x03, Data([0x00]) + signature)
        let derCert = tlv(0x30, tbs + ecdsaSHA256Alg + sigBitString)
        guard let cert = SecCertificateCreateWithData(nil, derCert as CFData) else {
            throw BlazeError.invalidResponse
        }
        return (cert, privateKey, publicKey)
    }

    static func readBody(from request: URLRequest) -> String {
        if let body = request.httpBody {
            return String(decoding: body, as: UTF8.self)
        }
        guard let stream = request.httpBodyStream else { return "" }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count > 0 {
                data.append(buffer, count: count)
            } else {
                break
            }
        }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - Production Audit Regression Tests

@Suite("Blaze Production Audit Regression Tests", .serialized)
struct BlazeProductionAuditTests {

    @Test("BlazeRateLimiter enforces strict FIFO handoff and cleans up cancelled post-handoff waiters without leaking slots")
    func rateLimiterFIFOAndNoSlotLeak() async throws {
        let limiter = BlazeRateLimiter(policy: BlazeRateLimiterPolicy(maxConcurrentRequestsPerHost: 1, maxRequestsPerWindow: 100, windowDuration: 1))
        let host = "fifo.test"

        // Holder acquires the single slot
        try await limiter.acquire(host: host)
        let order = BlazeLock<[String]>([])

        let waiterA = Task {
            try await limiter.acquire(host: host)
            order.withLock { $0.append("A") }
            await limiter.release(host: host)
        }
        try await Task.sleep(for: .milliseconds(25))

        let waiterB = Task {
            try await limiter.acquire(host: host)
            order.withLock { $0.append("B") }
            await limiter.release(host: host)
        }
        try await Task.sleep(for: .milliseconds(25))

        // Queued cancelled waiter should never leak a slot
        let cancelledWaiter = Task {
            try await limiter.acquire(host: host)
            await limiter.release(host: host)
        }
        try await Task.sleep(for: .milliseconds(15))
        cancelledWaiter.cancel()

        // Release holder; A then B must complete in strict FIFO order and slot must be reusable afterwards
        await limiter.release(host: host)
        try await waiterA.value
        try await waiterB.value
        _ = try? await cancelledWaiter.value

        #expect(order.value == ["A", "B"])

        // Slot must be completely free now
        try await limiter.acquire(host: host)
        await limiter.release(host: host)
    }

    @Test("BlazeAuthRefreshCoordinator supports cooperative per-waiter cancellation and shared multi-client refresh")
    func authCoordinatorPerWaiterCancellationAndCrossClientSharing() async throws {
        // 1. One cancelled caller does not abort surviving coalesced callers
        let coordinator1 = BlazeAuthRefreshCoordinator()
        let slowSpy1 = SlowAuditAuthRefresher(delay: .milliseconds(120))
        let caller1 = Task {
            try await coordinator1.refreshIfNeeded(using: slowSpy1, seenGeneration: 0)
        }
        let caller2 = Task {
            try await coordinator1.refreshIfNeeded(using: slowSpy1, seenGeneration: 0)
        }
        try await Task.sleep(for: .milliseconds(25))
        caller1.cancel()

        await #expect(throws: CancellationError.self) {
            try await caller1.value
        }
        try await caller2.value
        #expect(await slowSpy1.calls == 1)
        #expect(await slowSpy1.wasCancelled == false)

        // 2. Cancelling ALL waiters cancels the underlying refresh task
        let coordinator2 = BlazeAuthRefreshCoordinator()
        let slowSpy2 = SlowAuditAuthRefresher(delay: .seconds(5))
        let waiterA = Task {
            try await coordinator2.refreshIfNeeded(using: slowSpy2, seenGeneration: 0)
        }
        let waiterB = Task {
            try await coordinator2.refreshIfNeeded(using: slowSpy2, seenGeneration: 0)
        }
        try await Task.sleep(for: .milliseconds(30))
        waiterA.cancel()
        waiterB.cancel()
        _ = try? await waiterA.value
        _ = try? await waiterB.value
        try await Task.sleep(for: .milliseconds(25))
        #expect(await slowSpy2.wasCancelled == true)

        // 3. Cross-client sharing between BlazeClient and BlazeCDNClient via sharedAuthCoordinator
        let apiHost = "api-shared-auth-\(UUID().uuidString.lowercased()).test"
        let cdnHost = "cdn-shared-auth-\(UUID().uuidString.lowercased()).test"
        defer {
            MockURLProtocol.unregister(host: apiHost)
            MockURLProtocol.unregister(host: cdnHost)
        }

        let tokenLock = BlazeLock("initial")
        let adapter = AuditTokenAdapter(tokenLock: tokenLock)
        let sharedRefresher = SlowAuditAuthRefresher(delay: .milliseconds(80))
        let sharedCoordinator = BlazeAuthRefreshCoordinator()

        MockURLProtocol.register(host: apiHost) { req in
            if req.value(forHTTPHeaderField: "Authorization") == "Bearer initial" {
                tokenLock.setValue("fresh")
                let res = HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
                return (res, Data())
            }
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (res, Data(#"{"value":"ok"}"#.utf8))
        }
        MockURLProtocol.register(host: cdnHost) { req in
            if req.value(forHTTPHeaderField: "Authorization") == "Bearer initial" {
                tokenLock.setValue("fresh")
                let res = HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
                return (res, Data())
            }
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/pdf"])!
            return (res, Data("PDF_OK".utf8))
        }

        let apiClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(apiHost)")!,
                protocolClasses: [MockURLProtocol.self],
                requestAdapters: [adapter],
                authRefreshHandler: sharedRefresher,
                sharedAuthCoordinator: sharedCoordinator
            )
        )
        let cdnClient = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://\(cdnHost)")!,
                diskCacheNamespace: "shared-auth-\(UUID().uuidString)",
                diskCacheSizeLimitBytes: 0,
                requestAdapters: [adapter],
                authRefreshHandler: sharedRefresher,
                sharedAuthCoordinator: sharedCoordinator,
                protocolClasses: [MockURLProtocol.self]
            )
        )
        defer { cdnClient.clearCaches() }

        async let apiCall = apiClient.send(AuditGetRequest(path: "/profile"))
        async let cdnCall = cdnClient.loadDocument(BlazeDocumentRequest(path: "/doc.pdf", documentType: .pdf))

        let (apiRes, docRes) = try await (apiCall, cdnCall)
        #expect(apiRes.value.value == "ok")
        #expect(docRes.data == Data("PDF_OK".utf8))
        #expect(await sharedRefresher.calls == 1)
    }

    @Test("BlazeCertificatePinning validates SPKI SHA-256 hashes, chains, backup pins, host scoping, expiry, and kill switch")
    func certificatePinningEvaluation() throws {
        let host = "pin-test.blaze.local"
        let (cert, _, publicKey) = try AuditDERBuilder.makeSelfSignedCertificate(host: host)
        let (otherCert, _, _) = try AuditDERBuilder.makeSelfSignedCertificate(host: "other.blaze.local")

        let keyPin = BlazeCertificatePinning.spkiSHA256Base64(for: publicKey)
        let certPin = BlazeCertificatePinning.spkiSHA256Base64(for: cert)
        #expect(keyPin != nil)
        #expect(keyPin == certPin)

        // Also validate RSA SPKI generation
        var rsaErr: Unmanaged<CFError>?
        let rsaPriv = SecKeyCreateRandomKey([
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits: 2048
        ] as CFDictionary, &rsaErr)
        if let rsaPriv, let rsaPub = SecKeyCopyPublicKey(rsaPriv) {
            #expect(BlazeCertificatePinning.spkiSHA256Base64(for: rsaPub) != nil)
        }

        // Build anchored SecTrust for deterministic chain verification
        var trustOpt: SecTrust?
        let status = SecTrustCreateWithCertificates([cert] as CFArray, SecPolicyCreateSSL(true, host as CFString), &trustOpt)
        #expect(status == errSecSuccess)
        let trust = try #require(trustOpt)
        #expect(SecTrustSetAnchorCertificates(trust, [cert] as CFArray) == errSecSuccess)
        #expect(SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess)

        let backupPin = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB="
        let pinConfig = BlazeCertificatePinning(
            spkiSHA256Pins: [try #require(certPin), backupPin],
            pinnedHosts: [host],
            expirationDate: Date().addingTimeInterval(3600),
            isEnabled: true
        )

        // Matching pin -> useCredential
        let validResult = pinConfig.evaluateTrust(trust, host: host)
        #expect(validResult.0 == .useCredential)
        #expect(validResult.1 != nil)

        // Wrong pin -> cancelAuthenticationChallenge
        let wrongPinConfig = BlazeCertificatePinning(
            spkiSHA256Pins: ["AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="],
            pinnedHosts: [host],
            isEnabled: true
        )
        #expect(wrongPinConfig.evaluateTrust(trust, host: host).0 == .cancelAuthenticationChallenge)

        // Unpinned host -> performDefaultHandling
        #expect(wrongPinConfig.evaluateTrust(trust, host: "unpinned.example.com").0 == .performDefaultHandling)

        // Expired pinning config -> fail-open (performDefaultHandling)
        let expiredConfig = BlazeCertificatePinning(
            spkiSHA256Pins: ["AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="],
            pinnedHosts: [host],
            expirationDate: Date().addingTimeInterval(-60),
            isEnabled: true
        )
        #expect(expiredConfig.evaluateTrust(trust, host: host).0 == .performDefaultHandling)

        // Kill switch disabled -> performDefaultHandling
        let disabledConfig = BlazeCertificatePinning(
            spkiSHA256Pins: ["AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="],
            pinnedHosts: [host],
            isEnabled: false
        )
        #expect(disabledConfig.evaluateTrust(trust, host: host).0 == .performDefaultHandling)

        // Untrusted certificate chain fails OS trust validation BEFORE pin check
        var untrustedOpt: SecTrust?
        #expect(SecTrustCreateWithCertificates([otherCert] as CFArray, SecPolicyCreateSSL(true, "other.blaze.local" as CFString), &untrustedOpt) == errSecSuccess)
        let untrusted = try #require(untrustedOpt)
        let selfPinConfig = BlazeCertificatePinning(
            spkiSHA256Pins: [try #require(BlazeCertificatePinning.spkiSHA256Base64(for: otherCert))],
            isEnabled: true
        )
        #expect(selfPinConfig.evaluateTrust(untrusted, host: "other.blaze.local").0 == .cancelAuthenticationChallenge)
    }

    @Test("BlazeClient gives coalesced callers distinct requestIDs, enforces RFC 9111 caching headers, caps download error bodies at 1MB, fixes formURLEncoded uploads, and wires interceptors/breaker/rateLimiter/metrics into streamBytes")
    func clientAuditFixes() async throws {
        let host = "client-audit-\(UUID().uuidString.lowercased()).test"
        defer { MockURLProtocol.unregister(host: host) }

        let hitCount = BlazeLock(0)
        MockURLProtocol.register(host: host) { req in
            let path = req.url?.path ?? ""
            if path == "/coalesce" {
                _ = hitCount.withLock { $0 += 1 }
                Thread.sleep(forTimeInterval: 0.04)
                let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (res, Data(#"{"value":"shared"}"#.utf8))
            }
            if path == "/expires-future" {
                let n = hitCount.withLock { c -> Int in c += 1; return c }
                let res = HTTPURLResponse(
                    url: req.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Expires": "Wed, 01 Jan 2035 00:00:00 GMT"]
                )!
                return (res, Data(#"{"value":"v\#(n)"}"#.utf8))
            }
            if path == "/age-expired" {
                let n = hitCount.withLock { c -> Int in c += 1; return c }
                let res = HTTPURLResponse(
                    url: req.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Cache-Control": #"max-age="60""#, "Age": "75"]
                )!
                return (res, Data(#"{"value":"age\#(n)"}"#.utf8))
            }
            if path == "/large-error-download" {
                let res = HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
                return (res, Data(repeating: 0x45, count: 1_250_000))
            }
            if path == "/form-upload" {
                let bodyText = AuditDERBuilder.readBody(from: req)
                let contentType = req.value(forHTTPHeaderField: "Content-Type") ?? ""
                let ok = contentType == "application/x-custom-form" && bodyText.contains("a=1") && !bodyText.contains("boundary=")
                let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (res, Data(#"{"value":"\#(ok ? "form-ok" : "bad:\(contentType)")"}"#.utf8))
            }
            if path == "/stream" {
                let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["X-Stream-Header": "yes"])!
                return (res, Data("chunk1\nchunk2\n".utf8))
            }
            let res = HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (res, Data())
        }

        let interceptor = SpyBlazeInterceptor()
        let breaker = SpyCircuitBreaker()
        let limiter = SpyRateLimiter()
        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableMetricsTracking: true,
                enableRequestCoalescing: true,
                defaultCachePolicy: .returnCacheDataElseLoad(maxAge: nil),
                responseCacheMemoryLimitBytes: 1024 * 1024,
                captureBackendErrorBody: true,
                protocolClasses: [MockURLProtocol.self],
                interceptors: [interceptor]
            ),
            circuitBreaker: breaker,
            rateLimiter: limiter
        )

        // 1. Coalescing assigns each caller its own requestID
        let h1 = client.enqueue(AuditGetRequest(path: "/coalesce"))
        let h2 = client.enqueue(AuditGetRequest(path: "/coalesce"))
        #expect(h1.requestID != h2.requestID)
        let r1 = try await h1.value
        let r2 = try await h2.value
        #expect(r1.requestID == h1.requestID)
        #expect(r2.requestID == h2.requestID)
        #expect(r1.requestID != r2.requestID)

        // 2. HTTP Expires & Age + max-age caching
        hitCount.setValue(0)
        let exp1 = try await client.send(AuditGetRequest(path: "/expires-future"))
        let exp2 = try await client.send(AuditGetRequest(path: "/expires-future"))
        #expect(exp1.value.value == "v1")
        #expect(exp2.value.value == "v1")
        #expect(hitCount.value == 1)

        hitCount.setValue(0)
        let age1 = try await client.send(AuditGetRequest(path: "/age-expired"))
        let age2 = try await client.send(AuditGetRequest(path: "/age-expired"))
        #expect(age1.value.value == "age1")
        #expect(age2.value.value == "age2")
        #expect(hitCount.value == 2)

        // 3. Failed download caps captured backend error body at 1 MiB
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("dl-cap-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: dest) }
        do {
            _ = try await client.download(AuditGetRequest(path: "/large-error-download"), to: dest).value
            Issue.record("Expected backendFailure")
        } catch let BlazeError.backendFailure(statusCode, _, bodyData) {
            #expect(statusCode == 500)
            #expect(bodyData?.count == 1_048_576)
        }

        // 4. Non-multipart .formFields with .formURLEncoded preserves custom Content-Type
        var customHeaders = BlazeHeaders()
        customHeaders.set("Content-Type", value: "application/x-custom-form")
        let uploadRes = try await client.upload(
            AuditFormUploadRequest(
                path: "/form-upload",
                body: .formFields([("a", "1")]),
                contentType: .formURLEncoded,
                headers: customHeaders
            )
        ).value
        #expect(uploadRes.value.value == "form-ok")

        // 5. streamBytes invokes willSend, didReceiveResponse, didComplete, circuitBreaker, rateLimiter & metrics
        let responsesBefore = interceptor.receivedResponses.count
        var streamed = Data()
        for try await chunk in client.streamBytes(AuditGetRequest(path: "/stream")) {
            streamed.append(chunk)
        }
        #expect(String(decoding: streamed, as: UTF8.self) == "chunk1\nchunk2\n")
        #expect(interceptor.receivedResponses.count > responsesBefore)
        #expect(interceptor.receivedResponses.contains { $0.statusCode == 200 && $0.headerNames.contains(where: { $0.caseInsensitiveCompare("X-Stream-Header") == .orderedSame }) })
        #expect(await breaker.successes > 0)
        let acq = await limiter.acquired
        let rel = await limiter.released
        #expect(acq > 0 && acq == rel)
        let metrics = await client.metrics.allMetrics()
        #expect(!metrics.isEmpty)
    }

    @Test("BlazeSSEParser ignores events without data lines per WHATWG spec and enforces maxBufferedBytes overflow limit")
    func sseSpecComplianceAndBufferCap() throws {
        var parser = BlazeSSEParser(maxBufferedBytes: 64)
        let events = try parser.feed(Data("id: 7\nevent: ping\nretry: 1200\n\ndata: hello\n\n".utf8))
        #expect(events.count == 1)
        #expect(events[0] == BlazeSSEEvent(id: "7", event: nil, data: "hello", retryMs: nil))

        var overflowParser = BlazeSSEParser(maxBufferedBytes: 32)
        #expect(throws: BlazeError.self) {
            _ = try overflowParser.feed(Data("data: \(String(repeating: "x", count: 40))".utf8))
        }
    }

    @Test("BlazeWebSocketClient allows fresh connect() recovery after transitioning to .failed")
    func webSocketReconnectAfterFailedState() async throws {
        let server = try LoopbackWebSocketEchoServer(failFirstHandshake: true)
        defer { server.stop() }

        let ws = BlazeWebSocketClient(
            configuration: BlazeWebSocketConfiguration(
                url: server.wsURL,
                autoReconnect: false,
                maxReconnectAttempts: 0
            )
        )

        await ws.connect()
        for _ in 0..<80 {
            if case .failed = await ws.connectionState { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let failedState = await ws.connectionState
        if case .failed = failedState {
            // expected
        } else {
            Issue.record("Expected .failed state after initial handshake rejection, got \(failedState)")
        }

        // Second connect() must recover cleanly now that server accepts
        await ws.connect()
        for _ in 0..<80 {
            if case .connected = await ws.connectionState { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let recoveredState = await ws.connectionState
        #expect(recoveredState == .connected(negotiatedProtocol: nil))
        await ws.disconnect()
    }

    @Test("BlazeCDNClient isolates cache keys & paths by headers, honors Cache-Control: no-store, and BlazeImage stabilizes sub-bucket layout jitter")
    @MainActor
    func cdnHeaderIsolationNoStoreAndBucketedViewIdentity() async throws {
        let host = "cdn-audit-\(UUID().uuidString.lowercased()).test"
        defer { MockURLProtocol.unregister(host: host) }

        let docHits = BlazeLock(0)
        let imgHits = BlazeLock(0)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8))
        let png = renderer.pngData { ctx in
            UIColor.green.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }

        MockURLProtocol.register(host: host) { req in
            let path = req.url?.path ?? ""
            if path == "/doc.pdf" {
                let n = docHits.withLock { c -> Int in c += 1; return c }
                let res = HTTPURLResponse(
                    url: req.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: [
                        "Content-Type": "application/pdf",
                        "Cache-Control": "no-store"
                    ]
                )!
                return (res, Data("doc-\(n)".utf8))
            }
            _ = imgHits.withLock { $0 += 1 }
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "image/png"]
            )!
            return (res, png)
        }

        let cdn = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                bucketPolicy: BlazeImageBucketPolicy(enabled: true, buckets: [100, 200, 400]),
                defaultCachePolicy: .returnCacheDataElseLoad(maxAge: nil),
                diskCacheNamespace: "cdn-audit-\(UUID().uuidString)",
                memoryCacheSizeLimitBytes: 1024 * 1024,
                diskCacheSizeLimitBytes: 1024 * 1024,
                protocolClasses: [MockURLProtocol.self]
            )
        )
        defer { cdn.clearCaches() }

        // 1. Binary disk cache URLs and Nuke cache keys vary when custom headers vary
        let pdfURL = URL(string: "https://\(host)/doc.pdf")!
        let urlA = cdn.cachedFileURL(for: pdfURL, headers: ["Authorization": "Bearer userA"], fileExtension: "pdf")
        let urlB = cdn.cachedFileURL(for: pdfURL, headers: ["Authorization": "Bearer userB"], fileExtension: "pdf")
        #expect(urlA != urlB)

        let delegate = BlazeNukePipelineDelegate()
        let imgReqA = ImageRequest(urlRequest: cdn.buildCDNURLRequest(url: URL(string: "https://\(host)/a.png")!, extraHeaders: ["Authorization": "Bearer A"]))
        let imgReqB = ImageRequest(urlRequest: cdn.buildCDNURLRequest(url: URL(string: "https://\(host)/a.png")!, extraHeaders: ["Authorization": "Bearer B"]))
        let keyA = delegate.cacheKey(for: imgReqA, pipeline: cdn.imagePipeline)
        let keyB = delegate.cacheKey(for: imgReqB, pipeline: cdn.imagePipeline)
        #expect(keyA != nil && keyB != nil && keyA != keyB)

        // 2. Cache-Control: no-store prevents subsequent disk cache hit
        let first = try await cdn.loadDocument(BlazeDocumentRequest(path: "/doc.pdf", documentType: .pdf))
        let second = try await cdn.loadDocument(BlazeDocumentRequest(path: "/doc.pdf", documentType: .pdf))
        #expect(first.isCacheHit == false)
        #expect(second.isCacheHit == false)
        #expect(docHits.value == 2)

        // 3. BlazeImage sub-bucket layout jitter stays within bucket without re-fetching
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
        let hosting = UIHostingController(
            rootView: AnyView(
                BlazeImage(client: cdn, path: "/avatar.png")
                    .frame(width: 20, height: 20)
            )
        )
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        hosting.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        let countAfterFirst = imgHits.value

        // Sub-bucket size change (e.g., 20pt -> 21pt both stay in 100px bucket)
        hosting.rootView = AnyView(
            BlazeImage(client: cdn, path: "/avatar.png")
                .frame(width: 21, height: 21)
        )
        hosting.view.setNeedsLayout()
        hosting.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        #expect(imgHits.value == countAfterFirst)

        hosting.view.removeFromSuperview()
        window.rootViewController = nil
        window.isHidden = true
    }

    @Test("BlazeBrotliCodec handles Content-Encoding quality parameters and BlazeJSONParser pools formatted Date decoders safely")
    func brotliQualityParamsAndJSONDecoderPooling() throws {
        let codec = BlazeBrotliCompressor()
        let raw = Data(repeating: 0x5A, count: 256)
        let compressed = try codec.compress(raw)
        let decoded = try codec.decompressIfNeeded(
            compressed,
            contentEncoding: "gzip;q=0.5, br;q=0.9",
            wasDecodedByTransport: false
        )
        #expect(decoded == raw)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy/MM/dd"
        let box = BlazeDateFormatterBox(formatter)
        let parser = BlazeJSONParser(
            options: BlazeJSONDecodingOptions(dateDecodingStrategy: .formatted(box))
        )
        let d1 = try parser.decode(AuditDateModel.self, from: Data(#"{"ts":"2026/12/12"}"#.utf8))
        let d2 = try parser.decode(AuditDateModel.self, from: Data(#"{"ts":"2026/12/12"}"#.utf8))
        #expect(d1 == d2)

        let jsonEncoder = BlazeJSONBodyEncoder()
        let unsortedPayload = try jsonEncoder.encode(
            .encodable(AuditOKResponse(value: "hi"))
        )
        #expect(try JSONDecoder().decode(AuditOKResponse.self, from: unsortedPayload) == AuditOKResponse(value: "hi"))
    }
}
