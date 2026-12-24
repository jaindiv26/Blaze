import Foundation
import Network

// MARK: - Redirect Policy

/// Controls how HTTP `3xx` redirects are handled by `URLSession`.
public enum BlazeRedirectPolicy: Sendable, Equatable {
    /// Standard `URLSession` redirect behavior (strips sensitive auth/cookie headers on cross-host redirects).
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
    /// Number of consecutive successful probes required in `.halfOpen` before returning to `.closed`.
    public var halfOpenSuccessThreshold: Int

    public init(
        failureThreshold: Int = 5,
        cooldownDuration: TimeInterval = 30.0,
        failureStatusCodes: Set<Int> = [500, 502, 503, 504, 599],
        halfOpenSuccessThreshold: Int = 1
    ) {
        self.failureThreshold = max(1, failureThreshold)
        self.cooldownDuration = max(0.05, cooldownDuration)
        self.failureStatusCodes = failureStatusCodes
        self.halfOpenSuccessThreshold = max(1, halfOpenSuccessThreshold)
    }

    public static let `default` = BlazeCircuitBreakerPolicy()
}

/// Actor managing per-host circuit breaker state (`closed` / `open` / `halfOpen`) using monotonic `ContinuousClock`.
public actor BlazeCircuitBreaker: BlazeCircuitBreaking {
    public enum State: String, Sendable, Equatable {
        case closed
        case open
        case halfOpen
    }

    private struct HostBucket {
        var state: State = .closed
        var consecutiveFailures: Int = 0
        var openedAt: ContinuousClock.Instant?
        var halfOpenProbeInFlight: Bool = false
        var halfOpenSuccesses: Int = 0
        var lastUpdatedAt: ContinuousClock.Instant = .now
    }

    public let policy: BlazeCircuitBreakerPolicy
    private var buckets: [String: HostBucket] = [:]

    internal var trackedHostCount: Int {
        buckets.count
    }

    public init(policy: BlazeCircuitBreakerPolicy) {
        self.policy = policy
    }

    private func pruneStaleClosedBuckets(now: ContinuousClock.Instant) {
        guard buckets.count > 64 else { return }
        let staleCutoff = now - .seconds(max(policy.cooldownDuration * 4, 300))
        buckets = buckets.filter { _, bucket in
            if bucket.state != .closed || bucket.consecutiveFailures > 0 {
                return true
            }
            return bucket.lastUpdatedAt > staleCutoff
        }
        if buckets.count > 256 {
            let closedKeys = buckets
                .filter { $0.value.state == .closed && $0.value.consecutiveFailures == 0 }
                .sorted { $0.value.lastUpdatedAt < $1.value.lastUpdatedAt }
                .map(\.key)
            let excess = buckets.count - 256
            for key in closedKeys.prefix(excess) {
                buckets.removeValue(forKey: key)
            }
        }
    }

    public func currentState(for host: String) -> State {
        let key = host.lowercased()
        guard let bucket = buckets[key] else { return .closed }
        if bucket.state == .open,
           let openedAt = bucket.openedAt,
           ContinuousClock.now >= openedAt + .seconds(policy.cooldownDuration) {
            return .halfOpen
        }
        return bucket.state
    }

    public func checkAvailability(for host: String) throws {
        let key = host.lowercased()
        let now = ContinuousClock.now
        pruneStaleClosedBuckets(now: now)
        guard var bucket = buckets[key] else { return }

        switch bucket.state {
        case .closed:
            return
        case .open:
            if let openedAt = bucket.openedAt,
               now >= openedAt + .seconds(policy.cooldownDuration) {
                bucket.state = .halfOpen
                bucket.halfOpenProbeInFlight = true
                bucket.halfOpenSuccesses = 0
                bucket.lastUpdatedAt = now
                buckets[key] = bucket
                return
            }
            throw BlazeError.circuitBreakerOpen(host: host)
        case .halfOpen:
            if bucket.halfOpenProbeInFlight {
                throw BlazeError.circuitBreakerOpen(host: host)
            }
            bucket.halfOpenProbeInFlight = true
            bucket.lastUpdatedAt = now
            buckets[key] = bucket
        }
    }

    public func recordSuccess(for host: String) {
        let key = host.lowercased()
        let now = ContinuousClock.now
        defer { pruneStaleClosedBuckets(now: now) }
        guard var bucket = buckets[key], bucket.state == .halfOpen else {
            buckets[key] = HostBucket(state: .closed, consecutiveFailures: 0, openedAt: nil, lastUpdatedAt: now)
            return
        }
        bucket.halfOpenSuccesses += 1
        bucket.halfOpenProbeInFlight = false
        bucket.lastUpdatedAt = now
        if bucket.halfOpenSuccesses >= policy.halfOpenSuccessThreshold {
            buckets[key] = HostBucket(state: .closed, consecutiveFailures: 0, openedAt: nil, lastUpdatedAt: now)
        } else {
            buckets[key] = bucket
        }
    }

    public func recordFailure(for host: String, statusCode: Int?) {
        let key = host.lowercased()
        let now = ContinuousClock.now
        defer { pruneStaleClosedBuckets(now: now) }
        if let statusCode, !policy.failureStatusCodes.contains(statusCode) {
            releaseProbe(for: host)
            return
        }
        var bucket = buckets[key] ?? HostBucket()
        bucket.consecutiveFailures += 1
        bucket.halfOpenProbeInFlight = false
        bucket.halfOpenSuccesses = 0
        bucket.lastUpdatedAt = now
        if bucket.state == .halfOpen || bucket.consecutiveFailures >= policy.failureThreshold {
            bucket.state = .open
            bucket.openedAt = now
        }
        buckets[key] = bucket
    }

    public func releaseProbe(for host: String) {
        let key = host.lowercased()
        guard var bucket = buckets[key], bucket.state == .halfOpen else { return }
        bucket.halfOpenProbeInFlight = false
        bucket.lastUpdatedAt = .now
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

/// Actor throttling outbound requests per host cleanly using strict FIFO slot handoff
/// while respecting Task cancellation.
public actor BlazeRateLimiter: BlazeRateLimiting {
    private struct WindowSlot {
        let id: UUID
        let instant: ContinuousClock.Instant
    }

    private struct HostState {
        var activeCount: Int = 0
        var waiters: [CoalescedWaiter<Void>] = []
        var recentSlots: [WindowSlot] = []
    }

    public let policy: BlazeRateLimiterPolicy
    private var states: [String: HostState] = [:]

    public init(policy: BlazeRateLimiterPolicy) {
        self.policy = policy
    }

    public func acquire(host: String) async throws {
        _ = try await acquireForDispatch(host: host)
    }

    internal func acquireForDispatch(host: String) async throws -> UUID {
        let key = host.lowercased()
        try Task.checkCancellation()
        let permitID = UUID()

        // 1. Deterministic FIFO sliding-window quota gate BEFORE occupying a concurrency slot
        // so sleeping waiters never block concurrency slots or suffer thundering-herd starvation.
        if let rawLimit = policy.maxRequestsPerWindow {
            let maxPerWindow = max(1, rawLimit)
            let now = ContinuousClock.now
            let cutoff = now - .seconds(policy.windowDuration)

            var state = states[key] ?? HostState()
            state.recentSlots.removeAll { $0.instant < cutoff }
            state.recentSlots.sort { $0.instant < $1.instant }

            let scheduledInstant: ContinuousClock.Instant
            if state.recentSlots.count < maxPerWindow {
                scheduledInstant = now
            } else {
                let referenceIndex = state.recentSlots.count - maxPerWindow
                let candidate = state.recentSlots[referenceIndex].instant + .seconds(policy.windowDuration)
                let tailInstant = state.recentSlots.last?.instant ?? now
                scheduledInstant = max(now, max(candidate, tailInstant))
            }
            state.recentSlots.append(WindowSlot(id: permitID, instant: scheduledInstant))
            states[key] = state

            do {
                if scheduledInstant > now {
                    try await Task.sleep(for: scheduledInstant - now)
                }
                try Task.checkCancellation()

                try await acquireConcurrencySlot(host: key)
            } catch {
                removeWindowSlot(host: key, id: permitID)
                throw BlazeError.classify(error)
            }
            return permitID
        }

        try await acquireConcurrencySlot(host: key)
        return permitID
    }

    private func acquireConcurrencySlot(host key: String) async throws {
        // 2. Concurrency gate with strict FIFO direct slot handoff (no newly arriving barging)
        if let maxConcurrent = policy.maxConcurrentRequestsPerHost {
            try Task.checkCancellation()
            var state = states[key] ?? HostState()
            if state.activeCount < maxConcurrent && state.waiters.isEmpty {
                state.activeCount += 1
                states[key] = state
            } else {
                let waiter = CoalescedWaiter<Void>()
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        waiter.attachOrCancel(continuation) {
                            var current = states[key] ?? HostState()
                            current.waiters.append(waiter)
                            states[key] = current
                        }
                    }
                } onCancel: {
                    waiter.resume(with: .failure(CancellationError()))
                    Task { await self.removeWaiter(host: key, id: waiter.id) }
                }
                do {
                    try Task.checkCancellation()
                } catch {
                    release(host: key)
                    throw error
                }
            }
        } else {
            try Task.checkCancellation()
            var state = states[key] ?? HostState()
            state.activeCount += 1
            states[key] = state
        }
    }

    public func release(host: String) {
        releaseConcurrencySlot(host: host.lowercased())
    }

    internal func releaseUnsent(host: String, permitID: UUID) {
        let key = host.lowercased()
        removeWindowSlot(host: key, id: permitID)
        releaseConcurrencySlot(host: key)
    }

    private func releaseConcurrencySlot(host key: String) {
        guard var state = states[key] else { return }

        // Direct FIFO slot handoff: keep `activeCount` assigned to the resumed waiter.
        while !state.waiters.isEmpty {
            let next = state.waiters.removeFirst()
            if next.resume(with: .success(())) {
                states[key] = state
                return
            }
        }

        state.activeCount = max(0, state.activeCount - 1)
        let cutoff = ContinuousClock.now - .seconds(policy.windowDuration)
        state.recentSlots.removeAll { $0.instant < cutoff }
        if state.activeCount == 0 && state.waiters.isEmpty && state.recentSlots.isEmpty {
            states.removeValue(forKey: key)
        } else {
            states[key] = state
        }
    }

    private func removeWaiter(host: String, id: UUID) {
        guard var state = states[host] else { return }
        state.waiters.removeAll { $0.id == id }
        let cutoff = ContinuousClock.now - .seconds(policy.windowDuration)
        state.recentSlots.removeAll { $0.instant < cutoff }
        if state.activeCount == 0 && state.waiters.isEmpty && state.recentSlots.isEmpty {
            states.removeValue(forKey: host)
        } else {
            states[host] = state
        }
    }

    private func removeWindowSlot(host: String, id: UUID) {
        guard var state = states[host] else { return }
        state.recentSlots.removeAll { $0.id == id }
        if state.activeCount == 0 && state.waiters.isEmpty && state.recentSlots.isEmpty {
            states.removeValue(forKey: host)
        } else {
            states[host] = state
        }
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

/// Single process-wide `NWPathMonitor` shared across `BlazeConnectivityMonitor`, `BlazeConnectivityWaiter`,
/// `BlazeUserAgentProvider`, `BlazeWebSocketClient`, and `BlazeMediaPrefetchManager`.
internal final class BlazeSharedPathMonitor: @unchecked Sendable {
    static let shared = BlazeSharedPathMonitor()

    private let queue = DispatchQueue(label: "com.blaze.shared.nwpath", qos: .utility)
    private let lock = BlazeLock<(
        started: Bool,
        hasObservedPath: Bool,
        status: BlazeConnectivityStatus,
        listeners: [UUID: @Sendable (BlazeConnectivityStatus) -> Void]
    )>((false, false, .unknown, [:]))
    private var monitor: NWPathMonitor?

    private init() {}

    var currentStatus: BlazeConnectivityStatus {
        ensureStarted()
        return lock.value.status
    }

    var isDefinitelyOffline: Bool {
        ensureStarted()
        return lock.withLock { $0.hasObservedPath && !$0.status.isConnected }
    }

    func ensureStarted() {
        let shouldStart = lock.withLock { state -> Bool in
            guard !state.started else { return false }
            state.started = true
            return true
        }
        guard shouldStart else { return }

        let nwMonitor = NWPathMonitor()
        nwMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let next = BlazeConnectivityStatus(path: path)
            let listeners = self.lock.withLock { state -> [@Sendable (BlazeConnectivityStatus) -> Void] in
                state.hasObservedPath = true
                state.status = next
                return Array(state.listeners.values)
            }
            for listener in listeners {
                listener(next)
            }
        }
        lock.withLock { _ in
            self.monitor = nwMonitor
        }
        nwMonitor.start(queue: queue)
    }

    func addListener(
        deliverCurrent: Bool = true,
        _ listener: @escaping @Sendable (BlazeConnectivityStatus) -> Void
    ) -> UUID {
        ensureStarted()
        let id = UUID()
        let current = lock.withLock { state -> BlazeConnectivityStatus in
            state.listeners[id] = listener
            return state.status
        }
        if deliverCurrent {
            listener(current)
        }
        return id
    }

    func removeListener(id: UUID) {
        lock.withLock { state in
            _ = state.listeners.removeValue(forKey: id)
        }
    }
}

/// Public observable connectivity monitor streaming live `NWPathMonitor` transitions.
public final class BlazeConnectivityMonitor: @unchecked Sendable {
    private enum LifecycleState: Sendable {
        case idle
        case running
        case stopped
    }

    private struct MonitorState {
        var lifecycle: LifecycleState = .idle
        var status: BlazeConnectivityStatus = .unknown
        var listenerID: UUID?
        var continuations: [UUID: AsyncStream<BlazeConnectivityStatus>.Continuation] = [:]
    }

    private let stateLock = BlazeLock(MonitorState())

    public init(startImmediately: Bool = true) {
        if startImmediately {
            start()
        }
    }

    deinit {
        stop()
    }

    public var currentStatus: BlazeConnectivityStatus {
        stateLock.withLock { $0.status }
    }

    public func start() {
        let shouldStart = stateLock.withLock { state -> Bool in
            guard state.lifecycle == .idle else { return false }
            state.lifecycle = .running
            return true
        }
        guard shouldStart else { return }

        let token = BlazeSharedPathMonitor.shared.addListener(deliverCurrent: true) { [weak self] status in
            self?.applyStatus(status)
        }
        let stillRunning = stateLock.withLock { state -> Bool in
            guard state.lifecycle == .running else { return false }
            state.listenerID = token
            return true
        }
        if !stillRunning {
            BlazeSharedPathMonitor.shared.removeListener(id: token)
        }
    }

    internal func applyStatus(_ next: BlazeConnectivityStatus) {
        let continuations = stateLock.withLock { state -> [AsyncStream<BlazeConnectivityStatus>.Continuation] in
            guard state.lifecycle != .stopped, state.status != next else { return [] }
            state.status = next
            return Array(state.continuations.values)
        }
        for continuation in continuations {
            continuation.yield(next)
        }
    }

    public func stop() {
        let (listenerToRemove, active) = stateLock.withLock { state -> (UUID?, [AsyncStream<BlazeConnectivityStatus>.Continuation]) in
            guard state.lifecycle != .stopped else { return (nil, []) }
            state.lifecycle = .stopped
            let id = state.listenerID
            state.listenerID = nil
            let copy = Array(state.continuations.values)
            state.continuations.removeAll()
            return (id, copy)
        }
        if let listenerToRemove {
            BlazeSharedPathMonitor.shared.removeListener(id: listenerToRemove)
        }
        for continuation in active {
            continuation.finish()
        }
    }

    /// Streams current and future `BlazeConnectivityStatus` updates.
    public func updates() -> AsyncStream<BlazeConnectivityStatus> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(16)) { continuation in
            let decision = self.stateLock.withLock { state -> (status: BlazeConnectivityStatus, isStopped: Bool) in
                if state.lifecycle == .stopped {
                    return (state.status, true)
                }
                state.continuations[id] = continuation
                return (state.status, false)
            }
            continuation.yield(decision.status)
            if decision.isStopped {
                continuation.finish()
                return
            }
            continuation.onTermination = { [weak self] _ in
                self?.stateLock.withLock { _ = $0.continuations.removeValue(forKey: id) }
            }
        }
    }
}
