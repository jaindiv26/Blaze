import Foundation

/// Races an async operation against an optional `ContinuousClock.Instant` deadline using Swift Concurrency's
/// cooperative executor (`ContinuousClock` + `tolerance: .zero`) so short deadlines aren't delayed by Dispatch timer leeway.
internal enum BlazeDeadlineExecutor {
    static func run<T: Sendable>(
        deadline: ContinuousClock.Instant?,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        guard let deadline else {
            return try await operation()
        }
        guard ContinuousClock.now < deadline else {
            throw BlazeError.networkFailure(URLError(.timedOut))
        }

        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(until: deadline, tolerance: .zero, clock: .continuous)
                throw BlazeError.networkFailure(URLError(.timedOut))
            }
            defer { group.cancelAll() }
            guard let winner = try await group.next() else {
                throw CancellationError()
            }
            return winner
        }
    }

    static func sleep(duration: TimeInterval, deadline: ContinuousClock.Instant?) async throws {
        guard duration > 0 else { return }
        if let deadline {
            let target = ContinuousClock.now + .seconds(duration)
            if target >= deadline {
                throw BlazeError.networkFailure(URLError(.timedOut))
            }
            try await Task.sleep(until: target, tolerance: .zero, clock: .continuous)
        } else {
            try await Task.sleep(for: .seconds(duration))
        }
    }
}
