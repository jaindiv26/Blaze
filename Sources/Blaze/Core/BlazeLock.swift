import Foundation
import os

/// Ultra-lightweight `Sendable` lock wrapper backed by `OSAllocatedUnfairLock` (iOS 17+)
/// eliminating Objective-C `NSLock` heap allocations for hot-path critical sections.
internal final class BlazeLock<State>: @unchecked Sendable {
    private let unfairLock: OSAllocatedUnfairLock<State>

    init(_ initialState: State) {
        self.unfairLock = OSAllocatedUnfairLock(uncheckedState: initialState)
    }

    func withLock<Result>(_ body: (inout State) throws -> Result) rethrows -> Result {
        try unfairLock.withLockUnchecked(body)
    }

    var value: State {
        unfairLock.withLockUnchecked { $0 }
    }

    func setValue(_ newValue: State) {
        unfairLock.withLockUnchecked { $0 = newValue }
    }
}

/// Race-free lock-protected holder for an optional `URLSessionTask` bridging `withTaskCancellationHandler`
/// and `withCheckedThrowingContinuation` creation without losing pre-registration cancellations.
internal final class BlazeTaskHolder<TaskType: URLSessionTask>: @unchecked Sendable {
    private let lock = BlazeLock<(cancelled: Bool, task: TaskType?)>((false, nil))

    func register(_ task: TaskType) {
        let shouldCancel = lock.withLock { state -> Bool in
            state.task = task
            return state.cancelled
        }
        if shouldCancel {
            task.cancel()
        }
    }

    @discardableResult
    func cancel() -> TaskType? {
        let task = lock.withLock { state -> TaskType? in
            state.cancelled = true
            return state.task
        }
        task?.cancel()
        return task
    }

    var currentTask: TaskType? {
        lock.value.task
    }
}
