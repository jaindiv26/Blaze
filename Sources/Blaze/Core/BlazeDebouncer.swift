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
            try await sleepTask.value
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

/// Coalesces identical concurrent `GET` requests so multiple simultaneous callers share one network round-trip.
internal actor BlazeInFlightCoalescer {
    private var inFlight: [String: Any] = [:]

    func run<T: Sendable>(
        key: String,
        priority: TaskPriority = .utility,
        operation: @escaping @Sendable () async throws -> BlazeResponse<T>
    ) async throws -> BlazeResponse<T> {
        if let existingTask = inFlight[key] as? Task<BlazeResponse<T>, Error> {
            return try await existingTask.value
        }

        let task = Task.detached(priority: priority) {
            try await operation()
        }
        inFlight[key] = task

        do {
            let result = try await task.value
            inFlight.removeValue(forKey: key)
            return result
        } catch {
            inFlight.removeValue(forKey: key)
            throw error
        }
    }
}

/// Ensures concurrent `401` failures coalesce into a single credential refresh call.
internal actor BlazeAuthRefreshCoordinator {
    private var refreshTask: Task<Void, Error>?

    func refreshIfNeeded(using handler: any BlazeAuthRefreshHandler) async throws {
        if let existing = refreshTask {
            return try await existing.value
        }
        let task = Task<Void, Error> {
            try await handler.refreshCredentials()
        }
        refreshTask = task
        do {
            try await task.value
            refreshTask = nil
        } catch {
            refreshTask = nil
            throw error
        }
    }
}
