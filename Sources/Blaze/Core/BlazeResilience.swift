import Foundation
import Network

// MARK: - Redirect Policy

/// Controls how HTTP `3xx` redirects are handled by `URLSession`.
public enum BlazeRedirectPolicy: Sendable, Equatable {
    /// Standard `URLSession` redirect behavior.
    case followAll
    /// Follows redirects only when scheme & host remain unchanged; optionally strips `Authorization`/`Cookie`
    /// if redirecting cross-host is ever allowed, or blocks cross-host redirects outright.
    case followSameHostOnly
    /// Refuses all HTTP redirects and returns the raw `3xx` response.
    case deny
}

// MARK: - Circuit Breaker

/// Per-host circuit breaker policy failing fast when an upstream experiences sustained errors.
public struct BlazeCircuitBreakerPolicy: Sendable, Equatable {
    /// Consecutive failures before opening the circuit for the host.
    public var failureThreshold: Int
    /// How long the circuit remains open before transitioning to half-open.
    public var cooldownDuration: TimeInterval
    /// Status codes considered upstream breaker failures.
    public var failureStatusCodes: Set<Int>

    public init(
        failureThreshold: Int = 5,
        cooldownDuration: TimeInterval = 30.0,
        failureStatusCodes: Set<Int> = [500, 502, 503, 504, 599]
    ) {
        self.failureThreshold = max(1, failureThreshold)
        self.cooldownDuration = max(0.05, cooldownDuration)
        self.failureStatusCodes = failureStatusCodes
    }

    public static let `default` = BlazeCircuitBreakerPolicy()
}

/// Actor managing per-host circuit breaker state (`closed` / `open` / `halfOpen`).
public actor BlazeCircuitBreaker {
    public enum State: String, Sendable, Equatable {
        case closed
        case open
        case halfOpen
    }

    private struct HostBucket {
        var state: State = .closed
        var consecutiveFailures: Int = 0
        var openedAt: Date?
        var halfOpenInFlight: Bool = false
    }

    public let policy: BlazeCircuitBreakerPolicy
    private var buckets: [String: HostBucket] = [:]

    public init(policy: BlazeCircuitBreakerPolicy) {
        self.policy = policy
    }

    public func currentState(for host: String) -> State {
        let key = host.lowercased()
        guard let bucket = buckets[key] else { return .closed }
        if bucket.state == .open,
           let openedAt = bucket.openedAt,
           Date().timeIntervalSince(openedAt) >= policy.cooldownDuration {
            return .halfOpen
        }
        return bucket.state
    }

    public func checkAvailability(for host: String) throws {
        let key = host.lowercased()
        guard var bucket = buckets[key] else { return }

        switch bucket.state {
        case .closed:
            return
        case .open:
            if let openedAt = bucket.openedAt,
               Date().timeIntervalSince(openedAt) >= policy.cooldownDuration {
                bucket.state = .halfOpen
                bucket.halfOpenInFlight = true
                buckets[key] = bucket
                return
            }
            throw BlazeError.circuitBreakerOpen(host: host)
        case .halfOpen:
            if bucket.halfOpenInFlight {
                throw BlazeError.circuitBreakerOpen(host: host)
            }
            bucket.halfOpenInFlight = true
            buckets[key] = bucket
        }
    }

    public func recordSuccess(for host: String) {
        let key = host.lowercased()
        buckets[key] = HostBucket(state: .closed, consecutiveFailures: 0, openedAt: nil, halfOpenInFlight: false)
    }

    public func recordFailure(for host: String, statusCode: Int?) {
        let key = host.lowercased()
        if let statusCode, !policy.failureStatusCodes.contains(statusCode) {
            return
        }
        var bucket = buckets[key] ?? HostBucket()
        bucket.halfOpenInFlight = false
        bucket.consecutiveFailures += 1
        if bucket.state == .halfOpen || bucket.consecutiveFailures >= policy.failureThreshold {
            bucket.state = .open
            bucket.openedAt = Date()
        }
        buckets[key] = bucket
    }

    public func reset(host: String? = nil) {
        if let host {
            buckets.removeValue(forKey: host.lowercased())
        } else {
            buckets.removeAll()
        }
    }
}

// MARK: - Per-Host Concurrency & Rate Limiter

/// Per-host concurrency and sliding-window request rate limit configuration.
public struct BlazeRateLimiterPolicy: Sendable, Equatable {
    /// Maximum simultaneous in-flight requests per host (`nil` = unlimited).
    public var maxConcurrentRequestsPerHost: Int?
    /// Maximum request dispatches per `windowDuration` per host (`nil` = unlimited).
    public var maxRequestsPerWindow: Int?
    public var windowDuration: TimeInterval

    public init(
        maxConcurrentRequestsPerHost: Int? = 8,
        maxRequestsPerWindow: Int? = nil,
        windowDuration: TimeInterval = 1.0
    ) {
        self.maxConcurrentRequestsPerHost = maxConcurrentRequestsPerHost.map { max(1, $0) }
        self.maxRequestsPerWindow = maxRequestsPerWindow.map { max(1, $0) }
        self.windowDuration = max(0.05, windowDuration)
    }
}

/// Actor throttling outbound requests per host cleanly while respecting Task cancellation.
public actor BlazeRateLimiter {
    private struct HostState {
        var activeCount: Int = 0
        var waiters: [CheckedContinuation<Void, Error>] = []
        var recentTimestamps: [ContinuousClock.Instant] = []
    }

    public let policy: BlazeRateLimiterPolicy
    private var states: [String: HostState] = [:]

    public init(policy: BlazeRateLimiterPolicy) {
        self.policy = policy
    }

    public func acquire(host: String) async throws {
        let key = host.lowercased()

        // 1. Concurrency gate
        if let maxConcurrent = policy.maxConcurrentRequestsPerHost {
            while (states[key]?.activeCount ?? 0) >= maxConcurrent {
                try Task.checkCancellation()
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    var state = states[key] ?? HostState()
                    state.waiters.append(continuation)
                    states[key] = state
                }
            }
        }

        var state = states[key] ?? HostState()
        state.activeCount += 1
        states[key] = state

        // 2. Sliding-window rate gate
        if let maxPerWindow = policy.maxRequestsPerWindow {
            while true {
                try Task.checkCancellation()
                let now = ContinuousClock.now
                let cutoff = now - .seconds(policy.windowDuration)
                var current = states[key] ?? HostState()
                current.recentTimestamps.removeAll { $0 < cutoff }
                if current.recentTimestamps.count < maxPerWindow {
                    current.recentTimestamps.append(now)
                    states[key] = current
                    break
                }
                let earliest = current.recentTimestamps.first ?? now
                let sleepDuration = earliest + .seconds(policy.windowDuration) - now
                states[key] = current
                if sleepDuration > .zero {
                    do {
                        try await Task.sleep(for: sleepDuration)
                    } catch {
                        release(host: key)
                        throw BlazeError.classify(error)
                    }
                }
            }
        }
    }

    public func release(host: String) {
        let key = host.lowercased()
        guard var state = states[key] else { return }
        state.activeCount = max(0, state.activeCount - 1)
        if !state.waiters.isEmpty {
            let next = state.waiters.removeFirst()
            states[key] = state
            next.resume(returning: ())
        } else {
            states[key] = state
        }
    }
}

// MARK: - In-Memory API Response Cache (OOM-purgeable)

internal struct BlazeCachedAPIResponse: Sendable {
    let data: Data
    let statusCode: Int
    let headers: BlazeHeaders
    let url: URL?
    let cachedAt: Date
    let etag: String?
    let lastModified: String?
}

internal final class BlazeResponseCache: @unchecked Sendable {
    private let maxBytes: Int
    private let lock = BlazeLock<CacheState>(CacheState())

    private struct CacheState {
        var entries: [String: BlazeCachedAPIResponse] = [:]
        var lruOrder: [String] = []
        var totalBytes: Int = 0
    }

    init(maxBytes: Int = 16 * 1024 * 1024) {
        self.maxBytes = max(0, maxBytes)
    }

    func entry(for key: String) -> BlazeCachedAPIResponse? {
        lock.withLock { state in
            guard let found = state.entries[key] else { return nil }
            state.lruOrder.removeAll { $0 == key }
            state.lruOrder.append(key)
            return found
        }
    }

    func store(_ response: BlazeCachedAPIResponse, for key: String) {
        guard maxBytes > 0, response.data.count <= maxBytes else { return }
        lock.withLock { state in
            if let existing = state.entries.removeValue(forKey: key) {
                state.totalBytes -= existing.data.count
                state.lruOrder.removeAll { $0 == key }
            }
            state.entries[key] = response
            state.lruOrder.append(key)
            state.totalBytes += response.data.count

            while state.totalBytes > maxBytes, !state.lruOrder.isEmpty {
                let evictedKey = state.lruOrder.removeFirst()
                if let evicted = state.entries.removeValue(forKey: evictedKey) {
                    state.totalBytes -= evicted.data.count
                }
            }
        }
    }

    @discardableResult
    func purgeAll() -> Int {
        lock.withLock { state in
            let count = state.entries.count
            state.entries.removeAll()
            state.lruOrder.removeAll()
            state.totalBytes = 0
            return count
        }
    }

    var currentEntryCount: Int {
        lock.value.entries.count
    }

    var currentByteCount: Int {
        lock.value.totalBytes
    }
}

// MARK: - Public Connectivity Monitor

/// Snapshot of live OS network reachability and interface properties.
public struct BlazeConnectivityStatus: Sendable, Equatable {
    public enum InterfaceType: String, Sendable, Equatable {
        case wifi
        case cellular
        case wiredEthernet
        case other
        case none
    }

    public let isConnected: Bool
    public let interfaceType: InterfaceType
    public let isExpensive: Bool
    public let isConstrained: Bool

    public init(
        isConnected: Bool,
        interfaceType: InterfaceType,
        isExpensive: Bool,
        isConstrained: Bool
    ) {
        self.isConnected = isConnected
        self.interfaceType = interfaceType
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
    }

    internal init(path: NWPath) {
        let connected = path.status == .satisfied
        let iface: InterfaceType
        if !connected {
            iface = .none
        } else if path.usesInterfaceType(.wifi) {
            iface = .wifi
        } else if path.usesInterfaceType(.cellular) {
            iface = .cellular
        } else if path.usesInterfaceType(.wiredEthernet) {
            iface = .wiredEthernet
        } else {
            iface = .other
        }
        self.isConnected = connected
        self.interfaceType = iface
        self.isExpensive = path.isExpensive
        self.isConstrained = path.isConstrained
    }

    public static let unknown = BlazeConnectivityStatus(
        isConnected: true,
        interfaceType: .other,
        isExpensive: false,
        isConstrained: false
    )
}

/// Public observable connectivity monitor streaming live `NWPathMonitor` transitions.
public final class BlazeConnectivityMonitor: @unchecked Sendable {
    private let monitor: NWPathMonitor
    private let queue = DispatchQueue(label: "com.blaze.connectivity.monitor", qos: .utility)
    private let statusLock = BlazeLock<BlazeConnectivityStatus>(.unknown)
    private let continuationsLock = BlazeLock<[UUID: AsyncStream<BlazeConnectivityStatus>.Continuation]>([:])

    public init(startImmediately: Bool = true) {
        self.monitor = NWPathMonitor()
        if startImmediately {
            start()
        }
    }

    deinit {
        stop()
    }

    public var currentStatus: BlazeConnectivityStatus {
        statusLock.value
    }

    public func start() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let next = BlazeConnectivityStatus(path: path)
            let changed = self.statusLock.withLock { current -> Bool in
                if current == next { return false }
                current = next
                return true
            }
            if changed {
                let continuations = Array(self.continuationsLock.value.values)
                for continuation in continuations {
                    continuation.yield(next)
                }
            }
        }
        monitor.start(queue: queue)
    }

    public func stop() {
        monitor.cancel()
        let active = continuationsLock.withLock { map -> [AsyncStream<BlazeConnectivityStatus>.Continuation] in
            let copy = Array(map.values)
            map.removeAll()
            return copy
        }
        for continuation in active {
            continuation.finish()
        }
    }

    /// Streams current and future `BlazeConnectivityStatus` updates.
    public func updates() -> AsyncStream<BlazeConnectivityStatus> {
        let id = UUID()
        return AsyncStream { continuation in
            continuation.yield(self.statusLock.value)
            self.continuationsLock.withLock { $0[id] = continuation }
            continuation.onTermination = { [weak self] _ in
                self?.continuationsLock.withLock { _ = $0.removeValue(forKey: id) }
            }
        }
    }
}
