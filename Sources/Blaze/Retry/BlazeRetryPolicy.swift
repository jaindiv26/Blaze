import Foundation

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
    /// Deterministic/random jitter fraction (`0.0` = no jitter, `0.2` = ±20% jitter).
    public var jitterFactor: Double
    /// Whether to honor server `Retry-After` response header when present.
    public var honorRetryAfterHeader: Bool

    public init(
        retryableStatusCodes: Set<Int> = [408, 425, 429, 500, 502, 503, 504, 507, 509, 599],
        maxRetries: Int = 3,
        baseDelay: TimeInterval = 0.5,
        multiplier: Double = 2.0,
        maxDelay: TimeInterval = 16.0,
        jitterFactor: Double = 0.15,
        honorRetryAfterHeader: Bool = true
    ) {
        self.retryableStatusCodes = retryableStatusCodes
        self.maxRetries = max(0, maxRetries)
        self.baseDelay = max(0, baseDelay)
        self.multiplier = max(1.0, multiplier)
        self.maxDelay = max(baseDelay, maxDelay)
        self.jitterFactor = min(max(0, jitterFactor), 1.0)
        self.honorRetryAfterHeader = honorRetryAfterHeader
    }

    public static let `default` = BlazeExponentialBackoffPolicy()

    /// Computes wait duration in seconds before performing `attemptIndex` (0-based for first retry).
    public func delay(
        forRetryAttempt attemptIndex: Int,
        retryAfterHeader: String? = nil,
        randomUnit: Double = Double.random(in: -1.0...1.0)
    ) -> TimeInterval {
        if honorRetryAfterHeader,
           let retryAfterHeader,
           let parsedSeconds = Double(retryAfterHeader.trimmingCharacters(in: .whitespacesAndNewlines)),
           parsedSeconds > 0 {
            return min(parsedSeconds, maxDelay)
        }

        let exponential = min(baseDelay * pow(multiplier, Double(max(0, attemptIndex))), maxDelay)
        let jittered = exponential * (1.0 + randomUnit * jitterFactor)
        return max(0, min(jittered, maxDelay))
    }

    public func shouldRetry(statusCode: Int, currentAttempt: Int) -> Bool {
        currentAttempt < maxRetries && retryableStatusCodes.contains(statusCode)
    }
}

/// Auto-retry policy for transient network transport errors (`URLError`).
public struct BlazeNetworkRetryPolicy: Sendable, Equatable {
    public var retryableErrorCodes: Set<URLError.Code>
    public var maxRetries: Int
    public var delay: TimeInterval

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
        delay: TimeInterval = 0.35
    ) {
        self.retryableErrorCodes = retryableErrorCodes
        self.maxRetries = max(0, maxRetries)
        self.delay = max(0, delay)
    }

    public static let `default` = BlazeNetworkRetryPolicy()

    public func shouldRetry(error: URLError, currentAttempt: Int) -> Bool {
        currentAttempt < maxRetries && retryableErrorCodes.contains(error.code)
    }
}
