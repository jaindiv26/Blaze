import Foundation
import Testing
@testable import Blaze

private final class CapturingLogOutput: BlazeLogOutput, @unchecked Sendable {
    private let lock = BlazeLock<[BlazeNetworkLogEntry]>([])

    var entries: [BlazeNetworkLogEntry] {
        lock.value
    }

    func write(_ entry: BlazeNetworkLogEntry) async {
        lock.withLock { $0.append(entry) }
    }
}

private struct RetryPayload: Codable, Sendable, Equatable {
    let status: String
}

@Suite("Blaze Retries & Sanitized Interceptor Logging")
struct BlazeRetryAndInterceptorTests {
    @Test("Exponential backoff retries backend 503 failures and succeeds on final attempt")
    func exponentialBackoffBackendRetry() async throws {
        let host = "be-retry-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: host) }

        let attemptCounter = BlazeLock(0)
        MockURLProtocol.register(host: host) { req in
            let current = attemptCounter.withLock { count -> Int in
                count += 1
                return count
            }
            if current < 3 {
                let res = HTTPURLResponse(url: req.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
                return (res, Data("{\"error\":\"SENSITIVE_BACKEND_BODY\"}".utf8))
            }
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (res, Data("{\"status\":\"recovered\"}".utf8))
        }

        let logOutput = CapturingLogOutput()
        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableMetricsTracking: true,
                enableInterceptorLogging: true,
                enableExponentialBackoffRetry: true,
                exponentialBackoffPolicy: BlazeExponentialBackoffPolicy(
                    maxRetries: 3,
                    baseDelay: 0.01,
                    multiplier: 2.0,
                    maxDelay: 0.1,
                    jitterFactor: 0.0
                ),
                enableNetworkAutoRetry: false,
                protocolClasses: [MockURLProtocol.self],
                logOutputs: [logOutput]
            ),
            startNetworkMonitor: false
        )

        let response = try await client.send(AnyBlazeRequest<RetryPayload>(method: .get, path: "/health"))
        #expect(response.value.status == "recovered")
        #expect(response.metric?.retryCount == 2)
        #expect(attemptCounter.value == 3)
        #expect(logOutput.entries.count == 1)
        #expect(logOutput.entries.first?.status == .success)
    }

    @Test("Exponential backoff calculates increasing delays and honors numeric & HTTP-date Retry-After")
    func exponentialBackoffDelayMath() {
        let policy = BlazeExponentialBackoffPolicy(
            maxRetries: 4,
            baseDelay: 1.0,
            multiplier: 2.0,
            maxDelay: 10.0,
            jitterFactor: 0.0,
            honorRetryAfterHeader: true
        )
        #expect(policy.delay(forRetryAttempt: 0) == 1.0)
        #expect(policy.delay(forRetryAttempt: 1) == 2.0)
        #expect(policy.delay(forRetryAttempt: 2) == 4.0)
        #expect(policy.delay(forRetryAttempt: 3) == 8.0)
        #expect(policy.delay(forRetryAttempt: 4) == 10.0)
        #expect(policy.delay(forRetryAttempt: 0, retryAfterHeader: "3") == 3.0)

        let reference = Date(timeIntervalSince1970: 1_761_031_674) // Wed, 21 Oct 2025 07:27:54 GMT
        let parsedHTTPDate = BlazeExponentialBackoffPolicy.parseRetryAfter(
            "Wed, 21 Oct 2025 07:28:00 GMT",
            relativeTo: reference
        )
        #expect(parsedHTTPDate == 6.0)
        #expect(
            policy.delay(
                forRetryAttempt: 0,
                retryAfterHeader: "Wed, 21 Oct 2025 07:28:00 GMT",
                referenceDate: reference
            ) == 6.0
        )
    }

    @Test("Auto-retries transient network URLError failures when enabled, and stops when toggled off")
    func networkAutoRetryToggle() async throws {
        let host = "net-retry-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: host) }

        let attempts = BlazeLock(0)
        MockURLProtocol.register(host: host) { req in
            let current = attempts.withLock { count -> Int in
                count += 1
                return count
            }
            if current == 1 {
                throw URLError(.networkConnectionLost)
            }
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (res, Data("{\"status\":\"ok\"}".utf8))
        }

        // Enabled
        let retryClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableInterceptorLogging: false,
                enableExponentialBackoffRetry: false,
                enableNetworkAutoRetry: true,
                networkRetryPolicy: BlazeNetworkRetryPolicy(maxRetries: 2, delay: 0.01),
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        let response = try await retryClient.send(AnyBlazeRequest<RetryPayload>(method: .get, path: "/flaky"))
        #expect(response.value.status == "ok")
        #expect(attempts.value == 2)

        // Disabled via initializer toggle
        attempts.setValue(0)
        let noRetryClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableInterceptorLogging: false,
                enableExponentialBackoffRetry: false,
                enableNetworkAutoRetry: false,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        await #expect(throws: BlazeError.self) {
            _ = try await noRetryClient.send(AnyBlazeRequest<RetryPayload>(method: .get, path: "/flaky"))
        }
        #expect(attempts.value == 1)
    }

    @Test("Interceptor logs success/failure + error type + metrics, redacts sensitive query params, and NEVER logs bodies")
    func interceptorExcludesBodiesAndRedactsQuery() async throws {
        let host = "log-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: host) }

        let secretRequestToken = "SUPER_SECRET_REQ_BODY_9911"
        let secretResponseToken = "SUPER_SECRET_RES_BODY_8822"
        let secretQueryToken = "SECRET_JWT_QUERY_7733"

        MockURLProtocol.register(host: host) { req in
            if req.url?.path == "/fail" {
                let res = HTTPURLResponse(url: req.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
                return (res, Data("{\"secret\":\"\(secretResponseToken)\"}".utf8))
            }
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (res, Data("{\"status\":\"\(secretResponseToken)\"}".utf8))
        }

        let logOutput = CapturingLogOutput()
        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableMetricsTracking: true,
                enableInterceptorLogging: true,
                enableExponentialBackoffRetry: false,
                protocolClasses: [MockURLProtocol.self],
                logOutputs: [logOutput]
            ),
            startNetworkMonitor: false
        )

        _ = try await client.send(
            AnyBlazeRequest<RetryPayload>(
                method: .post,
                path: "/ok",
                query: BlazeQueryBuilder().adding("token", secretQueryToken).adding("page", 2),
                body: .text(secretRequestToken)
            )
        )

        await #expect(throws: BlazeError.self) {
            _ = try await client.send(
                AnyBlazeRequest<RetryPayload>(
                    method: .post,
                    path: "/fail",
                    body: .text(secretRequestToken)
                )
            )
        }

        let entries = logOutput.entries
        #expect(entries.count == 2)

        #expect(entries[0].status == .success)
        #expect(entries[0].errorType == nil)
        #expect(entries[0].metric != nil)
        #expect(entries[0].endpoint.contains("token=REDACTED"))
        #expect(entries[0].endpoint.contains("page=2"))
        #expect(!entries[0].endpoint.contains(secretQueryToken))
        #expect(!entries[0].formattedMessage.contains(secretQueryToken))
        #expect(!entries[0].formattedMessage.contains(secretRequestToken))
        #expect(!entries[0].formattedMessage.contains(secretResponseToken))

        #expect(entries[1].status == .failure)
        #expect(entries[1].errorType == .backend)
        #expect(entries[1].httpStatusCode == 400)
        #expect(!entries[1].formattedMessage.contains(secretRequestToken))
        #expect(!entries[1].formattedMessage.contains(secretResponseToken))
    }
}
