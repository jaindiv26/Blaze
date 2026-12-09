import CryptoKit
import Foundation
import Network
import SwiftUI
import Testing
import UIKit
@testable import Blaze

// MARK: - Chunked Mock URLProtocol for NDJSON Streaming

private final class ChunkedMockURLProtocol: URLProtocol, @unchecked Sendable {
    struct ChunkPlan: Sendable {
        let statusCode: Int
        let headers: [String: String]
        let chunks: [Data]
        let chunkDelay: TimeInterval
        let trailingError: Error?
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var plansByHost: [String: ChunkPlan] = [:]

    private let cancelled = BlazeLock(false)

    static func register(host: String, plan: ChunkPlan) {
        lock.lock()
        defer { lock.unlock() }
        plansByHost[host.lowercased()] = plan
    }

    static func unregister(host: String) {
        lock.lock()
        defer { lock.unlock() }
        plansByHost.removeValue(forKey: host.lowercased())
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let host = (request.url?.host ?? "").lowercased()
        let plan: ChunkPlan? = Self.lock.withLock { Self.plansByHost[host] }
        guard let plan, let url = request.url,
              let response = HTTPURLResponse(
                url: url,
                statusCode: plan.statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: plan.headers
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }

        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            for chunk in plan.chunks {
                if self.cancelled.value { return }
                if plan.chunkDelay > 0 {
                    Thread.sleep(forTimeInterval: plan.chunkDelay)
                }
                if self.cancelled.value { return }
                self.client?.urlProtocol(self, didLoad: chunk)
            }
            if self.cancelled.value { return }
            if let trailingError = plan.trailingError {
                self.client?.urlProtocol(self, didFailWithError: trailingError)
            } else {
                self.client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    override func stopLoading() {
        cancelled.setValue(true)
    }
}

// MARK: - Loopback HTTP Upload Server (for real URLSessionUploadTask didSendBodyData coverage)

private final class LoopbackHTTPUploadServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "blaze.test.http.upload.server")
    private let portLock = BlazeLock<UInt16>(0)
    private let readySem = DispatchSemaphore(value: 0)

    var port: UInt16 { portLock.value }

    init() throws {
        self.listener = try NWListener(using: .tcp, on: .any)
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .ready = state, let p = self.listener.port?.rawValue {
                self.portLock.setValue(p)
                self.readySem.signal()
            } else if case .failed = state {
                self.readySem.signal()
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.handle(conn)
        }
        listener.start(queue: queue)
        _ = readySem.wait(timeout: .now() + 2)
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        let accumulated = BlazeLock(Data())
        @Sendable func readNext() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, _ in
                if let data, !data.isEmpty {
                    let current = accumulated.withLock { buf -> Data in
                        buf.append(data)
                        return buf
                    }
                    if let headerEnd = current.range(of: Data("\r\n\r\n".utf8)) {
                        let headerText = String(decoding: current[..<headerEnd.lowerBound], as: UTF8.self)
                        let bodyReceived = current.count - headerEnd.upperBound
                        let expectedLen = headerText
                            .split(separator: "\r\n")
                            .first(where: { $0.lowercased().hasPrefix("content-length:") })
                            .flatMap { Int($0.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces)) } ?? 0
                        if bodyReceived >= expectedLen {
                            let payload = #"{"ok":true}"#
                            let reply = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(payload.utf8.count)\r\nConnection: close\r\n\r\n\(payload)"
                            conn.send(content: Data(reply.utf8), completion: .contentProcessed { _ in
                                conn.cancel()
                            })
                            return
                        }
                    }
                }
                if !isComplete {
                    readNext()
                } else {
                    conn.cancel()
                }
            }
        }
        readNext()
    }

    func stop() {
        listener.cancel()
    }
}

// MARK: - Loopback Raw WebSocket Server

private final class AuditLoopbackWSServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "blaze.audit.ws.server")
    private let portLock = BlazeLock<UInt16>(0)
    private let readySem = DispatchSemaphore(value: 0)
    private let connectionsLock = BlazeLock<[NWConnection]>([])

    var port: UInt16 { portLock.value }

    init() throws {
        self.listener = try NWListener(using: .tcp, on: .any)
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .ready = state, let p = self.listener.port?.rawValue {
                self.portLock.setValue(p)
                self.readySem.signal()
            } else if case .failed = state {
                self.readySem.signal()
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.connectionsLock.withLock { $0.append(conn) }
            self?.accept(conn)
        }
        listener.start(queue: queue)
        _ = readySem.wait(timeout: .now() + 2)
    }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self, let data,
                  let text = String(data: data, encoding: .utf8),
                  let keyLine = text.split(separator: "\r\n").first(where: { $0.lowercased().hasPrefix("sec-websocket-key:") }) else {
                conn.cancel()
                return
            }
            let clientKey = keyLine.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces)
            let acceptKey = BlazeAuditTestCrypto.webSocketAccept(for: clientKey)
            let handshake = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(acceptKey)\r\n\r\n"
            conn.send(content: Data(handshake.utf8), completion: .contentProcessed { [weak self] _ in
                self?.drain(conn)
            })
        }
    }

    private func drain(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] _, _, isComplete, error in
            if isComplete || error != nil {
                conn.cancel()
            } else {
                self?.drain(conn)
            }
        }
    }

    func dropAllConnections() {
        connectionsLock.withLock { conns in
            for c in conns { c.cancel() }
            conns.removeAll()
        }
    }

    func stop() {
        dropAllConnections()
        listener.cancel()
    }
}

private enum BlazeAuditTestCrypto {
    static func webSocketAccept(for key: String) -> String {
        let combined = Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)
        let digest = Insecure.SHA1.hash(data: combined)
        return Data(digest).base64EncodedString()
    }
}

// MARK: - Mock URLSessionTaskMetrics Subclasses for Transport Decode Verification

private final class AuditMockTransactionMetrics: URLSessionTaskTransactionMetrics, @unchecked Sendable {
    private let proto: String?
    private let rxBytes: Int64
    private let decodedBytes: Int64
    private let fetchType: URLSessionTaskMetrics.ResourceFetchType

    init(
        networkProtocolName: String?,
        received: Int64,
        afterDecoding: Int64,
        fetchType: URLSessionTaskMetrics.ResourceFetchType = .networkLoad
    ) {
        self.proto = networkProtocolName
        self.rxBytes = received
        self.decodedBytes = afterDecoding
        self.fetchType = fetchType
        super.init()
    }

    override var networkProtocolName: String? { proto }
    override var countOfResponseBodyBytesReceived: Int64 { rxBytes }
    override var countOfResponseBodyBytesAfterDecoding: Int64 { decodedBytes }
    override var resourceFetchType: URLSessionTaskMetrics.ResourceFetchType { fetchType }
}

private final class AuditMockTaskMetrics: URLSessionTaskMetrics, @unchecked Sendable {
    private let txs: [URLSessionTaskTransactionMetrics]

    init(transactions: [URLSessionTaskTransactionMetrics]) {
        self.txs = transactions
        super.init()
    }

    override var transactionMetrics: [URLSessionTaskTransactionMetrics] { txs }
}

// MARK: - Helper Models & Requests

private struct AuditEnvelope: Codable, Sendable, Equatable {
    let ok: Bool
}

private struct AuditModelA: Codable, Sendable, Equatable {
    let name: String
}

private struct AuditModelB: Codable, Sendable, Equatable {
    let count: Int
}

private struct AuditNDJSONRecord: Codable, Sendable, Equatable {
    let id: Int
    let createdAt: Date?
}

private struct AuditDateRecord: Codable, Sendable, Equatable {
    let userName: String
    let createdAt: Date
}

private struct AuditDynamicKey: CodingKey, Sendable {
    var stringValue: String
    var intValue: Int?
    init?(stringValue: String) { self.stringValue = stringValue; self.intValue = nil }
    init?(intValue: Int) { self.intValue = intValue; self.stringValue = "\(intValue)" }
}

private struct AuditGetRequest<R: Decodable & Sendable>: BlazeRequest {
    typealias Response = R
    let path: String
    var method: BlazeHTTPMethod { .get }
    var headers: BlazeHeaders = BlazeHeaders()
    var cachePolicy: BlazeAPICachePolicy? = nil
    var allowsRetry: Bool = true
    var coalescingKey: String? = nil
}

private struct AuditUploadRequest: BlazeRequest {
    typealias Response = AuditEnvelope
    let path: String = "/upload"
    var method: BlazeHTTPMethod { .post }
    var contentType: BlazeContentType { .octetStream }
    let body: BlazeRequestBody?
}

private actor AuditMetricRecorder: BlazeMetricSink {
    private(set) var metrics: [BlazeAPIMetric] = []
    func didRecordMetric(_ metric: BlazeAPIMetric) async {
        metrics.append(metric)
    }
}

private struct AuditFailingAdapter: BlazeRequestAdapter {
    let failOnAttempt: Int?
    let onAttempt1Start: (@Sendable () async -> Void)?

    func adapt(_ request: URLRequest, context: BlazeAdapterContext) async throws -> URLRequest {
        if context.attempt >= (failOnAttempt ?? Int.max) {
            throw BlazeError.cancelled
        }
        if context.attempt == 1, let onAttempt1Start {
            await onAttempt1Start()
        }
        return request
    }
}

private final class AuditSwitchableTokenAdapter: BlazeRequestAdapter, BlazeAuthRefreshHandler, @unchecked Sendable {
    private let tokenLock: BlazeLock<String>
    private let nextTokenOnRefresh: String

    init(initialToken: String, nextTokenOnRefresh: String = "refreshed-token") {
        self.tokenLock = BlazeLock(initialToken)
        self.nextTokenOnRefresh = nextTokenOnRefresh
    }

    func setToken(_ token: String) {
        tokenLock.setValue(token)
    }

    func adapt(_ request: URLRequest, context: BlazeAdapterContext) async throws -> URLRequest {
        var mutable = request
        mutable.setValue("Bearer \(tokenLock.value)", forHTTPHeaderField: "Authorization")
        return mutable
    }

    func shouldAttemptRefresh(statusCode: Int, headers: BlazeHeaders, attempt: Int) -> Bool {
        statusCode == 401 && attempt == 0
    }

    func refreshCredentials() async throws {
        tokenLock.setValue(nextTokenOnRefresh)
    }
}

private struct AuditFailOnlyAttemptOneAdapter: BlazeRequestAdapter {
    let failedOnce = BlazeLock(false)
    let attemptsSeen = BlazeLock<[Int]>([])

    func adapt(_ request: URLRequest, context: BlazeAdapterContext) async throws -> URLRequest {
        attemptsSeen.withLock { $0.append(context.attempt) }
        if context.attempt == 1 && !failedOnce.value {
            failedOnce.setValue(true)
            throw BlazeError.cancelled
        }
        return request
    }
}

// MARK: - Comprehensive Audit Fixes & 100% Coverage Tests

@Suite("Blaze Audit Fixes, Security, Resilience & Edge Coverage")
struct BlazeAuditFixesAndFeatureTests {

    @Test("Same-origin helper compares scheme, host, and effective default ports (http/https/ws/wss/other)")
    func sameOriginAndTransportOptions() {
        #expect(BlazeDefaultTrustDelegate.isSameOrigin(
            original: URL(string: "https://api.example.com/a"),
            redirected: URL(string: "https://API.EXAMPLE.COM:443/b")
        ) == true)
        #expect(BlazeDefaultTrustDelegate.isSameOrigin(
            original: URL(string: "http://api.example.com/a"),
            redirected: URL(string: "http://api.example.com:80/b")
        ) == true)
        #expect(BlazeDefaultTrustDelegate.isSameOrigin(
            original: URL(string: "ws://socket.example.com/chat"),
            redirected: URL(string: "ws://socket.example.com:80/v2")
        ) == true)
        #expect(BlazeDefaultTrustDelegate.isSameOrigin(
            original: URL(string: "https://api.example.com/a"),
            redirected: URL(string: "https://api.example.com:8443/b")
        ) == false)
        #expect(BlazeDefaultTrustDelegate.isSameOrigin(
            original: URL(string: "http://api.example.com/a"),
            redirected: URL(string: "https://api.example.com/a")
        ) == false)
        #expect(BlazeDefaultTrustDelegate.isSameOrigin(
            original: URL(string: "ftp://files.example.com/a"),
            redirected: URL(string: "ftp://files.example.com:21/b")
        ) == false)
        #expect(BlazeDefaultTrustDelegate.isSameOrigin(
            original: URL(string: "ftp://files.example.com/a"),
            redirected: URL(string: "ftp://files.example.com/b")
        ) == true)
        #expect(BlazeDefaultTrustDelegate.isSameOrigin(original: nil, redirected: URL(string: "https://a.test")) == false)
    }

    @Test("BlazeDefaultTrustDelegate strips additionalSensitiveRedirectHeaders and forwards custom authenticationChallengeHandler")
    func delegateHeadersAndChallengeHandler() async {
        let challengeHandled = BlazeLock(0)
        let delegate = BlazeDefaultTrustDelegate(
            redirectPolicy: .followAll,
            additionalSensitiveRedirectHeaders: ["X-Internal-Secret"],
            authenticationChallengeHandler: { _ in
                challengeHandled.withLock { $0 += 1 }
                return (.cancelAuthenticationChallenge, nil)
            }
        )

        var redirected = URLRequest(url: URL(string: "https://other.test/next")!)
        redirected.setValue("secret", forHTTPHeaderField: "X-Internal-Secret")
        redirected.setValue("Bearer abc", forHTTPHeaderField: "Authorization")
        redirected.setValue("keep", forHTTPHeaderField: "X-Public")

        let dummySession = URLSession(configuration: .ephemeral)
        let dummyTask = dummySession.dataTask(with: URLRequest(url: URL(string: "https://origin.test/start")!))
        let httpRedirect = HTTPURLResponse(
            url: URL(string: "https://origin.test/start")!,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!

        let finalReq: URLRequest? = await withCheckedContinuation { cont in
            delegate.urlSession(
                dummySession,
                task: dummyTask,
                willPerformHTTPRedirection: httpRedirect,
                newRequest: redirected
            ) { req in
                cont.resume(returning: req)
            }
        }
        #expect(finalReq?.value(forHTTPHeaderField: "X-Internal-Secret") == nil)
        #expect(finalReq?.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(finalReq?.value(forHTTPHeaderField: "X-Public") == "keep")

        let space = URLProtectionSpace(
            host: "origin.test",
            port: 443,
            protocol: NSURLProtectionSpaceHTTPS,
            realm: nil,
            authenticationMethod: NSURLAuthenticationMethodServerTrust
        )
        let challenge = URLAuthenticationChallenge(
            protectionSpace: space,
            proposedCredential: nil,
            previousFailureCount: 0,
            failureResponse: nil,
            error: nil,
            sender: DummyAuthChallengeSender()
        )
        let sessionDisp = await withCheckedContinuation { cont in
            delegate.urlSession(dummySession, didReceive: challenge) { disp, _ in
                cont.resume(returning: disp)
            }
        }
        let taskDisp = await withCheckedContinuation { cont in
            delegate.urlSession(dummySession, task: dummyTask, didReceive: challenge) { disp, _ in
                cont.resume(returning: disp)
            }
        }
        #expect(sessionDisp == .cancelAuthenticationChallenge)
        #expect(taskDisp == .cancelAuthenticationChallenge)
        #expect(challengeHandled.value == 2)
        dummySession.invalidateAndCancel()
    }

    @Test("wasResponseDecodedByTransport checks the final network transaction and rejects empty metrics")
    func transportDecodingDetection() {
        let compressedTx = AuditMockTransactionMetrics(
            networkProtocolName: "h2",
            received: 40,
            afterDecoding: 120
        )
        let equalTx = AuditMockTransactionMetrics(
            networkProtocolName: "h2",
            received: 120,
            afterDecoding: 120
        )
        let nonNetworkTx = AuditMockTransactionMetrics(
            networkProtocolName: "h2",
            received: 10,
            afterDecoding: 50,
            fetchType: .localCache
        )
        #expect(BlazeClient.wasResponseDecodedByTransport(AuditMockTaskMetrics(transactions: [compressedTx]), deliveredByteCount: 120) == true)
        #expect(BlazeClient.wasResponseDecodedByTransport(AuditMockTaskMetrics(transactions: [compressedTx]), deliveredByteCount: 80) == false)
        #expect(BlazeClient.wasResponseDecodedByTransport(AuditMockTaskMetrics(transactions: [equalTx]), deliveredByteCount: 120) == false)
        // Redirect hop was compressed, final hop was not -> returns false
        #expect(BlazeClient.wasResponseDecodedByTransport(AuditMockTaskMetrics(transactions: [compressedTx, equalTx]), deliveredByteCount: 120) == false)
        // Fallback to .last when no transaction is .networkLoad
        #expect(BlazeClient.wasResponseDecodedByTransport(AuditMockTaskMetrics(transactions: [nonNetworkTx]), deliveredByteCount: 50) == true)
        // Empty transactions -> returns false
        #expect(BlazeClient.wasResponseDecodedByTransport(AuditMockTaskMetrics(transactions: []), deliveredByteCount: 10) == false)
    }

    @Test("BlazeExponentialBackoffPolicy supports full, equal, symmetric, and none jitter strategies")
    func backoffJitterStrategies() {
        let base = BlazeExponentialBackoffPolicy(
            baseDelay: 2.0,
            multiplier: 2.0,
            maxDelay: 10.0,
            jitterFactor: 0.25,
            jitterStrategy: .none
        )
        #expect(base.delay(forRetryAttempt: 0, randomUnit: 0.5) == 2.0)

        let full = BlazeExponentialBackoffPolicy(
            baseDelay: 2.0,
            multiplier: 2.0,
            maxDelay: 10.0,
            jitterFactor: 0.25,
            jitterStrategy: .full
        )
        #expect(full.delay(forRetryAttempt: 0, randomUnit: 0.0) == 1.0)
        #expect(full.delay(forRetryAttempt: 0, randomUnit: 1.0) == 2.0)

        let equal = BlazeExponentialBackoffPolicy(
            baseDelay: 2.0,
            multiplier: 2.0,
            maxDelay: 10.0,
            jitterFactor: 0.25,
            jitterStrategy: .equal
        )
        #expect(equal.delay(forRetryAttempt: 0, randomUnit: -1.0) == 1.0)
        #expect(equal.delay(forRetryAttempt: 0, randomUnit: 1.0) == 2.0)

        let sym = BlazeExponentialBackoffPolicy(
            baseDelay: 2.0,
            multiplier: 2.0,
            maxDelay: 10.0,
            jitterFactor: 0.25,
            jitterStrategy: .symmetric
        )
        #expect(sym.delay(forRetryAttempt: 0, randomUnit: 1.0) == 2.5)
    }

    @Test("BlazeResilientExecutor enforces maxTotalRetries and overallTimeout deadline")
    func executorRetryBudgetsAndDeadline() async throws {
        let metricRecorder = AuditMetricRecorder()
        let executorMaxRetries = BlazeResilientExecutor(
            baseURL: URL(string: "https://budget.test")!,
            exponentialBackoffPolicy: BlazeExponentialBackoffPolicy(
                maxRetries: 5,
                baseDelay: 0.005,
                maxDelay: 0.01,
                jitterStrategy: .none
            ),
            networkRetryPolicy: nil,
            overallTimeout: 10,
            maxTotalRetries: 1,
            requestAdapters: [],
            authRefreshHandler: nil,
            authCoordinator: BlazeAuthRefreshCoordinator(),
            circuitBreaker: nil,
            rateLimiter: nil,
            interceptors: [],
            redactedQueryParameters: [],
            metricsTracker: BlazeMetricTracker(isEnabled: true, sinks: [metricRecorder])
        )
        let attempts1 = BlazeLock(0)
        do {
            _ = try await executorMaxRetries.execute(
                requestID: UUID(),
                method: .get,
                baseRequest: URLRequest(url: URL(string: "https://budget.test/items")!),
                allowsRetry: true,
                allow304: false,
                captureBackendErrorBody: false
            ) { _ in
                attempts1.withLock { $0 += 1 }
                return BlazeAttemptOutcome<Int>.httpStatus(statusCode: 503, headers: BlazeHeaders(), bodyData: nil, metrics: nil)
            }
            Issue.record("Expected backendFailure")
        } catch let failure as BlazeResilientFailure {
            #expect(attempts1.value == 2)
            #expect(failure.retryCount == 1)
            #expect(failure.backoffWaitTimeMs > 0)
        }

        let executorDeadline = BlazeResilientExecutor(
            baseURL: URL(string: "https://budget.test")!,
            exponentialBackoffPolicy: BlazeExponentialBackoffPolicy(
                maxRetries: 3,
                baseDelay: 0.5,
                maxDelay: 1.0,
                jitterStrategy: .none
            ),
            networkRetryPolicy: nil,
            overallTimeout: 0.05,
            maxTotalRetries: 5,
            requestAdapters: [],
            authRefreshHandler: nil,
            authCoordinator: BlazeAuthRefreshCoordinator(),
            circuitBreaker: nil,
            rateLimiter: nil,
            interceptors: [],
            redactedQueryParameters: [],
            metricsTracker: BlazeMetricTracker(isEnabled: false)
        )
        let attempts2 = BlazeLock(0)
        do {
            _ = try await executorDeadline.execute(
                requestID: UUID(),
                method: .get,
                baseRequest: URLRequest(url: URL(string: "https://budget.test/slow")!),
                allowsRetry: true,
                allow304: false,
                captureBackendErrorBody: false
            ) { _ in
                attempts2.withLock { $0 += 1 }
                return BlazeAttemptOutcome<Int>.httpStatus(statusCode: 503, headers: BlazeHeaders(), bodyData: nil, metrics: nil)
            }
            Issue.record("Expected backendFailure")
        } catch let failure as BlazeResilientFailure {
            #expect(attempts2.value == 1)
            #expect(failure.retryCount == 0)
        }
    }

    @Test("BlazeResilientExecutor does not trip circuit breaker on offline errors and releases half-open probes")
    func offlineErrorsDoNotTripCircuitBreaker() async throws {
        let breaker = BlazeCircuitBreaker(
            policy: BlazeCircuitBreakerPolicy(failureThreshold: 1, cooldownDuration: 5.0)
        )
        let executor = BlazeResilientExecutor(
            baseURL: URL(string: "https://offline-breaker.test")!,
            exponentialBackoffPolicy: nil,
            networkRetryPolicy: nil,
            requestAdapters: [],
            authRefreshHandler: nil,
            authCoordinator: BlazeAuthRefreshCoordinator(),
            circuitBreaker: breaker,
            rateLimiter: nil,
            interceptors: [],
            redactedQueryParameters: [],
            metricsTracker: BlazeMetricTracker(isEnabled: false)
        )

        for code: URLError.Code in [.notConnectedToInternet, .internationalRoamingOff, .dataNotAllowed] {
            do {
                _ = try await executor.execute(
                    requestID: UUID(),
                    method: .get,
                    baseRequest: URLRequest(url: URL(string: "https://offline-breaker.test/items")!),
                    allowsRetry: false,
                    allow304: false,
                    captureBackendErrorBody: false
                ) { _ -> BlazeAttemptOutcome<Int> in
                    throw URLError(code)
                }
                Issue.record("Expected offline error")
            } catch let failure as BlazeResilientFailure {
                #expect(failure.error.errorType == .network)
            }
            #expect(await breaker.currentState(for: "offline-breaker.test") == .closed)
        }
    }

    @Test("BlazeClient fast-path cache hit records BlazeAPIMetric(isCacheHit: true), honors Vary: * and Pragma: no-cache")
    func clientCacheMetricsAndHeaders() async throws {
        #expect(BlazeClient.shouldSkipCacheStorage(
            headers: BlazeHeaders(["Vary": "Accept-Encoding, *"]),
            statusCode: 200,
            policy: .returnCacheDataElseLoad(maxAge: nil)
        ) == true)
        #expect(BlazeClient.shouldSkipCacheStorage(
            headers: BlazeHeaders(["Pragma": "no-cache"]),
            statusCode: 200,
            policy: .returnCacheDataElseLoad(maxAge: nil)
        ) == true)
        #expect(BlazeClient.shouldSkipCacheStorage(
            headers: BlazeHeaders(["Content-Type": "application/json"]),
            statusCode: 204,
            policy: .returnCacheDataElseLoad(maxAge: nil)
        ) == true)

        let host = "cache-audit-\(UUID().uuidString.lowercased()).test"
        let hitCount = BlazeLock(0)
        MockURLProtocol.register(host: host) { req in
            let n = hitCount.withLock { c -> Int in c += 1; return c }
            let url = req.url!
            if url.path == "/pragma" {
                let res = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Pragma": "no-cache", "ETag": "\"p1\""]
                )!
                return (res, Data(#"{"ok":true}"#.utf8))
            }
            let res = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Cache-Control": "max-age=60"]
            )!
            return (res, Data(#"{"name":"v\#(n)"}"#.utf8))
        }
        defer { MockURLProtocol.unregister(host: host) }

        let sink = AuditMetricRecorder()
        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableMetricsTracking: true,
                maxTotalRetries: 2,
                responseCacheMemoryLimitBytes: 1024 * 64,
                additionalSensitiveRedirectHeaders: ["X-Secret"],
                allowsConstrainedNetworkAccess: true,
                allowsExpensiveNetworkAccess: true,
                allowsCellularAccess: true,
                httpMaximumConnectionsPerHost: 4,
                protocolClasses: [MockURLProtocol.self],
                metricSinks: [sink]
            )
        )

        let r1 = try await client.send(AuditGetRequest<AuditModelA>(path: "/user", cachePolicy: .returnCacheDataElseLoad(maxAge: 60))).value
        let r2 = try await client.send(AuditGetRequest<AuditModelA>(path: "/user", cachePolicy: .returnCacheDataElseLoad(maxAge: 60)))
        #expect(r1.name == "v1")
        #expect(r2.value.name == "v1")
        #expect(r2.metric?.isCacheHit == true)

        _ = try await client.send(AuditGetRequest<AuditEnvelope>(path: "/pragma", cachePolicy: .revalidateETag))
        _ = try await client.send(AuditGetRequest<AuditEnvelope>(path: "/pragma", cachePolicy: .returnCacheDataElseLoad(maxAge: 60)))
        #expect(hitCount.value == 3)

        let clientNoMetrics = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableMetricsTracking: false,
                responseCacheMemoryLimitBytes: 1024 * 64,
                protocolClasses: [MockURLProtocol.self]
            )
        )
        _ = try await clientNoMetrics.send(AuditGetRequest<AuditModelA>(path: "/nom", cachePolicy: .returnCacheDataElseLoad(maxAge: 60)))
        let cachedNoMetric = try await clientNoMetrics.send(AuditGetRequest<AuditModelA>(path: "/nom", cachePolicy: .returnCacheDataElseLoad(maxAge: 60)))
        #expect(cachedNoMetric.metric == nil)
    }

    @Test("Adapter-injected Authorization isolates API cache keys, coalescing keys, and post-401 refreshed cache storage")
    func adapterCacheAndCoalescingIsolation() async throws {
        let host = "adapter-cache-\(UUID().uuidString.lowercased()).test"
        let serverCalls = BlazeLock(0)
        MockURLProtocol.register(host: host) { req in
            let auth = req.value(forHTTPHeaderField: "Authorization") ?? "none"
            if req.url?.path == "/refreshable" && auth == "Bearer expired-token" {
                let res = HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
                return (res, Data())
            }
            serverCalls.withLock { $0 += 1 }
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Cache-Control": "max-age=60"]
            )!
            return (res, Data(#"{"name":"\#(auth)"}"#.utf8))
        }
        defer { MockURLProtocol.unregister(host: host) }

        let tokenAdapter = AuditSwitchableTokenAdapter(initialToken: "user-A", nextTokenOnRefresh: "fresh-user-token")
        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableRequestCoalescing: true,
                defaultCachePolicy: .returnCacheDataElseLoad(maxAge: 60),
                responseCacheMemoryLimitBytes: 1024 * 64,
                protocolClasses: [MockURLProtocol.self],
                requestAdapters: [tokenAdapter],
                authRefreshHandler: tokenAdapter
            )
        )

        let userA = try await client.request(AuditGetRequest<AuditModelA>(path: "/profile"))
        #expect(userA.name == "Bearer user-A")

        tokenAdapter.setToken("user-B")
        let userB = try await client.request(AuditGetRequest<AuditModelA>(path: "/profile"))
        #expect(userB.name == "Bearer user-B")
        #expect(serverCalls.value == 2)

        // Switching back to user-A must hit user-A's isolated cache without touching the server
        tokenAdapter.setToken("user-A")
        let userACached = try await client.request(AuditGetRequest<AuditModelA>(path: "/profile"))
        #expect(userACached.name == "Bearer user-A")
        #expect(serverCalls.value == 2)

        // Post-401 refresh caches under the refreshed Authorization header (finalHeaders), not the expired token
        tokenAdapter.setToken("expired-token")
        let refreshed = try await client.request(AuditGetRequest<AuditModelA>(path: "/refreshable"))
        #expect(refreshed.name == "Bearer fresh-user-token")
        let refreshedCached = try await client.request(AuditGetRequest<AuditModelA>(path: "/refreshable"))
        #expect(refreshedCached.name == "Bearer fresh-user-token")
        #expect(serverCalls.value == 3)
    }

    @Test("BlazeClient enforces maxResponseBodyBytes on both raw and Brotli-decompressed payloads")
    func maxResponseBodyBytesEnforcement() async throws {
        let host = "max-bytes-\(UUID().uuidString.lowercased()).test"
        let uncompressed = Data(#"{"name":"\#(String(repeating: "a", count: 512))"}"#.utf8)
        let compressed = try BlazeBrotliCodec.compress(uncompressed)
        #expect(compressed.count < uncompressed.count)

        MockURLProtocol.register(host: host) { req in
            if req.url?.path == "/compressed" {
                let res = HTTPURLResponse(
                    url: req.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Encoding": "br"]
                )!
                return (res, compressed)
            }
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (res, uncompressed)
        }
        defer { MockURLProtocol.unregister(host: host) }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableBrotliCompression: true,
                maxResponseBodyBytes: compressed.count,
                protocolClasses: [MockURLProtocol.self]
            )
        )

        await #expect(throws: BlazeError.self) {
            _ = try await client.request(AuditGetRequest<AuditModelA>(path: "/raw"))
        }
        await #expect(throws: BlazeError.self) {
            _ = try await client.request(AuditGetRequest<AuditModelA>(path: "/compressed"))
        }
    }

    @Test("measureRender preserves @MainActor caller isolation on both BlazeClient and BlazeMetricTracker")
    @MainActor
    func measureRenderPreservesMainActorIsolation() async throws {
        let tracker = BlazeMetricTracker(isEnabled: true)
        let client = BlazeClient(
            configuration: BlazeConfiguration(baseURL: URL(string: "https://render.test")!, enableMetricsTracking: true),
            metricsTracker: tracker
        )
        let reqID = UUID()
        let cResult = await client.measureRender(requestID: reqID) {
            MainActor.assertIsolated()
            return 101
        }
        let tResult = await tracker.measureRender(requestID: reqID) {
            MainActor.assertIsolated()
            return 202
        }
        #expect(cResult == 101)
        #expect(tResult == 202)
    }

    @Test("BlazeJSONParser pools standard JSONDecoders safely across strategies and handles custom strategies")
    func jsonParserStandardPoolCoverage() async throws {
        let payload = Data(#"{"user_name":"blaze","created_at":"2026-01-01T00:00:00Z"}"#.utf8)
        let parser = BlazeJSONParser(
            useZippyJSON: false,
            options: BlazeJSONDecodingOptions(keyDecodingStrategy: .convertFromSnakeCase, dateDecodingStrategy: .iso8601)
        )

        // Concurrent decodes (> pool cap of 4) exercising pool hit, miss, and cap-4 return path
        try await withThrowingTaskGroup(of: AuditDateRecord.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    try parser.decode(AuditDateRecord.self, from: payload)
                }
            }
            for try await decoded in group {
                #expect(decoded.userName == "blaze")
            }
        }

        // Custom key + custom/formatted date strategies bypass standardDecoderPool cleanly
        let epochPayload = Data(#"{"user_name":"epoch","created_at":1700000000}"#.utf8)
        let customKeyParser = BlazeJSONParser(
            useZippyJSON: false,
            options: BlazeJSONDecodingOptions(
                keyDecodingStrategy: .custom { keys in
                    let raw = keys.last?.stringValue ?? ""
                    let mapped = raw == "user_name" ? "userName" : (raw == "created_at" ? "createdAt" : raw)
                    return AuditDynamicKey(stringValue: mapped)!
                },
                dateDecodingStrategy: .secondsSince1970
            )
        )
        #expect(try customKeyParser.decode(AuditDateRecord.self, from: epochPayload).userName == "epoch")

        let customDateParser = BlazeJSONParser(
            useZippyJSON: false,
            options: BlazeJSONDecodingOptions(
                keyDecodingStrategy: .convertFromSnakeCase,
                dateDecodingStrategy: .custom { decoder in
                    let container = try decoder.singleValueContainer()
                    let ts = try container.decode(Double.self)
                    return Date(timeIntervalSince1970: ts)
                }
            )
        )
        #expect(try customDateParser.decode(AuditDateRecord.self, from: epochPayload).userName == "epoch")

        // Also cover remaining pooled enum modes (millisecondsSince1970 & deferredToDate + useDefaultKeys)
        struct SimpleTimestamp: Codable { let createdAt: Date }
        let msParser = BlazeJSONParser(
            useZippyJSON: false,
            options: BlazeJSONDecodingOptions(keyDecodingStrategy: .useDefaultKeys, dateDecodingStrategy: .millisecondsSince1970)
        )
        #expect(try msParser.decode(SimpleTimestamp.self, from: Data(#"{"createdAt":1000}"#.utf8)).createdAt.timeIntervalSince1970 == 1.0)
        let defParser = BlazeJSONParser(
            useZippyJSON: false,
            options: BlazeJSONDecodingOptions(keyDecodingStrategy: .useDefaultKeys, dateDecodingStrategy: .deferredToDate)
        )
        _ = try defParser.decode(SimpleTimestamp.self, from: Data(#"{"createdAt":0}"#.utf8))
    }

    @Test("BlazeInFlightCoalescer isolates same key across different Response types and fans out progress to all callers")
    func coalescerTypeIsolationAndProgressFanout() async throws {
        let coalescer = BlazeInFlightCoalescer()

        async let resA: AuditModelA = coalescer.run(key: "shared-key") {
            try await Task.sleep(for: .milliseconds(30))
            return AuditModelA(name: "alpha")
        }
        async let resB: AuditModelB = coalescer.run(key: "shared-key") {
            try await Task.sleep(for: .milliseconds(30))
            return AuditModelB(count: 42)
        }
        let (a, b) = try await (resA, resB)
        #expect(a == AuditModelA(name: "alpha"))
        #expect(b == AuditModelB(count: 42))

        let p1 = BlazeLock<[BlazeTransferProgress]>([])
        let p2 = BlazeLock<[BlazeTransferProgress]>([])
        async let first: Int = coalescer.run(
            key: "fanout-key",
            onProgress: { prog in p1.withLock { $0.append(prog) } }
        ) { emit in
            try await Task.sleep(for: .milliseconds(40))
            emit(BlazeTransferProgress(bytesTransferred: 50, totalBytesExpected: 100))
            emit(BlazeTransferProgress(bytesTransferred: 100, totalBytesExpected: 100))
            return 7
        }
        try await Task.sleep(for: .milliseconds(10))
        async let second: Int = coalescer.run(
            key: "fanout-key",
            onProgress: { prog in p2.withLock { $0.append(prog) } }
        ) { _ in
            Issue.record("Joiner operation should not run")
            return 99
        }
        let (v1, v2) = try await (first, second)
        #expect(v1 == 7 && v2 == 7)
        #expect(p1.value.count == 2)
        #expect(p2.value.count == 2)
    }

    @Test("BlazeClient.download retries 503 with backoff and emits upload progress over loopback HTTP server")
    func downloadRetriesAndRealUploadProgress() async throws {
        let host = "dl-retry-\(UUID().uuidString.lowercased()).test"
        let dlAttempt = BlazeLock(0)
        MockURLProtocol.register(host: host) { req in
            let n = dlAttempt.withLock { c -> Int in c += 1; return c }
            if n == 1 {
                let res = HTTPURLResponse(url: req.url!, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (res, Data())
            }
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (res, Data("DOWNLOADED".utf8))
        }
        defer { MockURLProtocol.unregister(host: host) }

        let sink = AuditMetricRecorder()
        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableMetricsTracking: true,
                enableExponentialBackoffRetry: true,
                exponentialBackoffPolicy: BlazeExponentialBackoffPolicy(maxRetries: 2, baseDelay: 0.01, maxDelay: 0.02),
                protocolClasses: [MockURLProtocol.self],
                metricSinks: [sink]
            )
        )
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("dl-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: dest) }
        let dlRes = try await client.download(AuditGetRequest<Data>(path: "/file"), to: dest).value
        #expect(dlRes.statusCode == 200)
        #expect(try Data(contentsOf: dest) == Data("DOWNLOADED".utf8))
        #expect(dlAttempt.value == 2)

        // Real loopback HTTP server upload covering handle.progress yield
        let server = try LoopbackHTTPUploadServer()
        defer { server.stop() }
        let uploadClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "http://127.0.0.1:\(server.port)")!,
                enableHTTP3: false
            )
        )
        let uploadPayload = Data(repeating: 0x41, count: 8192)
        let handle = uploadClient.upload(AuditUploadRequest(body: .data(uploadPayload)))
        let progressEvents = BlazeLock<[BlazeTransferProgress]>([])
        let drainTask = Task {
            for await prog in handle.progress {
                progressEvents.withLock { $0.append(prog) }
            }
        }
        let uploadResponse = try await handle.value
        await drainTask.value
        #expect(uploadResponse.value.ok == true)
        #expect(!progressEvents.value.isEmpty)
    }

    @Test("BlazeClient.streamNDJSON parses multi-chunk JSONL lines, ignores empty/CRLF lines, decodes trailing line, and handles errors")
    func streamNDJSONCoverage() async throws {
        let host = "ndjson-\(UUID().uuidString.lowercased()).test"
        ChunkedMockURLProtocol.register(
            host: host,
            plan: ChunkedMockURLProtocol.ChunkPlan(
                statusCode: 200,
                headers: ["Content-Type": "application/x-ndjson"],
                chunks: [
                    Data("{\"id\":1,\"created_at\":\"2026-01-01T00:00:00Z\"}\n{\"i".utf8),
                    Data("d\":2}\r\n\n  \t \n{\"id\":3}".utf8)
                ],
                chunkDelay: 0.005,
                trailingError: nil
            )
        )
        defer { ChunkedMockURLProtocol.unregister(host: host) }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableZippyJSON: false,
                protocolClasses: [ChunkedMockURLProtocol.self]
            )
        )

        var records: [AuditNDJSONRecord] = []
        let opts = BlazeJSONDecodingOptions(keyDecodingStrategy: .convertFromSnakeCase, dateDecodingStrategy: .iso8601)
        for try await item in client.streamNDJSON(
            AuditGetRequest<Data>(path: "/events"),
            as: AuditNDJSONRecord.self,
            options: opts
        ) {
            records.append(item)
        }
        #expect(records.count == 3)
        #expect(records.map(\.id) == [1, 2, 3])
        #expect(records[0].createdAt != nil)

        let badHost = "ndjson-bad-\(UUID().uuidString.lowercased()).test"
        ChunkedMockURLProtocol.register(
            host: badHost,
            plan: ChunkedMockURLProtocol.ChunkPlan(
                statusCode: 200,
                headers: ["Content-Type": "application/x-ndjson"],
                chunks: [Data("{broken-json}\n".utf8)],
                chunkDelay: 0,
                trailingError: nil
            )
        )
        defer { ChunkedMockURLProtocol.unregister(host: badHost) }
        let badClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(badHost)")!,
                protocolClasses: [ChunkedMockURLProtocol.self]
            )
        )
        await #expect(throws: Error.self) {
            for try await _ in badClient.streamNDJSON(AuditGetRequest<Data>(path: "/bad"), as: AuditNDJSONRecord.self) {}
        }
    }

    @Test("BlazeWebSocketClient retries reconnect across multiple attempts, cancels queued outbound waiters cleanly, and handles flush")
    func webSocketReconnectAndFlushEdges() async throws {
        // 1. Rebuild failure when all reconnect attempts return nil -> triggers handleTerminalFailure
        let failingWS = BlazeWebSocketClient(
            configuration: BlazeWebSocketConfiguration(
                url: URL(string: "ws://127.0.0.1:1/ws")!,
                autoReconnect: true,
                maxReconnectAttempts: 2,
                reconnectBaseDelay: 0.01,
                waitForConnectivityBeforeReconnect: false,
                requestAdapters: [AuditFailingAdapter(failOnAttempt: 1, onAttempt1Start: nil)]
            )
        )
        var observedFailed = false
        let stateStream = await failingWS.stateUpdates()
        await failingWS.connect()
        for await st in stateStream {
            if case .failed = st {
                observedFailed = true
                break
            }
        }
        #expect(observedFailed)
        await failingWS.disconnect()

        // 2. Multi-attempt reconnect succeeds on attempt 2 after attempt 1 fails
        let server = try AuditLoopbackWSServer()
        defer { server.stop() }
        let transientAdapter = AuditFailOnlyAttemptOneAdapter()
        let recoveringWS = BlazeWebSocketClient(
            configuration: BlazeWebSocketConfiguration(
                url: URL(string: "ws://127.0.0.1:\(server.port)/chat")!,
                autoReconnect: true,
                maxReconnectAttempts: 2,
                reconnectBaseDelay: 0.01,
                waitForConnectivityBeforeReconnect: false,
                requestAdapters: [transientAdapter]
            )
        )
        let recoverStates = await recoveringWS.stateUpdates()
        let sawInitialConnect = BlazeLock(false)
        let watchTask = Task {
            for await st in recoverStates {
                if case .connected = st {
                    if !sawInitialConnect.value {
                        sawInitialConnect.setValue(true)
                        server.dropAllConnections()
                    } else {
                        break
                    }
                }
            }
        }
        await recoveringWS.connect()
        try? await Task.sleep(for: .milliseconds(350))
        watchTask.cancel()
        await recoveringWS.disconnect()
        #expect(transientAdapter.attemptsSeen.value.contains(1))
        #expect(transientAdapter.attemptsSeen.value.contains(2))

        // 3. Manual disconnect mid-rebuildTask
        let rebuildBox = BlazeLock<BlazeWebSocketClient?>(nil)
        let raceWS = BlazeWebSocketClient(
            configuration: BlazeWebSocketConfiguration(
                url: URL(string: "ws://127.0.0.1:1/ws")!,
                autoReconnect: false,
                reconnectBaseDelay: 0.001,
                waitForConnectivityBeforeReconnect: false,
                requestAdapters: [AuditFailingAdapter(failOnAttempt: nil) {
                    if let client = rebuildBox.value {
                        await client.disconnect()
                    }
                }]
            )
        )
        rebuildBox.setValue(raceWS)
        let taskResult = await raceWS.performReconnectStep(
            attempt: 1,
            classifiedError: .cancelled,
            httpStatus: nil,
            seenAuthGeneration: 0
        )
        #expect(taskResult == nil)

        // 4. Flush outbound buffer + deterministic send-turn waiter queueing, cancellation & disconnect cleanup
        let ws = BlazeWebSocketClient(
            configuration: BlazeWebSocketConfiguration(
                url: URL(string: "ws://127.0.0.1:\(server.port)/chat")!,
                autoReconnect: false,
                maxBufferedOutboundMessages: 50
            )
        )
        let big = String(repeating: "x", count: 8192)
        for i in 0..<25 {
            try? await ws.send(text: "\(i):\(big)")
        }
        let openStates = await ws.stateUpdates()
        let connectedGate = BlazeLock(false)
        let waiterTask = Task {
            for await st in openStates {
                if case .connected = st {
                    connectedGate.setValue(true)
                    await ws.disconnect()
                    break
                }
            }
        }
        await ws.connect()
        _ = await waiterTask.value

        // Deterministically hold the outbound send turn so waiters suspend inside outboundWaiters
        let queueWS = BlazeWebSocketClient(
            configuration: BlazeWebSocketConfiguration(
                url: URL(string: "ws://127.0.0.1:\(server.port)/chat")!,
                autoReconnect: false,
                maxBufferedOutboundMessages: 10
            )
        )
        try await queueWS.acquireSendTurn()

        // Suspended waiter #1: cancelled while waiting in outboundWaiters -> hits onCancel + removeOutboundWaiter
        let cancelledSend = Task {
            try await queueWS.send(text: "cancelled-waiter")
        }
        try await Task.sleep(for: .milliseconds(25))
        cancelledSend.cancel()
        _ = try? await cancelledSend.value
        try await Task.sleep(for: .milliseconds(25))

        // Suspended waiter #2 & flush task: remain queued until disconnect() fails pendingWaiters + flushOutboundBuffer catch
        let disconnectedSend = Task {
            try await queueWS.send(text: "disconnected-waiter")
        }
        let blockedFlush = Task {
            await queueWS.flushOutboundBuffer(forTaskIdentifier: -1)
        }
        try await Task.sleep(for: .milliseconds(25))
        await queueWS.disconnect()
        _ = try? await disconnectedSend.value
        await blockedFlush.value
        await queueWS.releaseSendTurn()
    }

    @Test("BlazeMediaPrefetchManager enforces Low Power Mode, constrained network, and updatePolicy")
    func prefetchPolicyChecks() async throws {
        let host = "prefetch-policy-\(UUID().uuidString.lowercased()).test"
        let hits = BlazeLock(0)
        MockURLProtocol.register(host: host) { req in
            hits.withLock { $0 += 1 }
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (res, Data([1, 2, 3]))
        }
        defer { MockURLProtocol.unregister(host: host) }

        let cdn = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                allowsConstrainedNetworkAccess: true,
                allowsExpensiveNetworkAccess: true,
                allowsCellularAccess: true,
                httpMaximumConnectionsPerHost: 2,
                redirectPolicy: .followAll,
                additionalSensitiveRedirectHeaders: ["X-CDN-Key"],
                maxTotalRetries: 1,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        defer { cdn.clearCaches() }

        let defaultMgr = BlazeMediaPrefetchManager(
            client: cdn,
            policy: BlazePrefetchPolicy(respectLowPowerMode: true)
        )
        _ = await defaultMgr.prefetch([.image(BlazeCDNImageRequest(path: "/default-lpm.png"))])

        let lpmFlag = BlazeLock(true)
        let monitor = BlazeConnectivityMonitor(startImmediately: false)
        let manager = BlazeMediaPrefetchManager(
            client: cdn,
            policy: BlazePrefetchPolicy(respectLowPowerMode: true, respectConstrainedNetwork: true),
            connectivityMonitor: monitor,
            isLowPowerModeProvider: { lpmFlag.value }
        )
        let assets: [BlazePrefetchAsset] = [.image(BlazeCDNImageRequest(path: "/a.png"))]
        await manager.registerAppLaunchAssets(assets)

        let launchSkip = await manager.runAppLaunchPrefetch()
        #expect(launchSkip.skipped == 1)
        let batchSkip = await manager.prefetch(assets)
        #expect(batchSkip.skipped == 1)
        #expect(hits.value <= 1)

        lpmFlag.setValue(false)
        monitor.applyStatus(BlazeConnectivityStatus(isConnected: true, interfaceType: .wifi, isExpensive: false, isConstrained: true))
        let constrainedSkip = await manager.prefetch(assets)
        #expect(constrainedSkip.skipped == 1)

        await manager.updatePolicy(
            BlazePrefetchPolicy(respectLowPowerMode: false, respectConstrainedNetwork: false),
            connectivityMonitor: monitor
        )
        let executed = await manager.prefetch(assets, destination: .diskCache)
        #expect(executed.succeeded == 1)
        #expect(executed.skipped == 0)
    }

    @Test("BlazeQueryBuilder escapes non-unreserved bytes in added path segments while preserving existing %2F")
    func queryBuilderPathEncoding() throws {
        let built = try BlazeQueryBuilder()
            .addingPathComponent("folder name")
            .addingPathComponent("a/b")
            .buildURL(baseURL: URL(string: "https://api.test/v1")!, relativePath: "/items/pre%2Fencoded")
        #expect(built.absoluteString == "https://api.test/v1/items/pre%2Fencoded/folder%20name/a/b")
    }

    @Test("BlazeImage updates geometry on resize and deallocates purge observer cleanly")
    @MainActor
    func blazeImageResizeAndDeinit() async throws {
        let host = "img-resize-\(UUID().uuidString.lowercased()).test"
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8))
        let png = renderer.pngData { ctx in
            UIColor.blue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        MockURLProtocol.register(host: host) { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "image/png"])!
            return (res, png)
        }
        defer { MockURLProtocol.unregister(host: host) }

        let cdn = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        defer { cdn.clearCaches() }

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
        let hosting = UIHostingController(
            rootView: AnyView(
                BlazeImage(client: cdn, path: "/pic.png")
                    .frame(width: 80, height: 80)
            )
        )
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        hosting.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(120))

        hosting.rootView = AnyView(
            BlazeImage(client: cdn, path: "/pic.png")
                .frame(width: 140, height: 140)
        )
        hosting.view.setNeedsLayout()
        hosting.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(120))

        hosting.rootView = AnyView(EmptyView())
        hosting.view.setNeedsLayout()
        hosting.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))

        hosting.view.removeFromSuperview()
        window.rootViewController = nil
        window.isHidden = true

        // Direct lifecycle check verifying BlazeImagePurgeObserver observes notifications and cleans up in deinit
        let fired = BlazeLock(0)
        do {
            let observer = BlazeImagePurgeObserver()
            observer.configure(client: cdn) {
                fired.withLock { $0 += 1 }
            }
            cdn.purgeInMemoryAssets(reason: .uiApplicationMemoryWarning)
            try await Task.sleep(for: .milliseconds(30))
        }
        cdn.purgeInMemoryAssets(reason: .uiApplicationMemoryWarning)
        try await Task.sleep(for: .milliseconds(30))
        #expect(fired.value == 1)
    }

    @Test("BlazeUserAgentProvider sanitizes internal whitespace and reacts to cellular radio changes only when cellular is active")
    func userAgentWhitespaceAndRadioChange() async throws {
        let provider = BlazeUserAgentProvider(
            configuration: BlazeUserAgentConfiguration(
                appName: "Staff Bow",
                appVersionOverride: "2.0 beta",
                buildVersionOverride: "100 rc1",
                networkTypeOverride: "Wi Fi",
                additionalTokens: ["Region Name": "US East"],
                rawCustomSuffixes: ["(Mobile; iOS)"]
            ),
            startMonitoring: false
        )
        let ua = provider.userAgentString()
        #expect(ua.contains("Staff_Bow/2.0_beta"))
        #expect(ua.contains("Build/100_rc1"))
        #expect(ua.contains("Network/Wi_Fi"))
        #expect(ua.contains("Region_Name/US_East"))
        #expect(ua.hasSuffix("(Mobile; iOS)"))

        let dynamicProvider = BlazeUserAgentProvider(
            configuration: .default,
            startMonitoring: true
        )
        dynamicProvider.applyPathStatus(isSatisfied: true, isWiFi: true, isWiredEthernet: false, isCellular: false)
        #expect(dynamicProvider.networkType == "WiFi")
        // Non-cellular active -> radio change must not override WiFi
        dynamicProvider.refreshCellularNetworkTypeIfActive(resolvedCellularGeneration: "5G")
        #expect(dynamicProvider.networkType == "WiFi")

        // Cellular active -> radio change updates detected network type and invalidates cached UA
        dynamicProvider.applyPathStatus(isSatisfied: true, isWiFi: false, isWiredEthernet: false, isCellular: true)
        dynamicProvider.refreshCellularNetworkTypeIfActive(resolvedCellularGeneration: "5G")
        #expect(dynamicProvider.networkType == "5G")
        // Idempotent repeat call hits early-return guard branch when radio type hasn't changed
        dynamicProvider.refreshCellularNetworkTypeIfActive(resolvedCellularGeneration: "5G")
        #expect(dynamicProvider.userAgentString().contains("Network/5G"))

        // Default nil parameter triggers live CoreTelephony resolution fallback
        dynamicProvider.refreshCellularNetworkTypeIfActive()
        #expect(!dynamicProvider.networkType.isEmpty)

        // Notification observer fires refreshCellularNetworkTypeIfActive safely while provider is alive
        NotificationCenter.default.post(name: .CTServiceRadioAccessTechnologyDidChange, object: nil)
        try await Task.sleep(for: .milliseconds(30))
        _ = dynamicProvider.userAgentString()
    }

    @Test("BlazeHeaders deterministic multi-value, subscript, mergingDefaults, and apply(to:) coverage")
    func headersDeterministicCoverage() {
        var headers: BlazeHeaders = ["Accept": "application/json"]
        headers.add("Set-Cookie", value: "a=1")
        headers.add("Set-Cookie", value: "b=2")
        headers["X-Remove"] = "temp"
        headers["X-Remove"] = nil
        #expect(headers["Set-Cookie"] == "a=1, b=2")
        #expect(headers.values(for: "set-cookie") == ["a=1", "b=2"])
        #expect(headers.totalEntryCount == 3)

        let defaults = BlazeHeaders(["Accept": "text/plain", "X-Default": "yes"])
        let merged = headers.mergingDefaults(defaults)
        #expect(merged["Accept"] == "application/json")
        #expect(merged["X-Default"] == "yes")
        #expect(merged.dictionary["Set-Cookie"] == "a=1, b=2")

        var urlRequest = URLRequest(url: URL(string: "https://headers.test")!)
        merged.apply(to: &urlRequest)
        #expect(urlRequest.value(forHTTPHeaderField: "X-Default") == "yes")
    }
}

private final class DummyAuthChallengeSender: NSObject, URLAuthenticationChallengeSender {
    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
    func cancel(_ challenge: URLAuthenticationChallenge) {}
}
