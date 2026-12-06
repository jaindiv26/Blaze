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
