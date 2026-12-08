import Foundation
import Network

// MARK: - Redirect Policy

/// Controls how HTTP `3xx` redirects are handled by `URLSession`.
public enum BlazeRedirectPolicy: Sendable, Equatable {
    /// Standard `URLSession` redirect behavior.
    case followAll
    /// Follows redirects only when scheme & host remain unchanged; blocks cross-host redirects.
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
public actor BlazeCircuitBreaker: BlazeCircuitBreaking {
    public enum State: String, Sendable, Equatable {
        case closed
        case open
        case halfOpen
    }

    private struct HostBucket {
        var state: State = .closed
        var consecutiveFailures: Int = 0
        var openedAt: Date?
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
                buckets[key] = bucket
                return
            }
            throw BlazeError.circuitBreakerOpen(host: host)
        case .halfOpen:
            throw BlazeError.circuitBreakerOpen(host: host)
        }
    }

    public func recordSuccess(for host: String) {
        let key = host.lowercased()
        buckets[key] = HostBucket(state: .closed, consecutiveFailures: 0, openedAt: nil)
    }

    public func recordFailure(for host: String, statusCode: Int?) {
        let key = host.lowercased()
        if let statusCode, !policy.failureStatusCodes.contains(statusCode) {
            return
        }
        var bucket = buckets[key] ?? HostBucket()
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
public actor BlazeRateLimiter: BlazeRateLimiting {
    private final class WaiterBox: @unchecked Sendable {
        let id = UUID()
        private let lock = BlazeLock<(resumed: Bool, continuation: CheckedContinuation<Void, Error>?)>((false, nil))

        func attach(_ continuation: CheckedContinuation<Void, Error>) -> Bool {
            lock.withLock { state in
                if state.resumed {
                    return false
                }
                state.continuation = continuation
                return true
            }
        }

        @discardableResult
        func resume(with result: Result<Void, Error>) -> Bool {
            let cont = lock.withLock { state -> CheckedContinuation<Void, Error>? in
                if state.resumed { return nil }
                state.resumed = true
                let c = state.continuation
                state.continuation = nil
                return c
            }
            guard let cont else { return false }
            cont.resume(with: result)
            return true
        }
    }

    private struct HostState {
        var activeCount: Int = 0
        var waiters: [WaiterBox] = []
        var recentTimestamps: [ContinuousClock.Instant] = []
    }

    public let policy: BlazeRateLimiterPolicy
    private var states: [String: HostState] = [:]

    public init(policy: BlazeRateLimiterPolicy) {
        self.policy = policy
    }

    public func acquire(host: String) async throws {
        let key = host.lowercased()

        // 1. Concurrency gate with cancellation-safe waiter queue
        if let maxConcurrent = policy.maxConcurrentRequestsPerHost {
            while (states[key]?.activeCount ?? 0) >= maxConcurrent {
                try Task.checkCancellation()
                let waiter = WaiterBox()
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        if !waiter.attach(continuation) {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        var state = states[key] ?? HostState()
                        state.waiters.append(waiter)
                        states[key] = state
                    }
                } onCancel: {
                    waiter.resume(with: .failure(CancellationError()))
                    Task { await self.removeWaiter(host: key, id: waiter.id) }
                }
            }
        }

        var state = states[key] ?? HostState()
        state.activeCount += 1
        states[key] = state

        // 2. Sliding-window rate gate (guaranteed release on any cancellation/error)
        if let maxPerWindow = policy.maxRequestsPerWindow {
            do {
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
                        try await Task.sleep(for: sleepDuration)
                    }
                }
            } catch {
                release(host: key)
                throw BlazeError.classify(error)
            }
        }
    }

    public func release(host: String) {
        let key = host.lowercased()
        guard var state = states[key] else { return }
        state.activeCount = max(0, state.activeCount - 1)
        while !state.waiters.isEmpty {
            let next = state.waiters.removeFirst()
            states[key] = state
            if next.resume(with: .success(())) {
                return
            }
            state = states[key] ?? state
        }
        states[key] = state
    }

    private func removeWaiter(host: String, id: UUID) {
        guard var state = states[host] else { return }
        state.waiters.removeAll { $0.id == id }
        states[host] = state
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
        self = Self.mapStatus(
            isConnected: path.status == .satisfied,
            isWiFi: path.usesInterfaceType(.wifi),
            isCellular: path.usesInterfaceType(.cellular),
            isWiredEthernet: path.usesInterfaceType(.wiredEthernet),
            isExpensive: path.isExpensive,
            isConstrained: path.isConstrained
        )
    }

    internal static func mapStatus(
        isConnected: Bool,
        isWiFi: Bool,
        isCellular: Bool,
        isWiredEthernet: Bool,
        isExpensive: Bool,
        isConstrained: Bool
    ) -> BlazeConnectivityStatus {
        let iface: InterfaceType
        if !isConnected {
            iface = .none
        } else if isWiFi {
            iface = .wifi
        } else if isCellular {
            iface = .cellular
        } else if isWiredEthernet {
            iface = .wiredEthernet
        } else {
            iface = .other
        }
        return BlazeConnectivityStatus(
            isConnected: isConnected,
            interfaceType: iface,
            isExpensive: isExpensive,
            isConstrained: isConstrained
        )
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
    private enum LifecycleState: Sendable {
        case idle
        case running
        case stopped
    }

    private let monitor: NWPathMonitor
    private let queue = DispatchQueue(label: "com.blaze.connectivity.monitor", qos: .utility)
    private let stateLock = BlazeLock<(lifecycle: LifecycleState, status: BlazeConnectivityStatus)>((.idle, .unknown))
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
        stateLock.value.status
    }

    public func start() {
        let shouldStart = stateLock.withLock { state -> Bool in
            guard state.lifecycle == .idle else { return false }
            state.lifecycle = .running
            return true
        }
        guard shouldStart else { return }

        monitor.pathUpdateHandler = { [weak self] path in
            self?.applyStatus(BlazeConnectivityStatus(path: path))
        }
        monitor.start(queue: queue)
    }

    internal func applyStatus(_ next: BlazeConnectivityStatus) {
        let changed = stateLock.withLock { state -> Bool in
            guard state.lifecycle != .stopped, state.status != next else { return false }
            state.status = next
            return true
        }
        if changed {
            let continuations = Array(continuationsLock.value.values)
            for continuation in continuations {
                continuation.yield(next)
            }
        }
    }

    public func stop() {
        let shouldCancel = stateLock.withLock { state -> Bool in
            guard state.lifecycle != .stopped else { return false }
            let wasRunning = state.lifecycle == .running
            state.lifecycle = .stopped
            return wasRunning
        }
        if shouldCancel {
            monitor.cancel()
        }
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
            let snapshot = self.stateLock.value
            continuation.yield(snapshot.status)
            if snapshot.lifecycle == .stopped {
                continuation.finish()
                return
            }
            self.continuationsLock.withLock { $0[id] = continuation }
            continuation.onTermination = { [weak self] _ in
                self?.continuationsLock.withLock { _ = $0.removeValue(forKey: id) }
            }
        }
    }
}
