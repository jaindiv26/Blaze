import Foundation
import Testing
@testable import Blaze

private struct SearchResult: Codable, Sendable, Equatable {
    let query: String
}

private struct AuthModel: Codable, Sendable, Equatable {
    let user: String
}

private final class TestTokenAdapter: BlazeRequestAdapter, BlazeAuthRefreshHandler, @unchecked Sendable {
    private let tokenLock = BlazeLock("expired-token")
    private let refreshCountLock = BlazeLock(0)

    var refreshCount: Int { refreshCountLock.value }

    func adapt(_ urlRequest: URLRequest, context: BlazeAdapterContext) async throws -> URLRequest {
        var req = urlRequest
        req.setValue("Bearer \(tokenLock.value)", forHTTPHeaderField: "Authorization")
        return req
    }

    func refreshCredentials() async throws {
        try await Task.sleep(for: .milliseconds(40))
        refreshCountLock.withLock { $0 += 1 }
        tokenLock.setValue("fresh-token")
    }
}

@Suite("Blaze Cancellation, Debouncing, Coalescing & Single-Flight Auth")
struct BlazeDebouncerAndCancellationTests {
    @Test("BlazeRequestHandle.cancel() cancels an in-flight request with BlazeError.cancelled")
    func requestHandleCancel() async throws {
        let host = "cancel-handle-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: host) }

        MockURLProtocol.register(host: host, delay: 0.5) { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (res, Data("{\"query\":\"done\"}".utf8))
        }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableInterceptorLogging: false,
                enableNetworkAutoRetry: false,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        let handle = client.enqueue(AnyBlazeRequest<SearchResult>(path: "/slow", allowsRetry: false))
        try await Task.sleep(for: .milliseconds(30))
        handle.cancel()
        #expect(handle.isCancelled)

        do {
            _ = try await handle.value
            Issue.record("Expected BlazeError.cancelled")
        } catch let error as BlazeError {
            #expect(error == .cancelled)
        }
    }

    @Test("Supports cancelRequest(id:), cancelRequests(withKey:), and cancelAllRequests()")
    func clientExplicitCancellations() async throws {
        let host = "cancel-api-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: host) }

        MockURLProtocol.register(host: host, delay: 0.4) { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (res, Data("{\"query\":\"ok\"}".utf8))
        }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableInterceptorLogging: false,
                enableNetworkAutoRetry: false,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        // 1. cancelRequest(id:)
        let h1 = client.enqueue(AnyBlazeRequest<SearchResult>(path: "/one", allowsRetry: false))
        try await Task.sleep(for: .milliseconds(25))
        let cancelledOne = client.cancelRequest(id: h1.requestID)
        #expect(cancelledOne == true)
        #expect(client.cancelRequest(id: UUID()) == false)
        await #expect(throws: BlazeError.cancelled) {
            _ = try await h1.value
        }

        // 2. cancelRequests(withKey:) cancels matching group while leaving others alive
        let hGroupA = client.enqueue(AnyBlazeRequest<SearchResult>(path: "/a", allowsRetry: false, cancellationKey: "feed"))
        let hGroupB = client.enqueue(AnyBlazeRequest<SearchResult>(path: "/b", allowsRetry: false, cancellationKey: "feed"))
        let hOther = client.enqueue(AnyBlazeRequest<SearchResult>(path: "/other", allowsRetry: false, cancellationKey: "profile"))
        try await Task.sleep(for: .milliseconds(25))

        let cancelledGroupCount = await client.cancelRequests(withKey: "feed")
        #expect(cancelledGroupCount == 2)
        await #expect(throws: BlazeError.cancelled) { _ = try await hGroupA.value }
        await #expect(throws: BlazeError.cancelled) { _ = try await hGroupB.value }
        let otherResult = try await hOther.value
        #expect(otherResult.value.query == "ok")

        // 3. cancelAllRequests()
        let hAll1 = client.enqueue(AnyBlazeRequest<SearchResult>(path: "/all1", allowsRetry: false))
        let hAll2 = client.enqueue(AnyBlazeRequest<SearchResult>(path: "/all2", allowsRetry: false))
        try await Task.sleep(for: .milliseconds(25))
        let allCancelled = await client.cancelAllRequests()
        #expect(allCancelled == 2)
        await #expect(throws: BlazeError.cancelled) { _ = try await hAll1.value }
        await #expect(throws: BlazeError.cancelled) { _ = try await hAll2.value }
    }

    @Test("sendDebounced collapses rapid bursts into a single network request")
    func debouncedSearchBurst() async throws {
        let host = "debounce-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: host) }

        MockURLProtocol.register(host: host) { req in
            let q = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?
                .queryItems?
                .first(where: { $0.name == "q" })?
                .value ?? ""
            let data = try JSONEncoder().encode(SearchResult(query: q))
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (res, data)
        }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableInterceptorLogging: false,
                defaultDebounceInterval: .milliseconds(80),
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        let terms = ["s", "st", "sta", "staf", "staffbow"]
        var tasks: [Task<Result<SearchResult, Error>, Never>] = []

        for term in terms {
            let req = AnyBlazeRequest<SearchResult>(
                path: "/search",
                query: BlazeQueryBuilder().adding("q", term),
                cancellationKey: "global-search"
            )
            let t = Task { () -> Result<SearchResult, Error> in
                do {
                    let res = try await client.sendDebounced(req)
                    return .success(res.value)
                } catch {
                    return .failure(error)
                }
            }
            tasks.append(t)
            try await Task.sleep(for: .milliseconds(15))
        }

        var results: [Result<SearchResult, Error>] = []
        for task in tasks {
            results.append(await task.value)
        }

        for idx in 0..<(terms.count - 1) {
            if case .failure(let err as BlazeError) = results[idx] {
                #expect(err == .cancelled)
            } else {
                Issue.record("Expected superseded call #\(idx) to throw BlazeError.cancelled")
            }
        }

        let finalResult = try results.last!.get()
        #expect(finalResult.query == "staffbow")

        let recorded = MockURLProtocol.recordedRequests(for: host)
        #expect(recorded.count == 1)
        #expect(recorded.first?.url?.query == "q=staffbow")
    }

    @Test("enableRequestCoalescing shares a single in-flight GET across concurrent callers")
    func getRequestCoalescing() async throws {
        let host = "coalesce-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: host) }

        MockURLProtocol.register(host: host, delay: 0.08) { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (res, Data("{\"query\":\"shared\"}".utf8))
        }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableInterceptorLogging: false,
                enableRequestCoalescing: true,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        let values = try await withThrowingTaskGroup(of: SearchResult.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    try await client.request(AnyBlazeRequest<SearchResult>(method: .get, path: "/feed"))
                }
            }
            var collected: [SearchResult] = []
            for try await item in group {
                collected.append(item)
            }
            return collected
        }

        #expect(values.count == 5)
        #expect(values.allSatisfy { $0.query == "shared" })
        #expect(MockURLProtocol.recordedRequests(for: host).count == 1)
    }

    @Test("Single-flight 401 auth refresh executes refreshCredentials once across concurrent requests")
    func singleFlightAuthRefresh() async throws {
        let host = "auth-refresh-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: host) }

        MockURLProtocol.register(host: host) { req in
            let auth = req.value(forHTTPHeaderField: "Authorization")
            if auth == "Bearer fresh-token" {
                let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (res, Data("{\"user\":\"divyansh\"}".utf8))
            }
            let res = HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
            return (res, Data())
        }

        let adapter = TestTokenAdapter()
        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableInterceptorLogging: false,
                enableExponentialBackoffRetry: false,
                enableNetworkAutoRetry: false,
                protocolClasses: [MockURLProtocol.self],
                requestAdapters: [adapter],
                authRefreshHandler: adapter
            ),
            startNetworkMonitor: false
        )

        let users = try await withThrowingTaskGroup(of: AuthModel.self) { group in
            for idx in 0..<4 {
                group.addTask {
                    try await client.request(AnyBlazeRequest<AuthModel>(method: .get, path: "/me/\(idx)"))
                }
            }
            var out: [AuthModel] = []
            for try await u in group {
                out.append(u)
            }
            return out
        }

        #expect(users.count == 4)
        #expect(users.allSatisfy { $0.user == "divyansh" })
        #expect(adapter.refreshCount == 1)
    }
}
