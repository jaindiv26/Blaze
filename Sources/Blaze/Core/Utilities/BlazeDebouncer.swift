import Foundation

/// Lock-protected cancellation token bridging synchronous registration with async `Task` handles.
internal final class BlazeCancelToken: @unchecked Sendable {
    private let lock = BlazeLock<(cancelled: Bool, handler: (@Sendable () -> Void)?)>((false, nil))

    func cancel() {
        let handler = lock.withLock { state -> (@Sendable () -> Void)? in
            if state.cancelled { return nil }
            state.cancelled = true
            let pending = state.handler
            state.handler = nil
            return pending
        }
        handler?()
    }

    func attach(_ handler: @escaping @Sendable () -> Void) {
        let alreadyCancelled = lock.withLock { state -> Bool in
            if state.cancelled { return true }
            state.handler = handler
            return false
        }
        if alreadyCancelled {
            handler()
        }
    }

    var isCancelled: Bool {
        lock.value.cancelled
    }
}

/// Thread-safe synchronous registry tracking active request tasks by `requestID` and optional `cancellationKey`
/// for explicit individual, group-key, or global cancellation without actor-hop races.
internal final class BlazeRequestRegistry: @unchecked Sendable {
    private struct Entry {
        let key: String?
        let cancel: @Sendable () -> Void
    }

    private let entriesLock = BlazeLock<[UUID: Entry]>([:])

    func register(id: UUID, key: String?, cancel: @escaping @Sendable () -> Void) {
        entriesLock.withLock { $0[id] = Entry(key: key, cancel: cancel) }
    }

    func unregister(id: UUID) {
        _ = entriesLock.withLock { $0.removeValue(forKey: id) }
    }

    @discardableResult
    func cancel(id: UUID) -> Bool {
        let entry = entriesLock.withLock { $0.removeValue(forKey: id) }
        guard let entry else { return false }
        entry.cancel()
        return true
    }

    @discardableResult
    func cancel(key: String) -> Int {
        let removed: [Entry] = entriesLock.withLock { entries in
            let matchingIDs = entries.compactMap { $0.value.key == key ? $0.key : nil }
            return matchingIDs.compactMap { entries.removeValue(forKey: $0) }
        }
        for entry in removed {
            entry.cancel()
        }
        return removed.count
    }

    @discardableResult
    func cancelAll() -> Int {
        let removed = entriesLock.withLock { entries -> [Entry] in
            let values = Array(entries.values)
            entries.removeAll()
            return values
        }
        for entry in removed {
            entry.cancel()
        }
        return removed.count
    }

    var activeCount: Int {
        entriesLock.value.count
    }
}

/// Actor-backed debouncer ensuring rapid bursts of API requests for the same key
/// collapse into a single execution after the configured quiet period.
public actor BlazeDebouncer {
    private var pendingByKey: [String: PendingSlot] = [:]

    private struct PendingSlot {
        let token: UUID
        let cancelSleep: @Sendable () -> Void
        var cancelExecution: (@Sendable () -> Void)?
    }

    public init() {}

    /// Cancels any previously scheduled sleep (and optionally any superseded in-flight execution)
    /// for `key`, sleeps for `duration`, and executes `operation` only if still the latest caller.
    /// Superseded callers receive `BlazeError.cancelled`.
    public func debounce<T: Sendable>(
        key: String,
        duration: Duration,
        cancelInFlight: Bool = true,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let token = UUID()

        if let existing = pendingByKey[key] {
            existing.cancelSleep()
            if cancelInFlight {
                existing.cancelExecution?()
            }
        }

        let sleepTask = Task<Void, Error> {
            if duration > .zero {
                try await Task.sleep(for: duration)
            }
            try Task.checkCancellation()
        }

        pendingByKey[key] = PendingSlot(
            token: token,
            cancelSleep: { sleepTask.cancel() },
            cancelExecution: nil
        )

        do {
            try await withTaskCancellationHandler {
                try await sleepTask.value
            } onCancel: {
                sleepTask.cancel()
            }
        } catch {
            if pendingByKey[key]?.token == token {
                pendingByKey.removeValue(forKey: key)
            }
            throw BlazeError.cancelled
        }

        guard pendingByKey[key]?.token == token else {
            throw BlazeError.cancelled
        }

        let executionTask = Task<T, Error> {
            try await operation()
        }
        pendingByKey[key]?.cancelExecution = { executionTask.cancel() }

        defer {
            cleanupIfMatching(key: key, token: token)
        }

        return try await withTaskCancellationHandler {
            do {
                return try await executionTask.value
            } catch {
                throw BlazeError.classify(error)
            }
        } onCancel: {
            executionTask.cancel()
        }
    }

    /// Cancels any pending or in-flight debounced request for `key`.
    public func cancel(key: String) {
        if let slot = pendingByKey.removeValue(forKey: key) {
            slot.cancelSleep()
            slot.cancelExecution?()
        }
    }

    /// Cancels all pending or in-flight debounced requests.
    public func cancelAll() {
        let all = pendingByKey
        pendingByKey.removeAll()
        for slot in all.values {
            slot.cancelSleep()
            slot.cancelExecution?()
        }
    }

    private func cleanupIfMatching(key: String, token: UUID) {
        if pendingByKey[key]?.token == token {
            pendingByKey.removeValue(forKey: key)
        }
    }
}

/// Lock-protected single-shot continuation wrapper used by coalescers to guarantee
/// immediate caller cancellation without leaking or double-resuming continuations.
internal final class CoalescedWaiter<Value: Sendable>: @unchecked Sendable {
    let id = UUID()
    private let lock = BlazeLock<(resumed: Bool, continuation: CheckedContinuation<Value, Error>?)>((false, nil))

    func attach(_ continuation: CheckedContinuation<Value, Error>) -> Bool {
        lock.withLock { state in
            if state.resumed {
                return false
            }
            state.continuation = continuation
            return true
        }
    }

    func attachOrCancel(
        _ continuation: CheckedContinuation<Value, Error>,
        onAttached: () -> Void = {}
    ) {
        if !attach(continuation) {
            continuation.resume(throwing: CancellationError())
            return
        }
        onAttached()
    }

    @discardableResult
    func resume(with result: Result<Value, Error>) -> Bool {
        let continuation = lock.withLock { state -> CheckedContinuation<Value, Error>? in
            if state.resumed { return nil }
            state.resumed = true
            let cont = state.continuation
            state.continuation = nil
            return cont
        }
        guard let continuation else { return false }
        continuation.resume(with: result)
        return true
    }
}

/// Coalesces identical concurrent operations so multiple simultaneous callers share one network round-trip
/// (type-keyed so distinct `T` models with the same string key never collide), forwarding progress updates
/// to every active waiter while honoring individual `Task` cancellation immediately.
internal actor BlazeInFlightCoalescer {
    private struct SlotKey: Hashable, Sendable {
        let key: String
        let typeID: ObjectIdentifier
    }

    private final class Slot<T: Sendable>: @unchecked Sendable {
        let id = UUID()
        var waiters: [UUID: CoalescedWaiter<T>] = [:]
        let progressHandlers = BlazeLock<[UUID: @Sendable (BlazeTransferProgress) -> Void]>([:])
        var task: Task<Void, Never>?
    }

    private var inFlight: [SlotKey: AnyObject] = [:]

    func run<T: Sendable>(
        key: String,
        priority: TaskPriority = .utility,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await run(key: key, priority: priority, onProgress: nil) { _ in
            try await operation()
        }
    }

    private nonisolated static func spawnTask(
        priority: TaskPriority,
        operation: @escaping @Sendable () async -> Void
    ) -> Task<Void, Never> {
        Task(priority: priority) {
            await operation()
        }
    }

    func run<T: Sendable>(
        key: String,
        priority: TaskPriority = .utility,
        onProgress: (@Sendable (BlazeTransferProgress) -> Void)?,
        operation: @escaping @Sendable (@escaping @Sendable (BlazeTransferProgress) -> Void) async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()

        let slotKey = SlotKey(key: key, typeID: ObjectIdentifier(T.self))
        let slot: Slot<T>
        let shouldStartTask: Bool
        if let existing = inFlight[slotKey] as? Slot<T> {
            slot = existing
            shouldStartTask = false
        } else {
            slot = Slot<T>()
            inFlight[slotKey] = slot
            shouldStartTask = true
        }

        let waiter = CoalescedWaiter<T>()
        slot.waiters[waiter.id] = waiter
        if let onProgress {
            slot.progressHandlers.withLock { $0[waiter.id] = onProgress }
        }

        if shouldStartTask {
            let slotID = slot.id
            let fanoutProgress: @Sendable (BlazeTransferProgress) -> Void = { progress in
                let handlers = Array(slot.progressHandlers.value.values)
                for handler in handlers {
                    handler(progress)
                }
            }
            slot.task = Self.spawnTask(priority: priority) { [weak self] in
                do {
                    let resultValue = try await operation(fanoutProgress)
                    await self?.complete(slotKey: slotKey, slotID: slotID, result: .success(resultValue), as: T.self)
                } catch {
                    await self?.complete(slotKey: slotKey, slotID: slotID, result: .failure(error), as: T.self)
                }
            }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiter.attachOrCancel(continuation)
            }
        } onCancel: {
            waiter.resume(with: .failure(CancellationError()))
            Task { await self.cancelWaiter(slotKey: slotKey, slotID: slot.id, waiterID: waiter.id, as: T.self) }
        }
    }

    private func complete<T: Sendable>(
        slotKey: SlotKey,
        slotID: UUID,
        result: Result<T, Error>,
        as _: T.Type
    ) {
        guard let slot = inFlight[slotKey] as? Slot<T>, slot.id == slotID else { return }
        inFlight.removeValue(forKey: slotKey)
        let waiters = Array(slot.waiters.values)
        slot.waiters.removeAll()
        slot.progressHandlers.withLock { $0.removeAll() }
        for waiter in waiters {
            waiter.resume(with: result)
        }
    }

    private func cancelWaiter<T: Sendable>(
        slotKey: SlotKey,
        slotID: UUID,
        waiterID: UUID,
        as _: T.Type
    ) {
        guard let slot = inFlight[slotKey] as? Slot<T>, slot.id == slotID else { return }
        slot.waiters.removeValue(forKey: waiterID)
        slot.progressHandlers.withLock { _ = $0.removeValue(forKey: waiterID) }
        if slot.waiters.isEmpty {
            inFlight.removeValue(forKey: slotKey)
            slot.task?.cancel()
        }
    }
}

/// Ensures concurrent `401` failures (even shared across `BlazeClient`, `BlazeCDNClient`, and `BlazeWebSocketClient`)
/// coalesce into a single credential refresh call, support cooperative per-waiter cancellation,
/// and prevent stale in-flight `401` responses from triggering duplicate refreshes.
public actor BlazeAuthRefreshCoordinator {
    private final class RefreshSlot: @unchecked Sendable {
        let id = UUID()
        var waiters: [UUID: CoalescedWaiter<Void>] = [:]
        var task: Task<Void, Never>?
    }

    private var activeSlot: RefreshSlot?
    private var generation: UInt64 = 0
    private var recentRefreshTimestamps: [ContinuousClock.Instant] = []

    public init() {}

    public var currentGeneration: UInt64 {
        generation
    }

    @discardableResult
    public func refreshProactivelyIfNeeded(using handler: any BlazeAuthRefreshHandler) async throws -> Bool {
        guard handler.needsProactiveRefresh() else { return false }
        let seen = generation
        try await refreshIfNeeded(using: handler, seenGeneration: seen)
        return true
    }

    public func refreshIfNeeded(
        using handler: any BlazeAuthRefreshHandler,
        seenGeneration: UInt64? = nil
    ) async throws {
        try Task.checkCancellation()
        if let seenGeneration, seenGeneration != generation {
            return
        }

        let slot: RefreshSlot
        let shouldStartTask: Bool
        if let existing = activeSlot {
            slot = existing
            shouldStartTask = false
        } else {
            let window = handler.refreshWindow
            let now = ContinuousClock.now
            if window.interval > 0 {
                let cutoff = now - .seconds(window.interval)
                recentRefreshTimestamps.removeAll { $0 < cutoff }
                if recentRefreshTimestamps.count >= window.maximumAttempts {
                    throw BlazeError.backendFailure(statusCode: 401, headers: BlazeHeaders())
                }
            }
            recentRefreshTimestamps.append(now)
            slot = RefreshSlot()
            activeSlot = slot
            shouldStartTask = true
        }

        let waiter = CoalescedWaiter<Void>()
        slot.waiters[waiter.id] = waiter

        if shouldStartTask {
            let slotID = slot.id
            slot.task = Task.detached(priority: .userInitiated) { [weak self] in
                do {
                    try await handler.refreshCredentials()
                    await self?.completeRefresh(slotID: slotID, result: .success(()))
                } catch {
                    await self?.completeRefresh(slotID: slotID, result: .failure(error))
                }
            }
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiter.attachOrCancel(continuation)
            }
        } onCancel: {
            waiter.resume(with: .failure(CancellationError()))
            Task { await self.cancelWaiter(slotID: slot.id, waiterID: waiter.id) }
        }
    }

    private func completeRefresh(slotID: UUID, result: Result<Void, Error>) {
        guard let slot = activeSlot, slot.id == slotID else { return }
        activeSlot = nil
        if case .success = result {
            generation &+= 1
        }
        let waiters = Array(slot.waiters.values)
        slot.waiters.removeAll()
        for waiter in waiters {
            waiter.resume(with: result)
        }
    }

    private func cancelWaiter(slotID: UUID, waiterID: UUID) {
        guard let slot = activeSlot, slot.id == slotID else { return }
        slot.waiters.removeValue(forKey: waiterID)
        if slot.waiters.isEmpty {
            activeSlot = nil
            slot.task?.cancel()
        }
    }
}
