import Foundation
import Testing
@testable import Blaze

private actor DispatchRegressionBreaker: BlazeCircuitBreaking {
    private var checks = 0
    private var failures = 0

    func currentState(for host: String) -> BlazeCircuitBreaker.State { .closed }

    func checkAvailability(for host: String) throws {
        checks += 1
    }

    func recordSuccess(for host: String) {}

    func recordFailure(for host: String, statusCode: Int?) {
        failures += 1
    }

    func releaseProbe(for host: String) {}

    func reset(host: String?) {}

    func counts() -> (checks: Int, failures: Int) {
        (checks, failures)
    }
}

@Suite("Antigravity Retry Dispatch Regression Tests", .serialized)
struct BlazeAntigravityRetryDispatchRegressionTests {
    @Test("Streaming cooldown timeout is bounded and does not touch the breaker")
    func streamingCooldownTimeoutDoesNotAcquireBreakerProbe() async throws {
        let host = "dispatch-timeout-\(UUID().uuidString.lowercased()).test"
        defer { MockURLProtocol.unregister(host: host) }
        MockURLProtocol.register(host: host) { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
        }

        let breaker = DispatchRegressionBreaker()
        let coordinator = BlazeRetryAfterCoordinator()
        let baseURL = URL(string: "https://\(host)")!
        await coordinator.record("0.4", for: baseURL)
        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: baseURL,
                enableZippyJSON: false,
                resourceTimeout: 0.06,
                protocolClasses: [MockURLProtocol.self]
            ),
            circuitBreaker: breaker,
            retryAfterCoordinator: coordinator
        )

        do {
            for try await _ in client.streamBytes(AnyBlazeRequest<Data>(path: "/cooldown")) {}
            Issue.record("Expected resource timeout during cooldown")
        } catch let error as BlazeError {
            guard case .networkFailure(let urlError) = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
            #expect(urlError.code == .timedOut)
        }

        let counts = await breaker.counts()
        #expect(counts.checks == 0)
        #expect(counts.failures == 0)

        let recoveryClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: baseURL,
                enableZippyJSON: false,
                resourceTimeout: 1,
                protocolClasses: [MockURLProtocol.self]
            ),
            circuitBreaker: breaker,
            retryAfterCoordinator: coordinator
        )
        for try await _ in recoveryClient.streamBytes(AnyBlazeRequest<Data>(path: "/after-timeout")) {}
        let finalCounts = await breaker.counts()
        #expect(finalCounts.checks == 1)
        #expect(finalCounts.failures == 0)
        #expect(MockURLProtocol.recordedRequests(for: host).count == 1)
    }

    @Test("A dispatch deadline also bounds a queued concurrency permit without leaking it")
    func queuedPermitDeadline() async throws {
        let host = "dispatch-queued.test"
        let url = URL(string: "https://\(host)/")!
        let limiter = BlazeRateLimiter(policy: BlazeRateLimiterPolicy(maxConcurrentRequestsPerHost: 1))
        try await limiter.acquire(host: host)
        let executor = BlazeResilientExecutor(
            baseURL: url, exponentialBackoffPolicy: nil, networkRetryPolicy: nil,
            requestAdapters: [], authRefreshHandler: nil,
            authCoordinator: BlazeAuthRefreshCoordinator(), circuitBreaker: nil,
            rateLimiter: limiter, interceptors: [], redactedQueryParameters: [],
            metricsTracker: BlazeMetricTracker(isEnabled: false)
        )
        let start = ContinuousClock.now
        do {
            _ = try await BlazeDeadlineExecutor.run(deadline: start + .seconds(1)) {
                try await executor.waitForDispatch(host: host, url: url, deadline: start + .milliseconds(60))
            }
            Issue.record("Expected queued permit timeout")
        } catch let BlazeError.networkFailure(error) {
            #expect(error.code == .timedOut)
        }
        #expect(start.duration(to: .now) < .milliseconds(500))
        await limiter.release(host: host)
        _ = try await executor.waitForDispatch(host: host, url: url, deadline: .now + .milliseconds(500))
        await limiter.release(host: host)
    }

    @Test("A cooldown recheck refunds its unsent sliding-window reservation")
    func cooldownRecheckDoesNotChargeUnsentRequest() async throws {
        let host = "dispatch-quota-\(UUID().uuidString.lowercased()).test"
        let url = URL(string: "https://\(host)/")!
        let limiter = BlazeRateLimiter(
            policy: BlazeRateLimiterPolicy(
                maxConcurrentRequestsPerHost: 1,
                maxRequestsPerWindow: 1,
                windowDuration: 0.6
            )
        )
        try await limiter.acquire(host: host)
        await limiter.release(host: host)

        let coordinator = BlazeRetryAfterCoordinator()
        let executor = BlazeResilientExecutor(
            baseURL: url,
            exponentialBackoffPolicy: nil,
            networkRetryPolicy: nil,
            requestAdapters: [],
            authRefreshHandler: nil,
            authCoordinator: BlazeAuthRefreshCoordinator(),
            circuitBreaker: nil,
            rateLimiter: limiter,
            interceptors: [],
            redactedQueryParameters: [],
            metricsTracker: BlazeMetricTracker(isEnabled: false),
            retryAfterCoordinator: coordinator
        )
        let waiting = Task {
            try await executor.waitForDispatch(host: host, url: url)
        }
        defer { waiting.cancel() }

        try await Task.sleep(for: .milliseconds(500))
        await coordinator.record("0.25", for: url)
        let permitID: UUID?
        do {
            permitID = try await BlazeDeadlineExecutor.run(deadline: .now + .seconds(0.45)) {
                try await waiting.value
            }
        } catch {
            waiting.cancel()
            _ = try? await waiting.value
            throw error
        }
        if permitID != nil {
            await limiter.release(host: host)
        }
    }
}
