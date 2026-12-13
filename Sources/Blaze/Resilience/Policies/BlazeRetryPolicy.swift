import Foundation
import Network

/// Jitter distribution strategy applied to exponential backoff retry intervals.
public enum BlazeJitterStrategy: String, Sendable, Equatable, CaseIterable {
    /// Symmetric jitter around the computed backoff delay: `delay * (1 + u * jitterFactor)` (`u ∈ [-1, 1]`).
    case symmetric
    /// Full jitter uniformly distributed across `[0, delay]`.
    case full
    /// Equal jitter uniformly distributed across `[delay / 2, delay]`.
    case equal
    /// Deterministic backoff without randomization.
    case none
}

/// Exponential backoff configuration for retrying backend HTTP status code failures.
public struct BlazeExponentialBackoffPolicy: Sendable, Equatable {
    /// HTTP status codes considered retryable backend failures.
    public var retryableStatusCodes: Set<Int>
    /// Maximum number of retries after the initial attempt.
    public var maxRetries: Int
    /// Base delay (in seconds) for attempt `0` (`baseDelay * multiplier^attempt`).
    public var baseDelay: TimeInterval
    /// Exponential factor applied per retry attempt.
    public var multiplier: Double
    /// Upper cap on computed backoff delay (in seconds).
    public var maxDelay: TimeInterval
    /// Deterministic/random jitter fraction (`0.0` = no jitter, `0.2` = ±20% jitter) for `.symmetric` strategy.
    public var jitterFactor: Double
    /// Jitter distribution strategy (defaults to `.symmetric`).
    public var jitterStrategy: BlazeJitterStrategy
    /// Whether to honor server `Retry-After` response header (seconds or RFC 9110 HTTP-date).
    public var honorRetryAfterHeader: Bool
    /// Optional upper cap specifically for `Retry-After` headers (`nil` uses `maxDelay`).
    public var maxRetryAfterDelay: TimeInterval?

    private static let cachedDateFormattersLock: BlazeLock<[DateFormatter]> = {
        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy"
        ]
        let formatters = formats.map { format -> DateFormatter in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            return formatter
        }
        return BlazeLock(formatters)
    }()

    public init(
        retryableStatusCodes: Set<Int> = [408, 425, 429, 500, 502, 503, 504, 507, 509, 599],
        maxRetries: Int = 3,
        baseDelay: TimeInterval = 0.5,
        multiplier: Double = 2.0,
        maxDelay: TimeInterval = 16.0,
        jitterFactor: Double = 0.15,
        jitterStrategy: BlazeJitterStrategy = .symmetric,
        honorRetryAfterHeader: Bool = true,
        maxRetryAfterDelay: TimeInterval? = nil
    ) {
        self.retryableStatusCodes = retryableStatusCodes
        self.maxRetries = max(0, maxRetries)
        self.baseDelay = max(0, baseDelay)
        self.multiplier = max(1.0, multiplier)
        self.maxDelay = max(baseDelay, maxDelay)
        self.jitterFactor = min(max(0, jitterFactor), 1.0)
        self.jitterStrategy = jitterStrategy
        self.honorRetryAfterHeader = honorRetryAfterHeader
        self.maxRetryAfterDelay = maxRetryAfterDelay.map { max(0, $0) }
    }

    public static let `default` = BlazeExponentialBackoffPolicy()

    /// Computes wait duration in seconds before performing `attemptIndex` (0-based for first retry).
    /// Supports both integer/decimal seconds and RFC 9110 HTTP-date `Retry-After` values.
    public func delay(
        forRetryAttempt attemptIndex: Int,
        retryAfterHeader: String? = nil,
        referenceDate: Date = Date(),
        randomUnit: Double = Double.random(in: -1.0...1.0)
    ) -> TimeInterval {
        if honorRetryAfterHeader,
           let retryAfterHeader,
           let parsedDelay = Self.parseRetryAfter(retryAfterHeader, relativeTo: referenceDate),
           parsedDelay > 0 {
            return min(parsedDelay, maxRetryAfterDelay ?? maxDelay)
        }

        let exponential = min(baseDelay * pow(multiplier, Double(max(0, attemptIndex))), maxDelay)
        let jittered: TimeInterval
        switch jitterStrategy {
        case .symmetric:
            jittered = exponential * (1.0 + randomUnit * jitterFactor)
        case .full:
            let unit = min(max(0, (randomUnit + 1.0) * 0.5), 1.0)
            jittered = exponential * unit
        case .equal:
            let unit = min(max(0, (randomUnit + 1.0) * 0.5), 1.0)
            jittered = exponential * (0.5 + 0.5 * unit)
        case .none:
            jittered = exponential
        }
        return max(0, min(jittered, maxDelay))
    }

    public func shouldRetry(statusCode: Int, currentAttempt: Int) -> Bool {
        currentAttempt < maxRetries && retryableStatusCodes.contains(statusCode)
    }

    /// Parses RFC 9110 `Retry-After` (delta-seconds or IMF-fixdate / RFC 1123 / asctime HTTP-date).
    public static func parseRetryAfter(_ headerValue: String, relativeTo now: Date = Date()) -> TimeInterval? {
        let trimmed = headerValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let seconds = Double(trimmed) {
            return max(0, seconds)
        }

        return cachedDateFormattersLock.withLock { formatters in
            for formatter in formatters {
                if let date = formatter.date(from: trimmed) {
                    return max(0, date.timeIntervalSince(now))
                }
            }
            return nil
        }
    }
}

/// Auto-retry policy for transient network transport errors (`URLError`),
/// with optional `NWPathMonitor`-backed offline wait before retrying `.notConnectedToInternet`.
public struct BlazeNetworkRetryPolicy: Sendable, Equatable {
    public var retryableErrorCodes: Set<URLError.Code>
    public var maxRetries: Int
    public var delay: TimeInterval
    /// When `true`, `.notConnectedToInternet` waits for `NWPathMonitor` to report `.satisfied`
    /// (up to `connectivityWaitTimeout`) before retrying.
    public var waitForConnectivityBeforeRetry: Bool
    public var connectivityWaitTimeout: TimeInterval

    public init(
        retryableErrorCodes: Set<URLError.Code> = [
            .timedOut,
            .networkConnectionLost,
            .notConnectedToInternet,
            .cannotConnectToHost,
            .cannotFindHost,
            .dnsLookupFailed,
            .resourceUnavailable,
            .internationalRoamingOff
        ],
        maxRetries: Int = 2,
        delay: TimeInterval = 0.35,
        waitForConnectivityBeforeRetry: Bool = true,
        connectivityWaitTimeout: TimeInterval = 10.0
    ) {
        self.retryableErrorCodes = retryableErrorCodes
        self.maxRetries = max(0, maxRetries)
        self.delay = max(0, delay)
        self.waitForConnectivityBeforeRetry = waitForConnectivityBeforeRetry
        self.connectivityWaitTimeout = max(0, connectivityWaitTimeout)
    }

    public static let `default` = BlazeNetworkRetryPolicy()

    public func shouldRetry(error: URLError, currentAttempt: Int) -> Bool {
        currentAttempt < maxRetries && retryableErrorCodes.contains(error.code)
    }
}

/// Waits asynchronously for `NWPathMonitor` to report `.satisfied` or times out/cancels cleanly.
internal enum BlazeConnectivityWaiter {
    private static let timerQueue = DispatchQueue(label: "com.blaze.connectivity.waiter.timer", qos: .utility)

    static func waitUntilReachable(timeout: TimeInterval, startMonitor: Bool = true) async throws {
        guard timeout > 0 else {
            try Task.checkCancellation()
            return
        }

        let stateLock = BlazeLock<(
            resumed: Bool,
            continuation: CheckedContinuation<Void, Error>?,
            timeoutWork: DispatchWorkItem?,
            listenerID: UUID?
        )>((false, nil, nil, nil))

        let finishOnce: @Sendable (Result<Void, Error>) -> Void = { result in
            let (continuation, timeoutWork, listenerID) = stateLock.withLock {
                state -> (CheckedContinuation<Void, Error>?, DispatchWorkItem?, UUID?) in
                if state.resumed { return (nil, nil, nil) }
                state.resumed = true
                let cont = state.continuation
                let work = state.timeoutWork
                let token = state.listenerID
                state.continuation = nil
                state.timeoutWork = nil
                state.listenerID = nil
                return (cont, work, token)
            }
            timeoutWork?.cancel()
            if let listenerID {
                BlazeSharedPathMonitor.shared.removeListener(id: listenerID)
            }
            continuation?.resume(with: result)
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let workItem = DispatchWorkItem {
                    finishOnce(.success(()))
                }
                let shouldResumeCancelled = stateLock.withLock { state -> Bool in
                    if state.resumed {
                        return true
                    }
                    state.continuation = continuation
                    state.timeoutWork = workItem
                    return false
                }
                if shouldResumeCancelled {
                    workItem.cancel()
                    continuation.resume(throwing: CancellationError())
                    return
                }

                if startMonitor {
                    let token = BlazeSharedPathMonitor.shared.addListener(deliverCurrent: true) { status in
                        if status.isConnected {
                            finishOnce(.success(()))
                        }
                    }
                    let keep = stateLock.withLock { state -> Bool in
                        guard !state.resumed else { return false }
                        state.listenerID = token
                        return true
                    }
                    if !keep {
                        BlazeSharedPathMonitor.shared.removeListener(id: token)
                    }
                }

                timerQueue.asyncAfter(deadline: .now() + timeout, execute: workItem)
            }
        } onCancel: {
            finishOnce(.failure(CancellationError()))
        }
    }
}
