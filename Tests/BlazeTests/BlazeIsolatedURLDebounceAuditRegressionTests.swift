import Foundation
import Testing
@testable import Blaze

private struct URLDebounceAuditResponse: Codable, Sendable, Equatable {
    let value: String
}

@Suite("Blaze isolated URL/debounce audit regressions")
struct BlazeIsolatedURLDebounceAuditRegressionTests {
    @Test("Default debounce keys distinguish exact URLs and still collapse identical URLs")
    func absoluteURLDebounceKeys() async throws {
        let host = "url-debounce-\(UUID().uuidString.lowercased()).blaze.test"
        defer { MockURLProtocol.unregister(host: host) }

        MockURLProtocol.register(host: host) { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"value":"ok"}"#.utf8))
        }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableNetworkAutoRetry: false,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        let firstURL = URL(string: "https://\(host)?signature=first")!
        let secondURL = URL(string: "https://\(host)?signature=second")!
        #expect(firstURL.path.isEmpty)
        #expect(secondURL.path.isEmpty)

        let firstRequest = AnyBlazeRequest<URLDebounceAuditResponse>(
            path: "", allowsRetry: false, absoluteURL: firstURL
        )
        let secondRequest = AnyBlazeRequest<URLDebounceAuditResponse>(
            path: "", allowsRetry: false, absoluteURL: secondURL
        )
        let distinctResponses = try await withThrowingTaskGroup(of: URLDebounceAuditResponse.self) { group in
            group.addTask {
                try await client.sendDebounced(firstRequest, duration: .milliseconds(500)).value
            }
            group.addTask {
                try await client.sendDebounced(secondRequest, duration: .milliseconds(500)).value
            }
            var responses: [URLDebounceAuditResponse] = []
            for try await response in group {
                responses.append(response)
            }
            return responses
        }
        #expect(distinctResponses.count == 2)
        #expect(MockURLProtocol.recordedRequests(for: host).compactMap { $0.url?.query }.sorted() == [
            "signature=first", "signature=second"
        ])

        let identicalTasks = [firstRequest, firstRequest].map { request in
            Task<Result<URLDebounceAuditResponse, Error>, Never> {
                do {
                    return .success(try await client.sendDebounced(request, duration: .milliseconds(500)).value)
                } catch {
                    return .failure(error)
                }
            }
        }
        let identicalResults = [await identicalTasks[0].value, await identicalTasks[1].value]
        #expect(identicalResults.filter { if case .success = $0 { true } else { false } }.count == 1)
        #expect(identicalResults.filter { if case .failure(let error as BlazeError) = $0 { error == .cancelled } else { false } }.count == 1)
        #expect(MockURLProtocol.recordedRequests(for: host).count == 3)
    }

    @Test("Absolute URLs reject missing hosts and retain signed URL bytes with an empty ordered query")
    func exactURLValidationAndEmptyOrderedQuery() throws {
        let client = BlazeClient(
            configuration: BlazeConfiguration(baseURL: URL(string: "https://example.test")!),
            startNetworkMonitor: false
        )
        let rawURL = "https://example.test/segments/a%2Fb?z=%2f&empty=&flag&z=2&cursor=a%2Bb%20c"
        let signedURL = URL(string: rawURL)!
        let request = AnyBlazeRequest<Data>(
            path: "", query: .ordered(), allowsRetry: false, absoluteURL: signedURL
        )
        let resolved = try client.resolveURL(for: request)
        #expect(resolved.absoluteString == rawURL)

        let emptyHostURL = URL(string: "https:///signed?signature=opaque")!
        let invalidRequest = AnyBlazeRequest<Data>(path: "", allowsRetry: false, absoluteURL: emptyHostURL)
        #expect(throws: BlazeError.self) {
            try client.resolveURL(for: invalidRequest)
        }
    }

    @Test("Retry-After origin rejects hosts emptied by trailing-dot normalization")
    func emptyNormalizedOriginHostIsIgnored() async {
        let coordinator = BlazeRetryAfterCoordinator()
        let emptyNormalizedHost = URL(string: "https://./")!
        await coordinator.record("60", for: emptyNormalizedHost)
        let emptyHostPending = await coordinator.hasPendingCooldown(for: emptyNormalizedHost)
        #expect(!emptyHostPending)

        let trailingDotHost = URL(string: "https://example.test./")!
        await coordinator.record("60", for: trailingDotHost)
        let normalizedHostPending = await coordinator.hasPendingCooldown(for: URL(string: "https://example.test/"))
        #expect(normalizedHostPending)
    }
}
