import Foundation
import Network
import Nuke
import Testing
import UIKit
@testable import Blaze

// MARK: - Loopback HTTP Test Server

private final class ParityLoopbackHTTPServer: @unchecked Sendable {
    struct Reply: Sendable {
        let statusCode: Int
        let reasonPhrase: String
        let headers: [(String, String)]
        let body: Data

        init(
            statusCode: Int,
            reasonPhrase: String = "OK",
            headers: [(String, String)] = [],
            body: Data = Data()
        ) {
            self.statusCode = statusCode
            self.reasonPhrase = reasonPhrase
            self.headers = headers
            self.body = body
        }
    }

    typealias Handler = @Sendable (_ method: String, _ path: String, _ requestHeaders: [String: String], _ body: Data, _ callIndex: Int) -> Reply

    private let listener: NWListener
    private let queue = DispatchQueue(label: "blaze.parity.loopback.http")
    private let portLock = BlazeLock<UInt16>(0)
    private let callCountLock = BlazeLock(0)
    private let readySemaphore = DispatchSemaphore(value: 0)
    private let handler: Handler

    var port: UInt16 { portLock.value }
    var baseURL: URL { URL(string: "http://127.0.0.1:\(port)")! }
    var totalRequestsHandled: Int { callCountLock.value }

    init(handler: @escaping Handler) throws {
        self.handler = handler
        self.listener = try NWListener(using: .tcp, on: .any)
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                if let assigned = self.listener.port?.rawValue {
                    self.portLock.setValue(assigned)
                }
                self.readySemaphore.signal()
            case .failed:
                self.readySemaphore.signal()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }
        listener.start(queue: queue)
        _ = readySemaphore.wait(timeout: .now() + 3)
    }

    deinit {
        listener.cancel()
    }

    func stop() {
        listener.cancel()
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        let bufferLock = BlazeLock(Data())

        @Sendable func receiveLoop() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] chunk, _, isComplete, _ in
                guard let self else {
                    connection.cancel()
                    return
                }
                if let chunk, !chunk.isEmpty {
                    let current = bufferLock.withLock { buf -> Data in
                        buf.append(chunk)
                        return buf
                    }
                    if let headerRange = current.range(of: Data("\r\n\r\n".utf8)) {
                        let headerData = current[..<headerRange.lowerBound]
                        let headerText = String(decoding: headerData, as: UTF8.self)
                        let lines = headerText.components(separatedBy: "\r\n")
                        let requestLineParts = (lines.first ?? "").split(separator: " ", omittingEmptySubsequences: true)
                        let method = requestLineParts.count > 0 ? String(requestLineParts[0]) : "GET"
                        let path = requestLineParts.count > 1 ? String(requestLineParts[1]) : "/"

                        var reqHeaders: [String: String] = [:]
                        for line in lines.dropFirst() {
                            if let colonIndex = line.firstIndex(of: ":") {
                                let name = String(line[..<colonIndex]).trimmingCharacters(in: .whitespaces).lowercased()
                                let value = String(line[line.index(after: colonIndex)...]).trimmingCharacters(in: .whitespaces)
                                reqHeaders[name] = value
                            }
                        }

                        let contentLength = reqHeaders["content-length"].flatMap(Int.init) ?? 0
                        let bodyStart = headerRange.upperBound
                        let availableBodyCount = current.count - bodyStart
                        if availableBodyCount >= contentLength {
                            let bodyEnd = bodyStart + contentLength
                            let bodyData = contentLength > 0 ? Data(current[bodyStart..<bodyEnd]) : Data()
                            let callIndex = self.callCountLock.withLock { count -> Int in
                                let currentIdx = count
                                count += 1
                                return currentIdx
                            }
                            let reply = self.handler(method, path, reqHeaders, bodyData, callIndex)
                            var head = "HTTP/1.1 \(reply.statusCode) \(reply.reasonPhrase)\r\n"
                            head += "Content-Length: \(reply.body.count)\r\n"
                            head += "Connection: close\r\n"
                            for (k, v) in reply.headers {
                                head += "\(k): \(v)\r\n"
                            }
                            head += "\r\n"
                            var wire = Data(head.utf8)
                            wire.append(reply.body)
                            connection.send(content: wire, completion: .contentProcessed { _ in
                                connection.cancel()
                            })
                            return
                        }
                    }
                }
                if !isComplete {
                    receiveLoop()
                } else {
                    connection.cancel()
                }
            }
        }
        receiveLoop()
    }
}

// MARK: - Suite

@Suite("Blaze Production Improvements & Parity Tests", .serialized)
struct BlazeProductionImprovementsAndParityTests {

    private struct SearchParams: Encodable, Sendable {
        struct Filter: Encodable, Sendable {
            let active: Bool
        }
        let tags: [String]
        let filter: Filter
        let includeArchived: Bool
        let createdAfter: Date
    }

    private struct EndpointResultDTO: Decodable, Sendable, Equatable {
        let matched: Int
    }

    private enum SearchRouterEndpoint: BlazeEndpoint {
        typealias Response = EndpointResultDTO
        case search(SearchParams)

        var method: BlazeHTTPMethod { .get }
        var path: String { "/v1/search" }
        var query: BlazeQueryBuilder {
            switch self {
            case .search(let params):
                let encoder = BlazeQueryEncoder(
                    arrayEncoding: .brackets,
                    boolEncoding: .numeric,
                    keyEncodingStrategy: .convertToSnakeCase,
                    dateEncodingStrategy: .iso8601
                )
                return (try? Self.query(params, encoder: encoder)) ?? BlazeQueryBuilder()
            }
        }
    }

    @Test("BlazeQueryEncoder strategies and BlazeEndpoint router encoding")
    func queryEncoderAndEndpointRouter() async throws {
        let host = "query-endpoint-\(UUID().uuidString.lowercased()).blaze.local"
        defer { MockURLProtocol.unregister(host: host) }

        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let params = SearchParams(
            tags: ["swift", "ios"],
            filter: .init(active: true),
            includeArchived: false,
            createdAfter: fixedDate
        )

        // Verify all array/bool encodings directly
        let noBracketsComma = BlazeQueryEncoder(
            arrayEncoding: .commaSeparated,
            boolEncoding: .literal,
            keyEncodingStrategy: .convertToSnakeCase,
            dateEncodingStrategy: .iso8601
        )
        let commaPairs = try noBracketsComma.encodePairs(params)
        let commaDict = Dictionary(commaPairs.map { ($0.name, $0.value) }, uniquingKeysWith: { _, rhs in rhs })
        #expect(commaDict["tags"] == "swift,ios")
        #expect(commaDict["include_archived"] == "false")
        #expect(commaDict["filter[active]"] == "true")

        let noBracketsRepeat = BlazeQueryEncoder(
            arrayEncoding: .noBrackets,
            boolEncoding: .numeric
        )
        let repeatPairs = try noBracketsRepeat.encodePairs(params)
        #expect(repeatPairs.filter { $0.name == "tags" }.map(\.value) == ["swift", "ios"])
        #expect(repeatPairs.first { $0.name == "includeArchived" }?.value == "0")

        // Verify end-to-end BlazeEndpoint through BlazeClient
        MockURLProtocol.register(host: host) { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"matched":42}"#.utf8))
        }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        let res = try await client.send(SearchRouterEndpoint.search(params))
        #expect(res.value.matched == 42)

        let recordedURL = MockURLProtocol.recordedRequests(for: host).first?.url?.absoluteString ?? ""
        #expect(recordedURL.contains("tags%5B%5D=swift") || recordedURL.contains("tags[]=swift"))
        #expect(recordedURL.contains("tags%5B%5D=ios") || recordedURL.contains("tags[]=ios"))
        #expect(recordedURL.contains("include_archived=0"))
        #expect(recordedURL.contains("filter%5Bactive%5D=1") || recordedURL.contains("filter[active]=1"))
    }

    @Test("BlazeEventMonitor lifecycle callbacks and per-attempt attemptMetrics across retries")
    func eventMonitorAndAttemptMetricsAcrossRetries() async throws {
        struct ReplyDTO: Decodable, Sendable, Equatable {
            let attempt: Int
        }

        let server = try ParityLoopbackHTTPServer { _, _, _, _, callIndex in
            if callIndex == 0 {
                return .init(
                    statusCode: 503,
                    reasonPhrase: "Service Unavailable",
                    headers: [("Content-Type", "application/json")],
                    body: Data(#"{"error":"busy"}"#.utf8)
                )
            }
            return .init(
                statusCode: 200,
                reasonPhrase: "OK",
                headers: [("Content-Type", "application/json")],
                body: Data(#"{"attempt":2}"#.utf8)
            )
        }
        defer { server.stop() }

        let attemptsCreated = BlazeLock<[Int]>([])
        let resumedTasks = BlazeLock<[Int]>([])
        let gatheredMetricsCount = BlazeLock(0)
        let completionsCount = BlazeLock(0)

        let monitor = BlazeClosureEventMonitor(
            onDidCreateURLRequest: { _, _, attempt in
                attemptsCreated.withLock { $0.append(attempt) }
            },
            onDidResumeTask: { _, taskID, _ in
                resumedTasks.withLock { $0.append(taskID) }
            },
            onDidGatherMetrics: { _, _, _ in
                gatheredMetricsCount.withLock { $0 += 1 }
            },
            onDidCompleteTask: { _, _ in
                completionsCount.withLock { $0 += 1 }
            }
        )

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: server.baseURL,
                enableMetricsTracking: true,
                enableExponentialBackoffRetry: true,
                exponentialBackoffPolicy: BlazeExponentialBackoffPolicy(
                    retryableStatusCodes: [503],
                    maxRetries: 2,
                    baseDelay: 0.01,
                    multiplier: 1.0,
                    maxDelay: 0.02,
                    jitterStrategy: .none
                ),
                eventMonitors: [monitor]
            ),
            startNetworkMonitor: false
        )

        let response = try await client.send(AnyBlazeRequest<ReplyDTO>(method: .get, path: "/v1/flaky"))
        #expect(response.value.attempt == 2)
        #expect(response.metric?.retryCount == 1)
        #expect(response.metric?.attemptMetrics.count == 2)
        #expect(attemptsCreated.value == [0, 1])
        #expect(resumedTasks.value.count == 2)
        #expect(gatheredMetricsCount.value == 2)
        #expect(completionsCount.value == 2)
    }

    @Test("BlazeResponseValidator throwing backendFailure(401) on HTTP 200 triggers single-flight auth refresh")
    func responseValidatorTriggersAuthRefreshOnLogical401() async throws {
        struct EnvelopeDTO: Decodable, Sendable, Equatable {
            let ok: Bool
            let code: String?
        }

        final class AuthState: BlazeRequestAdapter, BlazeAuthRefreshHandler, @unchecked Sendable {
            private let lock = BlazeLock((token: "expired-token", refreshCalls: 0))

            var refreshCalls: Int { lock.value.refreshCalls }

            func adapt(_ urlRequest: URLRequest, context: BlazeAdapterContext) async throws -> URLRequest {
                var req = urlRequest
                req.setValue("Bearer \(lock.value.token)", forHTTPHeaderField: "Authorization")
                return req
            }

            func shouldAttemptRefresh(statusCode: Int, headers: BlazeHeaders, attempt: Int) -> Bool {
                statusCode == 401 && attempt == 0
            }

            func refreshCredentials() async throws {
                lock.withLock { state in
                    state.refreshCalls += 1
                    state.token = "fresh-token"
                }
            }
        }

        let host = "validator-401-\(UUID().uuidString.lowercased()).blaze.local"
        defer { MockURLProtocol.unregister(host: host) }

        MockURLProtocol.register(host: host) { request in
            let auth = request.value(forHTTPHeaderField: "Authorization")
            let body: Data
            if auth == "Bearer fresh-token" {
                body = Data(#"{"ok":true,"code":null}"#.utf8)
            } else {
                body = Data(#"{"ok":false,"code":"TOKEN_EXPIRED"}"#.utf8)
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, body)
        }

        let authState = AuthState()
        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                protocolClasses: [MockURLProtocol.self],
                requestAdapters: [authState],
                authRefreshHandler: authState,
                responseValidator: { _, data in
                    if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       (obj["code"] as? String) == "TOKEN_EXPIRED" {
                        throw BlazeError.backendFailure(statusCode: 401, headers: BlazeHeaders(), bodyData: data)
                    }
                }
            ),
            startNetworkMonitor: false
        )

        let res = try await client.send(AnyBlazeRequest<EnvelopeDTO>(method: .get, path: "/v1/profile"))
        #expect(res.value.ok == true)
        #expect(authState.refreshCalls == 1)
        #expect(MockURLProtocol.recordedRequests(for: host).count == 2)
    }

    @Test("Proactive auth refresh, multi-attempt maxRefreshAttempts, and stale credential check")
    func proactiveMultiAttemptAndStaleCredentialAuth() async throws {
        struct AuthOKDTO: Decodable, Sendable, Equatable {
            let status: String
        }

        final class ProactiveAuthHandler: BlazeRequestAdapter, BlazeAuthRefreshHandler, @unchecked Sendable {
            struct State {
                var token = "stale-jwt"
                var needsProactive = true
                var refreshCalls = 0
                var targetGeneration = 2
            }
            private let lock = BlazeLock(State())

            var refreshCalls: Int { lock.value.refreshCalls }
            var currentToken: String { lock.value.token }

            func setTargetGeneration(_ gen: Int, needsProactive: Bool) {
                lock.withLock {
                    $0.targetGeneration = gen
                    $0.needsProactive = needsProactive
                }
            }

            func adapt(_ urlRequest: URLRequest, context: BlazeAdapterContext) async throws -> URLRequest {
                var req = urlRequest
                req.setValue("Bearer \(lock.value.token)", forHTTPHeaderField: "Authorization")
                return req
            }

            func needsProactiveRefresh() -> Bool {
                lock.value.needsProactive
            }

            var maxRefreshAttempts: Int { 3 }

            func shouldAttemptRefresh(statusCode: Int, headers: BlazeHeaders, attempt: Int) -> Bool {
                statusCode == 401 && attempt < 3
            }

            func isRequest(_ urlRequest: URLRequest, authenticatedWithCurrentCredentials: Void) -> Bool {
                urlRequest.value(forHTTPHeaderField: "Authorization") == "Bearer \(lock.value.token)"
            }

            func refreshCredentials() async throws {
                lock.withLock { state in
                    state.refreshCalls += 1
                    state.needsProactive = false
                    state.token = "gen-\(state.refreshCalls)"
                }
            }
        }

        // Part A: Proactive refresh BEFORE attempt 0 hits the wire, plus maxRefreshAttempts = 3
        let host = "proactive-auth-\(UUID().uuidString.lowercased()).blaze.local"
        defer { MockURLProtocol.unregister(host: host) }

        MockURLProtocol.register(host: host) { request in
            let auth = request.value(forHTTPHeaderField: "Authorization")
            // Proactive refresh gives "gen-1", which server rejects 401 once, then 2nd refresh gives "gen-2" -> 200 OK
            if auth == "Bearer gen-2" {
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (response, Data(#"{"status":"authenticated"}"#.utf8))
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (response, Data())
        }

        let handler = ProactiveAuthHandler()
        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                protocolClasses: [MockURLProtocol.self],
                requestAdapters: [handler],
                authRefreshHandler: handler
            ),
            startNetworkMonitor: false
        )

        let result = try await client.send(AnyBlazeRequest<AuthOKDTO>(method: .get, path: "/v1/secret"))
        #expect(result.value.status == "authenticated")
        #expect(handler.refreshCalls == 2)

        let recorded = MockURLProtocol.recordedRequests(for: host)
        #expect(recorded.count == 2)
        // Crucial: First request sent already used proactively refreshed "gen-1", never "stale-jwt"!
        #expect(recorded[0].headers["Authorization"] == "Bearer gen-1")
        #expect(recorded[1].headers["Authorization"] == "Bearer gen-2")

        // Part B: Stale credential short-circuit skips duplicate refreshCredentials()
        final class StaleAwareHandler: BlazeRequestAdapter, BlazeAuthRefreshHandler, @unchecked Sendable {
            private let lock = BlazeLock((token: "token-v1", refreshCalls: 0))
            var refreshCalls: Int { lock.value.refreshCalls }

            func rotateTokenExternally(to newToken: String) {
                lock.withLock { $0.token = newToken }
            }

            func adapt(_ urlRequest: URLRequest, context: BlazeAdapterContext) async throws -> URLRequest {
                var req = urlRequest
                req.setValue("Bearer \(lock.value.token)", forHTTPHeaderField: "Authorization")
                return req
            }

            func isRequest(_ urlRequest: URLRequest, authenticatedWithCurrentCredentials: Void) -> Bool {
                urlRequest.value(forHTTPHeaderField: "Authorization") == "Bearer \(lock.value.token)"
            }

            func refreshCredentials() async throws {
                lock.withLock { $0.refreshCalls += 1 }
            }
        }

        let staleHandler = StaleAwareHandler()
        let attemptCount = BlazeLock(0)
        let executor = BlazeResilientExecutor(
            baseURL: URL(string: "https://stale.blaze.local")!,
            exponentialBackoffPolicy: nil,
            networkRetryPolicy: nil,
            requestAdapters: [staleHandler],
            authRefreshHandler: staleHandler,
            authCoordinator: BlazeAuthRefreshCoordinator(),
            circuitBreaker: nil,
            rateLimiter: nil,
            interceptors: [],
            redactedQueryParameters: [],
            metricsTracker: BlazeMetricTracker(isEnabled: false)
        )

        let baseReq = URLRequest(url: URL(string: "https://stale.blaze.local/item")!)
        let outcome = try await executor.execute(
            requestID: UUID(),
            method: .get,
            baseRequest: baseReq,
            allowsRetry: true,
            allow304: false,
            captureBackendErrorBody: false
        ) { adapted in
            let idx = attemptCount.withLock { val -> Int in
                defer { val += 1 }
                return val
            }
            if idx == 0 {
                // Simulate external credential rotation right before this stale request got 401
                staleHandler.rotateTokenExternally(to: "token-v2")
                return BlazeAttemptOutcome<String>.httpStatus(
                    statusCode: 401,
                    headers: BlazeHeaders(),
                    bodyData: Data(),
                    metrics: nil
                )
            }
            #expect(adapted.value(forHTTPHeaderField: "Authorization") == "Bearer token-v2")
            return BlazeAttemptOutcome<String>.success("ok", statusCode: 200, headers: BlazeHeaders(), metrics: nil)
        }
        #expect(try outcome.unwrappedSuccess() == "ok")
        // Stale request must re-adapt with token-v2 WITHOUT invoking refreshCredentials()!
        #expect(staleHandler.refreshCalls == 0)
    }

    @Test("Separated uploadProgress and downloadProgress streams on BlazeRequestHandle")
    func separatedUploadAndDownloadProgress() async throws {
        struct UploadEchoDTO: Decodable, Sendable, Equatable {
            let receivedBytes: Int
            let padding: String
        }

        let server = try ParityLoopbackHTTPServer { _, _, _, body, _ in
            let padding = String(repeating: "x", count: 8192)
            let json = #"{"receivedBytes":\#(body.count),"padding":"\#(padding)"}"#
            return .init(
                statusCode: 200,
                reasonPhrase: "OK",
                headers: [("Content-Type", "application/json")],
                body: Data(json.utf8)
            )
        }
        defer { server.stop() }

        let client = BlazeClient(
            configuration: BlazeConfiguration(baseURL: server.baseURL),
            startNetworkMonitor: false
        )

        let payload = Data(repeating: 0x41, count: 16_384)
        let req = AnyBlazeRequest<UploadEchoDTO>(
            method: .post,
            path: "/v1/upload",
            contentType: .octetStream,
            body: .data(payload)
        )

        let handle = client.upload(req)

        let uploadCollector = Task { () -> [BlazeTransferProgress] in
            var events: [BlazeTransferProgress] = []
            for await event in handle.uploadProgress {
                events.append(event)
            }
            return events
        }

        let downloadCollector = Task { () -> [BlazeTransferProgress] in
            var events: [BlazeTransferProgress] = []
            for await event in handle.downloadProgress {
                events.append(event)
            }
            return events
        }

        let response = try await handle.value
        let uploadEvents = await uploadCollector.value
        let downloadEvents = await downloadCollector.value

        #expect(response.value.receivedBytes == 16_384)
        #expect(!uploadEvents.isEmpty)
        #expect(uploadEvents.last?.bytesTransferred == 16_384)
        #expect(uploadEvents.last?.totalBytesExpected == 16_384)
        #expect(!downloadEvents.isEmpty)
        #expect((downloadEvents.last?.bytesTransferred ?? 0) > 8_000)
    }

    @Test("encodingMemoryThreshold automatic disk spill and temp file cleanup on send()")
    func encodingMemoryThresholdDiskSpillAndCleanup() async throws {
        struct EchoOKDTO: Decodable, Sendable, Equatable {
            let ok: Bool
        }

        let server = try ParityLoopbackHTTPServer { _, _, _, body, _ in
            #expect(body.count >= 256)
            return .init(
                statusCode: 200,
                headers: [("Content-Type", "application/json")],
                body: Data(#"{"ok":true}"#.utf8)
            )
        }
        defer { server.stop() }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: server.baseURL,
                encodingMemoryThreshold: 64
            ),
            startNetworkMonitor: false
        )

        let largeText = String(repeating: "A", count: 300)
        let req = AnyBlazeRequest<EchoOKDTO>(
            method: .post,
            path: "/v1/spill",
            contentType: .plainText,
            body: .text(largeText)
        )

        let response = try await client.send(req)
        #expect(response.value.ok == true)

        // Allow utility cleanup queue a brief moment to remove the spilled temp file
        let instancePrefix = "blaze-upload-\(client.instanceID.uuidString)-"
        var remainingForClient = 1
        for _ in 0..<20 {
            let active = BlazeClient.activeTempUploadPaths.value.filter { $0.contains(instancePrefix) }
            if active.isEmpty {
                remainingForClient = 0
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(remainingForClient == 0)

        let tempContents = (try? FileManager.default.contentsOfDirectory(
            at: FileManager.default.temporaryDirectory,
            includingPropertiesForKeys: nil
        )) ?? []
        let leftoverFiles = tempContents.filter { $0.lastPathComponent.hasPrefix(instancePrefix) }
        #expect(leftoverFiles.isEmpty)
    }

    @Test("Post-redirect 302 HTTP cache storage consistency and diskCachedResponseCountAsync()")
    func postRedirectCacheConsistencyAndAsyncDiskCount() async throws {
        struct RedirectedDTO: Decodable, Sendable, Equatable {
            let version: Int
        }

        let namespace = "redirect-cache-\(UUID().uuidString.lowercased())"
        let server = try ParityLoopbackHTTPServer { _, path, _, _, _ in
            if path == "/v1/start" {
                return .init(
                    statusCode: 302,
                    reasonPhrase: "Found",
                    headers: [("Location", "/v2/final")]
                )
            }
            return .init(
                statusCode: 200,
                headers: [
                    ("Content-Type", "application/json"),
                    ("Cache-Control", "max-age=300")
                ],
                body: Data(#"{"version":2}"#.utf8)
            )
        }
        defer { server.stop() }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: server.baseURL,
                enableMetricsTracking: true,
                defaultCachePolicy: .returnCacheDataElseLoad(maxAge: nil),
                responseCacheMemoryLimitBytes: 1_048_576,
                enablePersistentResponseCache: true,
                responseCacheDiskLimitBytes: 1_048_576,
                responseCacheNamespace: namespace
            ),
            startNetworkMonitor: false
        )
        defer { client.clearAllCaches() }

        let req = AnyBlazeRequest<RedirectedDTO>(method: .get, path: "/v1/start")
        let first = try await client.send(req)
        #expect(first.value.version == 2)
        #expect(first.url?.path == "/v2/final")
        #expect(server.totalRequestsHandled == 2)

        let second = try await client.send(req)
        #expect(second.value.version == 2)
        #expect(second.metric?.isCacheHit == true)
        #expect(second.url?.path == "/v2/final")
        #expect(server.totalRequestsHandled == 2)

        let diskCount = await client.diskCachedResponseCountAsync()
        #expect(diskCount == 1)
    }

    @Test("readaptedResumeData preserves Range state while updating auth headers and redirect strips Content-Encoding")
    func readaptedResumeDataAndRedirectContentEncodingSanitization() throws {
        // Part A: Resume data plist re-adaptation
        var archivedReq = URLRequest(url: URL(string: "https://cdn.example.com/archive.zip")!)
        archivedReq.setValue("Bearer old-token", forHTTPHeaderField: "Authorization")
        archivedReq.setValue("bytes=1024-", forHTTPHeaderField: "Range")

        let archivedReqData = try NSKeyedArchiver.archivedData(
            withRootObject: archivedReq as NSURLRequest,
            requiringSecureCoding: true
        )
        let originalPlist: [String: Any] = [
            "NSURLSessionDownloadURL": "https://cdn.example.com/archive.zip",
            "NSURLSessionResumeCurrentRequest": archivedReqData,
            "NSURLSessionResumeBytesReceived": 1024
        ]
        let resumeData = try PropertyListSerialization.data(
            fromPropertyList: originalPlist,
            format: .binary,
            options: 0
        )

        var freshAdapted = URLRequest(url: URL(string: "https://cdn.example.com/archive.zip")!)
        freshAdapted.setValue("Bearer refreshed-token", forHTTPHeaderField: "Authorization")

        let updatedData = BlazeClient.readaptedResumeData(resumeData, using: freshAdapted)
        let decodedPlist = try PropertyListSerialization.propertyList(
            from: updatedData,
            options: [],
            format: nil
        ) as? [String: Any]
        let updatedReqData = try #require(decodedPlist?["NSURLSessionResumeCurrentRequest"] as? Data)
        let unarchivedReq = try NSKeyedUnarchiver.unarchivedObject(
            ofClass: NSURLRequest.self,
            from: updatedReqData
        )
        #expect(unarchivedReq?.value(forHTTPHeaderField: "Authorization") == "Bearer refreshed-token")
        #expect(unarchivedReq?.value(forHTTPHeaderField: "Range") == "bytes=1024-")
        #expect(decodedPlist?["NSURLSessionResumeBytesReceived"] as? Int == 1024)

        // Part B: BlazeRedirectSanitizer strips Content-Encoding on GET conversion / cross-origin redirect
        var redirectProposed = URLRequest(url: URL(string: "https://api.example.com/next")!)
        redirectProposed.httpMethod = "GET"
        redirectProposed.setValue("br", forHTTPHeaderField: "Content-Encoding")
        redirectProposed.setValue("application/json", forHTTPHeaderField: "Content-Type")
        redirectProposed.setValue("128", forHTTPHeaderField: "Content-Length")

        let evaluated = BlazeRedirectSanitizer.evaluate(
            originalRequestURL: URL(string: "https://api.example.com/upload")!,
            hopSourceURL: URL(string: "https://api.example.com/upload")!,
            proposedRequest: redirectProposed,
            policy: .followAll,
            sensitiveHeaders: BlazeRedirectSanitizer.defaultSensitiveHeaders,
            alreadyTainted: false,
            markTainted: {}
        )
        let resolved = try #require(evaluated.resolvedRequest)
        #expect(resolved.value(forHTTPHeaderField: "Content-Encoding") == nil)
        #expect(resolved.value(forHTTPHeaderField: "Content-Type") == nil)
        #expect(resolved.value(forHTTPHeaderField: "Content-Length") == nil)
    }

    @Test("streamSSE gracefully handles CFNetwork already-decoded UTF-8 payload with Content-Encoding br")
    func streamSSEAlreadyDecodedBrotliSafeguard() async throws {
        let host = "sse-br-safeguard-\(UUID().uuidString.lowercased()).blaze.local"
        defer { MockURLProtocol.unregister(host: host) }

        MockURLProtocol.register(host: host) { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "text/event-stream",
                    "Content-Encoding": "br"
                ]
            )!
            let ssePayload = Data("id: 1\ndata: hello-world\n\n".utf8)
            return (response, ssePayload)
        }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableBrotliCompression: true,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        var received: [BlazeSSEEvent] = []
        for try await event in client.streamSSE(AnyBlazeRequest<BlazeEmptyResponse>(method: .get, path: "/events")) {
            received.append(event)
        }
        #expect(received.count == 1)
        #expect(received.first?.id == "1")
        #expect(received.first?.data == "hello-world")
    }

    @Test("offlineFastFail fails immediately with notConnectedToInternet and 0 transport attempts")
    func offlineFastFailZeroTransportAttempts() async throws {
        let transportAttempts = BlazeLock(0)
        let executor = BlazeResilientExecutor(
            baseURL: URL(string: "https://offline.blaze.local")!,
            exponentialBackoffPolicy: .default,
            networkRetryPolicy: .default,
            requestAdapters: [],
            authRefreshHandler: nil,
            authCoordinator: BlazeAuthRefreshCoordinator(),
            circuitBreaker: nil,
            rateLimiter: nil,
            interceptors: [],
            eventMonitor: nil,
            offlineFastFail: true,
            isOfflineCheck: { true },
            redactedQueryParameters: [],
            metricsTracker: BlazeMetricTracker(isEnabled: false)
        )

        let req = URLRequest(url: URL(string: "https://offline.blaze.local/items")!)
        var caughtError: Error?
        do {
            _ = try await executor.execute(
                requestID: UUID(),
                method: .get,
                baseRequest: req,
                allowsRetry: true,
                allow304: false,
                captureBackendErrorBody: false
            ) { _ in
                transportAttempts.withLock { $0 += 1 }
                return BlazeAttemptOutcome<String>.success("unexpected", statusCode: 200, headers: BlazeHeaders(), metrics: nil)
            }
        } catch {
            caughtError = error
        }

        #expect(transportAttempts.value == 0)
        let failure = try #require(caughtError as? BlazeResilientFailure)
        if case .networkFailure(let urlError) = failure.error {
            #expect(urlError.code == .notConnectedToInternet)
        } else {
            Issue.record("Expected .networkFailure(.notConnectedToInternet), got \(failure.error)")
        }

        let apiConfig = BlazeConfiguration(baseURL: URL(string: "https://offline.blaze.local")!, offlineFastFail: true)
        let cdnConfig = BlazeCDNConfiguration(baseURL: URL(string: "https://offline-cdn.blaze.local")!, offlineFastFail: true)
        #expect(apiConfig.offlineFastFail == true)
        #expect(cdnConfig.offlineFastFail == true)
    }

    @Test("CDN acceptableStatusCodes, constrained-network quality, Accept cache-key separation, and binaryDiskCacheUsageBytesAsync")
    func cdnAcceptableStatusesAdaptiveQualityAcceptKeyAndAsyncDiskUsage() async throws {
        let host = "cdn-parity-\(UUID().uuidString.lowercased()).blaze.local"
        defer { MockURLProtocol.unregister(host: host) }

        let pngBytes = try #require(
            UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { ctx in
                UIColor.systemOrange.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
            }.pngData()
        )
        let docBytes = Data("PDF-206-CONTENT".utf8)

        MockURLProtocol.register(host: host) { request in
            if request.url?.path.hasSuffix(".pdf") == true {
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 206,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/pdf"]
                )!
                return (response, docBytes)
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 206,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "image/png"]
            )!
            return (response, pngBytes)
        }

        let namespace = "cdn-parity-\(UUID().uuidString.lowercased())"
        let cdn = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                bucketPolicy: BlazeImageBucketPolicy(enabled: true, defaultQuality: 85),
                diskCacheNamespace: namespace,
                diskCacheSizeLimitBytes: 16 * 1024 * 1024,
                protocolClasses: [MockURLProtocol.self],
                acceptableStatusCodes: 200...206,
                adaptQualityForConstrainedNetwork: true,
                constrainedNetworkQuality: 45
            ),
            startNetworkMonitor: false
        )
        defer { cdn.clearCaches() }

        // 1. Constrained network adaptive quality
        cdn.setConstrainedNetworkProviderForTesting { true }
        let constrainedReq = BlazeCDNImageRequest(
            path: "/img/hero.png",
            targetPixelSize: CGSize(width: 100, height: 100),
            formatOverride: .webp
        )
        let constrainedURL = try cdn.resolvedImageURLAndBucket(for: constrainedReq).url
        #expect(constrainedURL.absoluteString.contains("q=45"))

        let explicitOverrideReq = BlazeCDNImageRequest(
            path: "/img/hero.png",
            targetPixelSize: CGSize(width: 100, height: 100),
            formatOverride: .webp,
            qualityOverride: 95
        )
        let overrideURL = try cdn.resolvedImageURLAndBucket(for: explicitOverrideReq).url
        #expect(overrideURL.absoluteString.contains("q=95"))

        // 2. BlazeNukePipelineDelegate separates Accept headers in cache keys
        let pipelineDelegate = BlazeNukePipelineDelegate(cacheKeyProvider: nil)
        let avifPrepared = try cdn.makeNukeImageRequest(
            for: BlazeCDNImageRequest(path: "/img/negotiated.png", formatOverride: .avif)
        ).nukeRequest
        let webpPrepared = try cdn.makeNukeImageRequest(
            for: BlazeCDNImageRequest(path: "/img/negotiated.png", formatOverride: .webp)
        ).nukeRequest
        let avifKey = pipelineDelegate.cacheKey(for: avifPrepared, pipeline: cdn.imagePipeline)
        let webpKey = pipelineDelegate.cacheKey(for: webpPrepared, pipeline: cdn.imagePipeline)
        #expect(avifKey != webpKey)

        // 3. acceptableStatusCodes allows 206 Partial Content for Nuke image & binary document
        let imgResult = try await cdn.loadImage(
            BlazeCDNImageRequest(path: "/img/partial.png", formatOverride: .webp)
        )
        #expect(imgResult.image.size.width > 0)

        let docResult = try await cdn.loadDocument(
            BlazeDocumentRequest(path: "/docs/partial.pdf", documentType: .pdf)
        )
        #expect(docResult.data == docBytes)

        // 4. Async binary disk usage query
        let asyncUsage = await cdn.binaryDiskCacheUsageBytesAsync()
        #expect(asyncUsage >= docBytes.count)
    }
}
