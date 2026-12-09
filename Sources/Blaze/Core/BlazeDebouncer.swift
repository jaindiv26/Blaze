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

/// Coalesces identical concurrent operations so multiple simultaneous callers share one network round-trip,
/// while ensuring each individual caller respects its own `Task` cancellation immediately.
internal actor BlazeInFlightCoalescer {
    private final class Slot<T: Sendable>: @unchecked Sendable {
        let id = UUID()
        var waiters: [UUID: CoalescedWaiter<T>] = [:]
        var task: Task<Void, Never>?
    }

    private var inFlight: [String: AnyObject] = [:]

    func run<T: Sendable>(
        key: String,
        priority: TaskPriority = .utility,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()

        let slot: Slot<T>
        let shouldStartTask: Bool
        if let existing = inFlight[key] as? Slot<T> {
            slot = existing
            shouldStartTask = false
        } else {
            slot = Slot<T>()
            inFlight[key] = slot
            shouldStartTask = true
        }

        let waiter = CoalescedWaiter<T>()
        slot.waiters[waiter.id] = waiter

        if shouldStartTask {
            let slotID = slot.id
            slot.task = Task.detached(priority: priority) { [weak self] in
                do {
                    let resultValue = try await operation()
                    await self?.complete(key: key, slotID: slotID, result: .success(resultValue), as: T.self)
                } catch {
                    await self?.complete(key: key, slotID: slotID, result: .failure(error), as: T.self)
                }
            }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiter.attachOrCancel(continuation)
            }
        } onCancel: {
            waiter.resume(with: .failure(CancellationError()))
            Task { await self.cancelWaiter(key: key, slotID: slot.id, waiterID: waiter.id, as: T.self) }
        }
    }

    private func complete<T: Sendable>(
        key: String,
        slotID: UUID,
        result: Result<T, Error>,
        as _: T.Type
    ) {
        guard let slot = inFlight[key] as? Slot<T>, slot.id == slotID else { return }
        inFlight.removeValue(forKey: key)
        let waiters = Array(slot.waiters.values)
        slot.waiters.removeAll()
        for waiter in waiters {
            waiter.resume(with: result)
        }
    }

    private func cancelWaiter<T: Sendable>(
        key: String,
        slotID: UUID,
        waiterID: UUID,
        as _: T.Type
    ) {
        guard let slot = inFlight[key] as? Slot<T>, slot.id == slotID else { return }
        slot.waiters.removeValue(forKey: waiterID)
        if slot.waiters.isEmpty {
            inFlight.removeValue(forKey: key)
            slot.task?.cancel()
        }
    }
}

/// Ensures concurrent `401` failures coalesce into a single credential refresh call
/// and prevents stale in-flight `401` responses from triggering duplicate refreshes.
internal actor BlazeAuthRefreshCoordinator {
    private var refreshTask: Task<Void, Error>?
    private var generation: UInt64 = 0

    var currentGeneration: UInt64 {
        generation
    }

    func refreshIfNeeded(
        using handler: any BlazeAuthRefreshHandler,
        seenGeneration: UInt64? = nil
    ) async throws {
        if let seenGeneration, seenGeneration != generation {
            return
        }
        if let existing = refreshTask {
            return try await existing.value
        }
        let task = Task<Void, Error> {
            try await handler.refreshCredentials()
        }
        refreshTask = task
        do {
            try await task.value
            generation &+= 1
            refreshTask = nil
        } catch {
            refreshTask = nil
            throw error
        }
    }
}
