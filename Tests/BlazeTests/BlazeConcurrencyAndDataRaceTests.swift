import Foundation
import Testing
@testable import Blaze

// MARK: - Helpers

private struct RaceItem: Codable, Sendable, Equatable {
    let n: Int
}

private struct RaceGetRequest: BlazeRequest {
    typealias Response = RaceItem
    let method: BlazeHTTPMethod = .get
    let path: String
    var cancellationKey: String? = nil
    var cachePolicy: BlazeAPICachePolicy? = nil
}

private actor SingleFlightCounter: BlazeAuthRefreshHandler {
    private(set) var refreshes = 0
    func refreshCredentials() async throws {
        refreshes += 1
        try await Task.sleep(for: .milliseconds(25))
    }
}

@Suite("Blaze Multi-Threaded, Data Race & Cancellation Safety Stress Tests")
struct BlazeConcurrencyAndDataRaceTests {

    @Test("Concurrent BlazeClient requests, host switching, memory purging, and partial cancellations show zero races or crashes")
    func clientConcurrentStressAndHostSwitching() async throws {
        let hostA = "race-a-\(UUID().uuidString).test"
        let hostB = "race-b-\(UUID().uuidString).test"
        let payload = Data("{\"n\":7}".utf8)

        MockURLProtocol.register(host: hostA, delay: 0.005) { req in
            let r = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["ETag": "\"v1\""])!
            return (r, payload)
        }
        MockURLProtocol.register(host: hostB, delay: 0.005) { req in
            let r = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["ETag": "\"v2\""])!
            return (r, payload)
        }
        defer {
            MockURLProtocol.unregister(host: hostA)
            MockURLProtocol.unregister(host: hostB)
        }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(hostA)")!,
                enableMetricsTracking: true,
                enableHTTP3: false,
                enableRequestCoalescing: true,
                defaultCachePolicy: .returnCacheDataElseLoad(maxAge: 60),
                responseCacheMemoryLimitBytes: 128 * 1024,
                enablePersistentResponseCache: true,
                responseCacheDiskLimitBytes: 256 * 1024,
                responseCacheNamespace: "race-\(UUID().uuidString)",
                enableAutomaticMemoryWarningPurge: true,
                protocolClasses: [MockURLProtocol.self]
            )
        )
        defer { client.clearAllCaches() }

        await withTaskGroup(of: Void.self) { group in
            for idx in 0..<40 {
                group.addTask {
                    if idx % 7 == 0 {
                        try? client.updateHost(idx.isMultiple(of: 2) ? hostA : hostB)
                    }
                    if idx % 9 == 0 {
                        client.purgeInMemoryAssets(reason: .systemMemoryPressure)
                    }
                    let req = RaceGetRequest(
                        path: "/items/\(idx % 4)",
                        cancellationKey: "group-\(idx % 3)"
                    )
                    if idx % 5 == 0 {
                        let task = Task {
                            _ = try? await client.send(req)
                        }
                        try? await Task.sleep(for: .milliseconds(2))
                        task.cancel()
                        await task.value
                    } else {
                        _ = try? await client.send(req)
                    }
                }
            }
            group.addTask {
                _ = await client.cancelRequests(withKey: "group-0")
            }
        }
        _ = await client.cancelAllRequests()
    }

    @Test("BlazeInFlightCoalescer safely cancels individual callers while keeping surviving callers alive, propagates errors, and cancels shared task if all cancel")
    func coalescerPartialAndFullCancellation() async throws {
        let coalescer = BlazeInFlightCoalescer()
        let executions = BlazeLock(0)
        let firstStarted = BlazeLock(false)

        let t1 = Task {
            try await coalescer.run(key: "shared-key") {
                executions.withLock { $0 += 1 }
                firstStarted.setValue(true)
                try await Task.sleep(for: .milliseconds(150))
                return BlazeResponse(
                    requestID: UUID(),
                    value: RaceItem(n: 42),
                    statusCode: 200,
                    headers: BlazeHeaders(),
                    url: nil,
                    metric: nil
                )
            }
        }
        for _ in 0..<50 {
            if firstStarted.value { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let t2 = Task {
            try await coalescer.run(key: "shared-key") {
                executions.withLock { $0 += 1 }
                try await Task.sleep(for: .milliseconds(150))
                return BlazeResponse(
                    requestID: UUID(),
                    value: RaceItem(n: 42),
                    statusCode: 200,
                    headers: BlazeHeaders(),
                    url: nil,
                    metric: nil
                )
            }
        }

        try await Task.sleep(for: .milliseconds(15))
        t1.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await t1.value
        }
        let res2 = try await t2.value
        #expect(res2.value.n == 42)
        #expect(executions.value == 1)

        // Coalesced operation error propagates to all waiters
        await #expect(throws: BlazeError.self) {
            let _: BlazeResponse<RaceItem> = try await coalescer.run(key: "failing-key") {
                throw BlazeError.invalidResponse
            }
        }

        // Cancelling all waiters cancels the shared underlying task
        let allStarted = BlazeLock(false)
        let cancelledFlag = BlazeLock(false)
        let t3 = Task {
            try await coalescer.run(key: "all-cancel") {
                allStarted.setValue(true)
                do {
                    try await Task.sleep(for: .seconds(5))
                } catch {
                    cancelledFlag.setValue(true)
                    throw error
                }
                return BlazeResponse(requestID: UUID(), value: RaceItem(n: 1), statusCode: 200, headers: BlazeHeaders(), url: nil, metric: nil)
            }
        }
        for _ in 0..<50 {
            if allStarted.value { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let t4 = Task {
            try await coalescer.run(key: "all-cancel") {
                BlazeResponse(requestID: UUID(), value: RaceItem(n: 1), statusCode: 200, headers: BlazeHeaders(), url: nil, metric: nil)
            }
        }
        try await Task.sleep(for: .milliseconds(15))
        t3.cancel()
        t4.cancel()
        _ = try? await t3.value
        _ = try? await t4.value
        for _ in 0..<100 {
            if cancelledFlag.value { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(cancelledFlag.value == true)
    }

    @Test("BlazeRateLimiter concurrent contention with frequent cancellations never leaks concurrency slots")
    func rateLimiterConcurrentContentionNoSlotLeaks() async throws {
        let limiter = BlazeRateLimiter(
            policy: BlazeRateLimiterPolicy(maxConcurrentRequestsPerHost: 2, maxRequestsPerWindow: 20, windowDuration: 0.1)
        )

        await withTaskGroup(of: Void.self) { group in
            for idx in 0..<30 {
                group.addTask {
                    if idx.isMultiple(of: 3) {
                        let cancelledTask = Task {
                            try await limiter.acquire(host: "busy.test")
                            await limiter.release(host: "busy.test")
                        }
                        try? await Task.sleep(for: .milliseconds(2))
                        cancelledTask.cancel()
                        _ = try? await cancelledTask.value
                    } else {
                        if (try? await limiter.acquire(host: "busy.test")) != nil {
                            try? await Task.sleep(for: .milliseconds(5))
                            await limiter.release(host: "busy.test")
                        }
                    }
                }
            }
        }

        try await limiter.acquire(host: "busy.test")
        try await limiter.acquire(host: "busy.test")
        await limiter.release(host: "busy.test")
        await limiter.release(host: "busy.test")
    }

    @Test("Concurrent BlazeUserAgentProvider, BlazeTwoTierResponseCache, BlazeCDNClient, BlazeMetricTracker, BlazeConnectivityMonitor, and BlazeWebSocketClient remain race-free")
    func multiComponentTSanStress() async throws {
        let ua = BlazeUserAgentProvider(startMonitoring: true)
        let cache = BlazeTwoTierResponseCache(
            memoryLimitBytes: 8 * 1024,
            diskLimitBytes: 16 * 1024,
            namespace: "tsan-cache-\(UUID().uuidString)"
        )
        defer { cache.clearAll() }

        let tracker = BlazeMetricTracker(isEnabled: true, maxStoredMetrics: 50)
        let monitor = BlazeConnectivityMonitor(startImmediately: true)
        defer { monitor.stop() }

        let breaker = BlazeCircuitBreaker(
            policy: BlazeCircuitBreakerPolicy(failureThreshold: 3, cooldownDuration: 0.05)
        )

        let authCoordinator = BlazeAuthRefreshCoordinator()
        let refreshHandler = SingleFlightCounter()

        let ws = BlazeWebSocketClient(
            configuration: BlazeWebSocketConfiguration(url: URL(string: "ws://127.0.0.1:1/ws")!)
        )

        await withTaskGroup(of: Void.self) { group in
            for i in 0..<25 {
                group.addTask {
                    ua.addToken(key: "K\(i % 5)", value: "V\(i)")
                    if i % 4 == 0 {
                        ua.addCustomSuffix("Suf/\(i)")
                    }
                    _ = ua.userAgentString()
                    _ = ua.networkType
                }
            }

            for i in 0..<30 {
                group.addTask {
                    let key = "item-\(i % 6)"
                    let entry = BlazeCachedAPIResponse(
                        data: Data(repeating: UInt8(i % 250), count: 256),
                        statusCode: 200,
                        headers: BlazeHeaders(["ETag": "\"\(i)\""]),
                        url: nil,
                        cachedAt: Date(),
                        etag: "\"\(i)\"",
                        lastModified: nil
                    )
                    cache.store(entry, for: key)
                    _ = cache.entry(for: key)
                    if i % 8 == 0 {
                        cache.purgeInMemory()
                    }
                }
            }

            for i in 0..<25 {
                group.addTask {
                    let id = UUID()
                    let m = BlazeAPIMetric(
                        requestID: id,
                        method: .get,
                        host: "tsan.test",
                        path: "/\(i)",
                        statusCode: 200,
                        outcome: .success,
                        initTimeMs: 1,
                        networkTimeMs: 2,
                        parsingTimeMs: 1,
                        retryCount: 0
                    )
                    await tracker.record(m)
                    await tracker.recordRenderingTime(requestID: id, durationMs: Double(i))
                    _ = await tracker.allMetrics()
                }
            }

            for _ in 0..<8 {
                group.addTask {
                    try? await authCoordinator.refreshIfNeeded(using: refreshHandler)
                }
            }

            for i in 0..<10 {
                group.addTask {
                    let sub = Task {
                        for await _ in monitor.updates() {
                            break
                        }
                    }
                    monitor.applyStatus(
                        BlazeConnectivityStatus(
                            isConnected: !i.isMultiple(of: 3),
                            interfaceType: i.isMultiple(of: 2) ? .wifi : .cellular,
                            isExpensive: false,
                            isConstrained: false
                        )
                    )
                    await sub.value
                }
            }

            for i in 0..<20 {
                group.addTask {
                    _ = try? await breaker.checkAvailability(for: "cb.test")
                    if i % 3 == 0 {
                        await breaker.recordFailure(for: "cb.test", statusCode: 500)
                    } else {
                        await breaker.recordSuccess(for: "cb.test")
                    }
                }
            }

            for i in 0..<6 {
                group.addTask {
                    if i.isMultiple(of: 2) {
                        await ws.connect()
                    } else {
                        await ws.disconnect()
                    }
                }
            }
        }

        await ws.disconnect()
        #expect(await refreshHandler.refreshes == 1)
    }
}
