import Foundation

/// Lightweight iOS 17+ compatible `Sendable` lock wrapper for synchronous critical sections.
internal final class BlazeLock<State>: @unchecked Sendable {
    private var state: State
    private let lock = NSLock()

    init(_ initialState: State) {
        self.state = initialState
    }

    func withLock<Result>(_ body: (inout State) throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try body(&state)
    }

    var value: State {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    func setValue(_ newValue: State) {
        lock.lock()
        defer { lock.unlock() }
        state = newValue
    }
}
