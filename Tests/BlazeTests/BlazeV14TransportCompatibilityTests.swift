import Foundation
import Testing
@testable import Blaze

private struct CompatibilityValue: Codable, Sendable, Equatable {
    let value: Int
}

@Suite("Blaze 1.4 Transport Compatibility")
struct BlazeV14TransportCompatibilityTests {
    private func host() -> String { "compat-\(UUID().uuidString.lowercased()).blaze.test" }

    private func client(_ host: String, cap: Int? = nil,
                        coordinator: BlazeRetryAfterCoordinator? = nil,
                        coalescing: Bool = false) -> BlazeClient {
        BlazeClient(configuration: BlazeConfiguration(
            baseURL: URL(string: "https://\(host)")!,
            enableZippyJSON: false,
            maxResponseBodyBytes: cap,
            enableRequestCoalescing: coalescing,
            redirectPolicy: .deny,
            captureBackendErrorBody: true,
            protocolClasses: [MockURLProtocol.self]
        ), retryAfterCoordinator: coordinator)
    }

    @Test("Exact URLs preserve opaque queries on typed and streaming paths")
    func exactURL() async throws {
        let host = host()
        defer { MockURLProtocol.unregister(host: host) }
        let url = URL(string: "https://\(host)/segments/a%2Fb?z=%2f&empty=&flag&z=2&cursor=a%2Bb%20c")!
        MockURLProtocol.register(host: host) { request in
            #expect(request.url?.absoluteString == url.absoluteString)
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data([0, 255, 128, 65]))
        }
        let request = AnyBlazeRequest<Data>(path: "", allowsRetry: false, absoluteURL: url)
        let client = client(host)
        let response = try await client.requestData(request)
        #expect(response.value == Data([0, 255, 128, 65]))
        var bytes = Data()
        for try await chunk in client.streamBytes(request, maximumBytes: 4) { bytes.append(chunk) }
        #expect(bytes == response.value)
        #expect(MockURLProtocol.recordedRequests(for: host).count == 2)
    }

    @Test("Exact URLs reject conflicting construction and non-HTTP schemes")
    func exactURLConflicts() throws {
        let client = client(host())
        let url = URL(string: "https://example.test/path?empty=")!
        for request in [
            AnyBlazeRequest<Data>(path: "/other", absoluteURL: url),
            AnyBlazeRequest<Data>(path: "", query: BlazeQueryBuilder().adding("a", "b"), absoluteURL: url),
            AnyBlazeRequest<Data>(path: "", baseURLOverride: url, absoluteURL: url),
            AnyBlazeRequest<Data>(path: "", absoluteURL: URL(string: "file:///tmp/report")!),
            AnyBlazeRequest<Data>(path: "", absoluteURL: URL(string: "https://user:password@example.test")!)
        ] {
            #expect(throws: BlazeError.self) { try client.resolveURL(for: request) }
        }
    }

    @Test("Raw decoded bytes are opt-in and retained through fresh cache and 304 revalidation")
    func rawDataAndCache() async throws {
        let host = host()
        defer { MockURLProtocol.unregister(host: host) }
        let body = Data("{\n  \"value\": 42\n}".utf8)
        MockURLProtocol.register(host: host) { req in
            let revalidate = req.value(forHTTPHeaderField: "If-None-Match") != nil
            return (HTTPURLResponse(url: req.url!, statusCode: revalidate ? 304 : 200, httpVersion: nil,
                                    headerFields: ["ETag": "v1", "Content-Type": "application/json"])!, revalidate ? Data() : body)
        }
        let client = BlazeClient(configuration: BlazeConfiguration(
            baseURL: URL(string: "https://\(host)")!, enableZippyJSON: false,
            responseCacheMemoryLimitBytes: 1024 * 1024, protocolClasses: [MockURLProtocol.self]))
        defer { client.clearAllCaches() }
        let uncaptured = try await client.send(AnyBlazeRequest<CompatibilityValue>(path: "/plain"))
        #expect(uncaptured.rawData == nil)
        for _ in 0..<2 {
            let response = try await client.send(AnyBlazeRequest<CompatibilityValue>(path: "/cache",
                cachePolicy: .returnCacheDataElseLoad(maxAge: 60), captureResponseBody: true))
            #expect(response.value.value == 42 && response.rawData == body)
        }
        for _ in 0..<2 {
            let response = try await client.send(AnyBlazeRequest<CompatibilityValue>(path: "/etag",
                cachePolicy: .revalidateETag, captureResponseBody: true))
            #expect(response.rawData == body)
        }
        #expect(MockURLProtocol.recordedRequests(for: host).count == 4)
    }

    @Test("Coalesced followers retain raw bytes and capture preferences do not coalesce")
    func rawDataCoalescing() async throws {
        let host = host()
        defer { MockURLProtocol.unregister(host: host) }
        let body = Data("{\"value\":7}".utf8)
        MockURLProtocol.register(host: host, delay: 0.1) { req in
            (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }
        let client = client(host, coalescing: true)
        let request = AnyBlazeRequest<CompatibilityValue>(path: "/coalesced", captureResponseBody: true)
        async let first = client.send(request)
        async let second = client.send(request)
        let results = try await [first, second]
        #expect(results.allSatisfy { $0.rawData == body })
        #expect(MockURLProtocol.recordedRequests(for: host).count == 1)
        async let captured = client.send(AnyBlazeRequest<CompatibilityValue>(path: "/preferences", captureResponseBody: true))
        async let plain = client.send(AnyBlazeRequest<CompatibilityValue>(path: "/preferences"))
        let (capturedResponse, plainResponse) = try await (captured, plain)
        #expect(capturedResponse.rawData == body && plainResponse.rawData == nil)
        #expect(MockURLProtocol.recordedRequests(for: host).count == 3)
    }

    @Test("Streaming metadata precedes bytes and covers empty and rejected responses", arguments: [200, 204, 429])
    func streamMetadata(status: Int) async throws {
        let host = host()
        defer { MockURLProtocol.unregister(host: host) }
        let body = status == 204 ? Data() : Data("payload".utf8)
        MockURLProtocol.register(host: host) { req in
            (HTTPURLResponse(url: req.url!, statusCode: status, httpVersion: nil,
                             headerFields: ["X-Report-ID": "report-42", "Retry-After": "0"])!, body)
        }
        let response = BlazeLock<HTTPURLResponse?>(nil)
        let client = client(host)
        let request = AnyBlazeRequest<Data>(path: "/metadata", allowsRetry: false)
        var bytes = Data()
        do {
            for try await chunk in client.streamBytes(request, maximumBytes: status == 204 ? 0 : 32, onResponse: { response.setValue($0) }) {
                #expect(response.value?.statusCode == status)
                bytes.append(chunk)
            }
            #expect(status != 429)
            #expect(bytes == body)
        } catch let BlazeError.backendFailure(code, headers, errorBody) {
            #expect(status == 429 && code == 429 && headers["Retry-After"] == "0" && errorBody == body)
        }
        #expect(response.value?.statusCode == status)
        #expect(response.value?.value(forHTTPHeaderField: "X-Report-ID") == "report-42")
        #expect(response.value?.url?.path == "/metadata")
    }

    @Test("Streaming byte caps abort oversized bodies and cannot bypass the client cap", arguments: [false, true])
    func streamLimits(clientCap: Bool) async throws {
        let host = host()
        defer { MockURLProtocol.unregister(host: host) }
        MockURLProtocol.register(host: host) { req in
            (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(repeating: 65, count: 100))
        }
        let client = client(host, cap: clientCap ? 10 : nil)
        do {
            for try await _ in client.streamBytes(AnyBlazeRequest<Data>(path: "/large"), maximumBytes: clientCap ? 200 : 10) {}
            Issue.record("Accepted oversized body")
        } catch let BlazeError.decodingFailed(message) {
            #expect(message.contains("exceeded limit"))
        }
        do {
            for try await _ in client.streamBytes(AnyBlazeRequest<Data>(path: "/invalid"), maximumBytes: -1) {}
            Issue.record("Accepted negative limit")
        } catch let BlazeError.encodingFailed(message) {
            #expect(message.contains("nonnegative"))
        }
        #expect(MockURLProtocol.recordedRequests(for: host).count == 1)
    }

    @Test("429 cooldown crosses client and streaming boundaries without enabling retries", arguments: [false, true])
    func cooldownIntegration(streamFirst: Bool) async throws {
        let host = host()
        defer { MockURLProtocol.unregister(host: host) }
        MockURLProtocol.register(host: host) { req in
            let throttled = req.url!.path == "/limited"
            return (HTTPURLResponse(url: req.url!, statusCode: throttled ? 429 : 200, httpVersion: nil,
                                    headerFields: ["Retry-After": "0.3"])!, Data())
        }
        let coordinator = BlazeRetryAfterCoordinator()
        let first = client(host, coordinator: coordinator)
        let sibling = client(host, coordinator: coordinator)
        let request = AnyBlazeRequest<Data>(path: "/limited", allowsRetry: false)
        do {
            if streamFirst { for try await _ in first.streamBytes(request) {} }
            else { _ = try await first.requestData(request) }
            Issue.record("Accepted 429")
        } catch let BlazeError.backendFailure(status, _, _) { #expect(status == 429) }
        #expect(MockURLProtocol.recordedRequests(for: host).count == 1)
        let started = ProcessInfo.processInfo.systemUptime
        if streamFirst { _ = try await sibling.requestData(AnyBlazeRequest<Data>(path: "/sibling")) }
        else { for try await _ in sibling.streamBytes(AnyBlazeRequest<Data>(path: "/sibling")) {} }
        #expect(ProcessInfo.processInfo.systemUptime - started >= 0.2)
        #expect(MockURLProtocol.recordedRequests(for: host).count == 2)
    }

    @Test("Cooldown normalization, independent origins, extension, invalid headers, and cancellation")
    func cooldownSemantics() async throws {
        let coordinator = BlazeRetryAfterCoordinator()
        let url = URL(string: "https://EXAMPLE.test.:443/a")!
        await coordinator.record("0.2", for: url)
        await coordinator.record("0.01", for: url)
        // These origins must remain independent of https://example.test:443.
        for independent in ["http://example.test/a", "https://example.test:444/a", "https://other.test/a"] {
            try await coordinator.wait(for: URL(string: independent))
        }
        let start = ProcessInfo.processInfo.systemUptime
        try await coordinator.wait(for: URL(string: "https://example.test/b"))
        #expect(ProcessInfo.processInfo.systemUptime - start >= 0.1)
        for invalid in ["NaN", "inf", "-1", "invalid"] {
            await coordinator.record(invalid, for: url)
        }
        try await coordinator.wait(for: url)
        await coordinator.record("1e300", for: url)
        let waiting = Task { try await coordinator.wait(for: url) }
        try await Task.sleep(for: .milliseconds(20))
        waiting.cancel()
        do { try await waiting.value; Issue.record("Ignored cancellation") }
        catch is CancellationError {}
    }

    @Test("Cancelled cooldown waits release rate limiter slots", arguments: [false, true])
    func cancelledWaitReleasesSlot(streaming: Bool) async throws {
        let host = host()
        defer { MockURLProtocol.unregister(host: host) }
        MockURLProtocol.register(host: host) { req in
            (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
        }
        let coordinator = BlazeRetryAfterCoordinator()
        let url = URL(string: "https://\(host)")!
        await coordinator.record("0.15", for: url)
        let client = BlazeClient(configuration: BlazeConfiguration(
            baseURL: url, enableZippyJSON: false,
            rateLimiterPolicy: BlazeRateLimiterPolicy(maxConcurrentRequestsPerHost: 1),
            protocolClasses: [MockURLProtocol.self]), retryAfterCoordinator: coordinator)
        let waiting = Task {
            if streaming { for try await _ in client.streamBytes(AnyBlazeRequest<Data>(path: "/waiting")) {} }
            else { _ = try await client.requestData(AnyBlazeRequest<Data>(path: "/waiting")) }
            // AsyncThrowingStream can end normally when its consuming Task is cancelled.
            try Task.checkCancellation()
        }
        try await Task.sleep(for: .milliseconds(20))
        waiting.cancel()
        do { try await waiting.value; Issue.record("Ignored cancellation") }
        catch is CancellationError {}
        catch let error as BlazeError { #expect(error == .cancelled) }
        try await Task.sleep(for: .milliseconds(160))
        _ = try await BlazeDeadlineExecutor.run(deadline: .now + .seconds(1)) {
            try await client.requestData(AnyBlazeRequest<Data>(path: "/after-cancellation"))
        }
        #expect(MockURLProtocol.recordedRequests(for: host).count == 1)
    }

    @Test("Compressed bytes can be preserved and decompressed streams respect per-call caps")
    func compressedStreams() async throws {
        let host = host()
        defer { MockURLProtocol.unregister(host: host) }
        let payload = Data(repeating: 65, count: 4096)
        let compressed = try BlazeBrotliCodec.compress(payload)
        MockURLProtocol.register(host: host) { req in
            (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil,
                             headerFields: ["Content-Encoding": "br"])!, compressed)
        }
        let client = BlazeClient(configuration: BlazeConfiguration(
            baseURL: URL(string: "https://\(host)")!, enableBrotliCompression: true,
            enableZippyJSON: false, protocolClasses: [MockURLProtocol.self]))
        var raw = Data()
        let request = AnyBlazeRequest<Data>(path: "/raw", headers: BlazeHeaders(["Accept-Encoding": "identity"]),
                                           streamDecompressionEnabled: false)
        for try await chunk in client.streamBytes(request, maximumBytes: compressed.count) { raw.append(chunk) }
        #expect(raw == compressed)
        do {
            for try await _ in client.streamBytes(AnyBlazeRequest<Data>(path: "/expanded"), maximumBytes: 1024) {}
            Issue.record("Accepted decompressed body beyond per-call cap")
        } catch let error as BlazeError {
            switch error {
            case .compressionFailed(let message), .decodingFailed(let message):
                #expect(message.contains("exceeded limit"))
            default: Issue.record("Unexpected error: \(error)")
            }
        }
    }

    @Test("Cooldowns do not occupy permits needed by an independent origin", arguments: [false, true])
    func cooldownDoesNotHoldPermit(streaming: Bool) async throws {
        let host = host()
        defer { MockURLProtocol.unregister(host: host) }
        MockURLProtocol.register(host: host) { req in
            (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
        }
        let coordinator = BlazeRetryAfterCoordinator()
        let base = URL(string: "https://\(host)")!
        await coordinator.record("1", for: base)
        let client = BlazeClient(configuration: BlazeConfiguration(
            baseURL: base, enableZippyJSON: false,
            rateLimiterPolicy: BlazeRateLimiterPolicy(maxConcurrentRequestsPerHost: 1),
            protocolClasses: [MockURLProtocol.self]), retryAfterCoordinator: coordinator)
        let cooling = Task {
            if streaming { for try await _ in client.streamBytes(AnyBlazeRequest<Data>(path: "/cooling")) {} }
            else { _ = try await client.requestData(AnyBlazeRequest<Data>(path: "/cooling")) }
            try Task.checkCancellation()
        }
        defer { cooling.cancel() }
        try await Task.sleep(for: .milliseconds(20))
        let otherOrigin = URL(string: "https://\(host):444/independent")!
        _ = try await BlazeDeadlineExecutor.run(deadline: .now + .milliseconds(500)) {
            try await client.requestData(AnyBlazeRequest<Data>(path: "", absoluteURL: otherOrigin))
        }
        #expect(MockURLProtocol.recordedRequests(for: host).count == 1)
        cooling.cancel()
        do { try await cooling.value; Issue.record("Expected cancellation") }
        catch is CancellationError {}
        catch let error as BlazeError { #expect(error == .cancelled) }
    }

    @Test("Response callbacks run for each attempt without exposing rejected body chunks")
    func streamResponseRetries() async throws {
        let host = host()
        defer { MockURLProtocol.unregister(host: host) }
        let attempts = BlazeLock(0)
        MockURLProtocol.register(host: host) { req in
            let attempt = attempts.withLock { value in value += 1; return value }
            return (HTTPURLResponse(url: req.url!, statusCode: attempt == 1 ? 503 : 200, httpVersion: nil,
                                    headerFields: ["Retry-After": "0"])!, Data((attempt == 1 ? "error" : "success").utf8))
        }
        let client = BlazeClient(configuration: BlazeConfiguration(
            baseURL: URL(string: "https://\(host)")!, enableZippyJSON: false,
            enableExponentialBackoffRetry: true,
            exponentialBackoffPolicy: .init(maxRetries: 1, baseDelay: 0, maxDelay: 0, jitterFactor: 0),
            captureBackendErrorBody: true, protocolClasses: [MockURLProtocol.self]))
        let statuses = BlazeLock<[Int]>([])
        var data = Data()
        for try await chunk in client.streamBytes(AnyBlazeRequest<Data>(path: "/retry"), maximumBytes: 7,
                                                 onResponse: { response in statuses.withLock { $0.append(response.statusCode) } }) {
            data.append(chunk)
        }
        #expect(statuses.value == [503, 200])
        #expect(data == Data("success".utf8))
        #expect(attempts.value == 2)
    }

}
