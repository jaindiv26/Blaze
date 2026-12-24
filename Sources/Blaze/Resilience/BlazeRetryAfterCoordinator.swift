import Foundation

/// Opt-in, origin-scoped HTTP 429 cooldown shared by subsequent requests.
/// Inject one instance into each BlazeClient that should share server throttling.
/// Does not enable retries, change retry budgets, or cancel requests already in flight.
public actor BlazeRetryAfterCoordinator {
    private struct Origin: Hashable {
        let scheme: String
        let host: String
        let port: Int

        init?(_ url: URL?) {
            guard let url, let scheme = url.scheme?.lowercased(),
                  ["http", "https"].contains(scheme), var host = url.host?.lowercased() else { return nil }
            while host.hasSuffix(".") { host.removeLast() }
            guard !host.isEmpty else { return nil }
            self.scheme = scheme
            self.host = host
            port = url.port ?? (scheme == "https" ? 443 : 80)
        }
    }

    private var deadlines: [Origin: TimeInterval] = [:]

    public init() {}

    /// Records a Retry-After value from an HTTP 429. Invalid values are ignored;
    /// concurrent responses can extend a deadline but cannot shorten it.
    public func record(_ retryAfter: String?, for url: URL?, now: Date = Date()) {
        guard let retryAfter,
              let seconds = BlazeExponentialBackoffPolicy.parseRetryAfter(retryAfter, relativeTo: now),
              seconds.isFinite, seconds > 0, let origin = Origin(url) else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        deadlines = deadlines.filter { $0.value > uptime }
        let deadline = seconds > Double.greatestFiniteMagnitude - uptime
            ? Double.greatestFiniteMagnitude : uptime + seconds
        deadlines[origin] = max(deadlines[origin] ?? 0, deadline)
    }

    internal func hasPendingCooldown(for url: URL?) -> Bool {
        guard let origin = Origin(url), let deadline = deadlines[origin] else { return false }
        return deadline > ProcessInfo.processInfo.systemUptime
    }

    /// Waits using a monotonic clock, rechecking extensions after each cancellable sleep.
    public func wait(for url: URL?) async throws {
        guard let origin = Origin(url) else { return }
        while true {
            try Task.checkCancellation()
            guard let deadline = deadlines[origin] else { return }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else {
                deadlines.removeValue(forKey: origin)
                return
            }
            // Bound conversions and retain cancellation responsiveness for very large headers.
            try await Task.sleep(nanoseconds: max(1, UInt64(min(60, remaining) * 1_000_000_000)))
        }
    }
}
