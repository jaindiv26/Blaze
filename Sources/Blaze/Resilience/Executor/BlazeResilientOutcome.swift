import Foundation

/// Outcome of a single raw network transport attempt passed into `BlazeResilientExecutor`.
internal enum BlazeAttemptOutcome<Output: Sendable>: Sendable {
    case success(
        Output,
        statusCode: Int,
        headers: BlazeHeaders,
        metrics: URLSessionTaskMetrics?,
        finalURL: URL? = nil
    )
    case httpStatus(
        statusCode: Int,
        headers: BlazeHeaders,
        bodyData: Data?,
        metrics: URLSessionTaskMetrics?,
        finalURL: URL? = nil
    )
}

/// Terminal resilient execution result returned to API and CDN clients.
internal struct BlazeResilientResult<Output: Sendable>: Sendable {
    enum Resolution: Sendable {
        case success(Output)
        case notModified
    }

    let resolution: Resolution
    let statusCode: Int
    let headers: BlazeHeaders
    let transport: BlazeTransportMetrics?
    let rawMetrics: URLSessionTaskMetrics?
    let attemptMetrics: [BlazeTransportMetrics]
    let retryCount: Int
    let networkTimeMs: Double
    let backoffWaitTimeMs: Double
    let lastContext: BlazeInterceptorRequestContext
    let finalURL: URL
    let finalHeaders: BlazeHeaders

    init(
        resolution: Resolution,
        statusCode: Int,
        headers: BlazeHeaders,
        transport: BlazeTransportMetrics?,
        rawMetrics: URLSessionTaskMetrics?,
        attemptMetrics: [BlazeTransportMetrics] = [],
        retryCount: Int,
        networkTimeMs: Double,
        backoffWaitTimeMs: Double = 0,
        lastContext: BlazeInterceptorRequestContext,
        finalURL: URL? = nil,
        finalHeaders: BlazeHeaders = BlazeHeaders()
    ) {
        self.resolution = resolution
        self.statusCode = statusCode
        self.headers = headers
        self.transport = transport
        self.rawMetrics = rawMetrics
        self.attemptMetrics = attemptMetrics
        self.retryCount = retryCount
        self.networkTimeMs = networkTimeMs
        self.backoffWaitTimeMs = backoffWaitTimeMs
        self.lastContext = lastContext
        self.finalURL = finalURL ?? URL(fileURLWithPath: "/")
        self.finalHeaders = finalHeaders
    }

    func unwrappedSuccess() throws -> Output {
        switch resolution {
        case .success(let output):
            return output
        case .notModified:
            throw BlazeError.invalidResponse
        }
    }
}

/// Captures terminal failure along with accurate retry and timing metadata for metrics & interceptors.
internal struct BlazeResilientFailure: Error, Sendable {
    let error: BlazeError
    let underlyingErrorInfo: BlazeUnderlyingErrorInfo?
    let retryCount: Int
    let networkTimeMs: Double
    let backoffWaitTimeMs: Double
    let transport: BlazeTransportMetrics?
    let attemptMetrics: [BlazeTransportMetrics]
    let context: BlazeInterceptorRequestContext
    let host: String
    let path: String

    init(
        error: BlazeError,
        underlyingErrorInfo: BlazeUnderlyingErrorInfo? = nil,
        retryCount: Int,
        networkTimeMs: Double,
        backoffWaitTimeMs: Double,
        transport: BlazeTransportMetrics?,
        attemptMetrics: [BlazeTransportMetrics] = [],
        context: BlazeInterceptorRequestContext,
        host: String,
        path: String
    ) {
        self.error = error
        self.underlyingErrorInfo = underlyingErrorInfo
        self.retryCount = retryCount
        self.networkTimeMs = networkTimeMs
        self.backoffWaitTimeMs = backoffWaitTimeMs
        self.transport = transport
        self.attemptMetrics = attemptMetrics
        self.context = context
        self.host = host
        self.path = path
    }
}
