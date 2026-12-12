import Foundation
import os

/// Shared runtime helpers DRY-consolidated across `BlazeClient`, `BlazeCDNClient`, and `BlazeResilientExecutor`.
internal enum BlazeRuntimeSupport {
    static func targetEndpoint(for request: URLRequest?, fallbackBaseURL: URL) -> (url: URL, host: String, path: String) {
        let url = request?.url ?? fallbackBaseURL
        return (url, url.host ?? "", url.path)
    }

    static func unwrapData(_ data: Data?) -> Data {
        data ?? Data()
    }

    static func diskEntrySize(for url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
    }

    static func diskEntryAttributes(for url: URL) -> (size: Int, modifiedAt: Date) {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return (values?.fileSize ?? 0, values?.contentModificationDate ?? .distantPast)
    }

    static func resolvesHTTP3Capable(
        enableHTTP3: Bool,
        disableHTTP3OnSimulator: Bool,
        protocolClasses: [AnyClass]?
    ) -> Bool {
        #if targetEnvironment(simulator)
        let hasCustomProtocols = protocolClasses.map { !$0.isEmpty } ?? false
        return enableHTTP3 && (!disableHTTP3OnSimulator || hasCustomProtocols)
        #else
        return enableHTTP3
        #endif
    }
}

/// Outcome of a single raw network transport attempt passed into `BlazeResilientExecutor`.
internal enum BlazeAttemptOutcome<Output: Sendable>: Sendable {
    case success(
        Output,
        statusCode: Int,
        headers: BlazeHeaders,
        metrics: URLSessionTaskMetrics?
    )
    case httpStatus(
        statusCode: Int,
        headers: BlazeHeaders,
        bodyData: Data?,
        metrics: URLSessionTaskMetrics?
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
    let retryCount: Int
    let networkTimeMs: Double
    let backoffWaitTimeMs: Double
    let transport: BlazeTransportMetrics?
    let context: BlazeInterceptorRequestContext
    let host: String
    let path: String
}

/// Shared DRY resilience engine handling request adaptation, interceptor hooks, circuit breaking,
/// rate limiting, single-flight `401` credential refresh, exponential backoff, overall retry budgets,
/// `OSSignposter` intervals, and connectivity-aware retries across both `BlazeClient` and `BlazeCDNClient`.
internal struct BlazeResilientExecutor: Sendable {
    private static let signposter = OSSignposter(subsystem: "com.blaze.networking", category: "Requests")

    let baseURL: URL
    let exponentialBackoffPolicy: BlazeExponentialBackoffPolicy?
    let networkRetryPolicy: BlazeNetworkRetryPolicy?
    let overallTimeout: TimeInterval?
    let maxTotalRetries: Int?
    let requestAdapters: [any BlazeRequestAdapter]
    let authRefreshHandler: (any BlazeAuthRefreshHandler)?
    let authCoordinator: BlazeAuthRefreshCoordinator
    let circuitBreaker: (any BlazeCircuitBreaking)?
    let rateLimiter: (any BlazeRateLimiting)?
    let interceptors: [any BlazeInterceptor]
    let redactedQueryParameters: Set<String>
    let metricsTracker: any BlazeMetricsTracking

    init(
        baseURL: URL,
        exponentialBackoffPolicy: BlazeExponentialBackoffPolicy?,
        networkRetryPolicy: BlazeNetworkRetryPolicy?,
        overallTimeout: TimeInterval? = nil,
        maxTotalRetries: Int? = nil,
        requestAdapters: [any BlazeRequestAdapter],
        authRefreshHandler: (any BlazeAuthRefreshHandler)?,
        authCoordinator: BlazeAuthRefreshCoordinator,
        circuitBreaker: (any BlazeCircuitBreaking)?,
        rateLimiter: (any BlazeRateLimiting)?,
        interceptors: [any BlazeInterceptor],
        redactedQueryParameters: Set<String>,
        metricsTracker: any BlazeMetricsTracking
    ) {
        self.baseURL = baseURL
        self.exponentialBackoffPolicy = exponentialBackoffPolicy
        self.networkRetryPolicy = networkRetryPolicy
        self.overallTimeout = overallTimeout.flatMap { $0 > 0 ? $0 : nil }
        self.maxTotalRetries = maxTotalRetries.map { max(0, $0) }
        self.requestAdapters = requestAdapters
        self.authRefreshHandler = authRefreshHandler
        self.authCoordinator = authCoordinator
        self.circuitBreaker = circuitBreaker
        self.rateLimiter = rateLimiter
        self.interceptors = interceptors
        self.redactedQueryParameters = redactedQueryParameters
        self.metricsTracker = metricsTracker
    }

    func adaptRequest(
        _ baseRequest: URLRequest,
        requestID: UUID,
        method: BlazeHTTPMethod,
        attempt: Int
    ) async throws -> URLRequest {
        var adapted = baseRequest
        let context = BlazeAdapterContext(requestID: requestID, method: method, attempt: attempt)
        for adapter in requestAdapters {
            adapted = try await adapter.adapt(adapted, context: context)
        }
        return adapted
    }

    private func canScheduleRetry(
        totalRetries: Int,
        plannedDelay: TimeInterval,
        deadline: ContinuousClock.Instant?
    ) -> Bool {
        if let maxTotalRetries, totalRetries >= maxTotalRetries {
            return false
        }
        if let deadline {
            let remaining = deadline - ContinuousClock.now
            if remaining <= .zero || remaining <= .seconds(plannedDelay) {
                return false
            }
        }
        return true
    }

    private func notifyDidReceiveResponse(
        statusCode: Int,
        headers: BlazeHeaders,
        requestContext: BlazeInterceptorRequestContext
    ) async {
        guard !interceptors.isEmpty else { return }
        let responseContext = BlazeInterceptorResponseContext(
            requestContext: requestContext,
            statusCode: statusCode,
            headers: headers
        )
        for interceptor in interceptors {
            await interceptor.didReceiveResponse(context: responseContext)
        }
    }

    func execute<Output: Sendable>(
        requestID: UUID,
        method: BlazeHTTPMethod,
        baseRequest: URLRequest,
        allowsRetry: Bool,
        allow304: Bool,
        captureBackendErrorBody: Bool,
        performAttempt: @Sendable (URLRequest) async throws -> BlazeAttemptOutcome<Output>
    ) async throws -> BlazeResilientResult<Output> {
        let signpostID = Self.signposter.makeSignpostID()
        let signpostState = Self.signposter.beginInterval("ResilientExecute", id: signpostID)
        defer { Self.signposter.endInterval("ResilientExecute", signpostState) }

        let networkStart = ContinuousClock.now
        let deadline: ContinuousClock.Instant? = overallTimeout.map { networkStart + .seconds($0) }
        var backendRetryCount = 0
        var networkRetryCount = 0
        var authRefreshCount = 0
        var totalRetries = 0
        var latestAttempt = 0
        var backoffWaitTimeMs = 0.0
        var lastTransport: BlazeTransportMetrics?

        while !Task.isCancelled {
            let seenAuthGeneration = await authCoordinator.currentGeneration

            let initialEndpoint = BlazeRuntimeSupport.targetEndpoint(for: baseRequest, fallbackBaseURL: baseURL)
            let initialHeaders = BlazeHeaderExtractor.extract(from: baseRequest.allHTTPHeaderFields)
            let preAdaptContext = BlazeInterceptorRequestContext(
                requestID: requestID,
                method: method,
                url: initialEndpoint.url,
                headers: initialHeaders,
                attempt: latestAttempt,
                redactedQueryKeys: redactedQueryParameters
            )

            let adaptedRequest: URLRequest
            do {
                adaptedRequest = try await adaptRequest(
                    baseRequest,
                    requestID: requestID,
                    method: method,
                    attempt: latestAttempt
                )
            } catch {
                throw BlazeResilientFailure(
                    error: BlazeError.classify(error),
                    retryCount: totalRetries,
                    networkTimeMs: networkStart.duration(to: .now).milliseconds,
                    backoffWaitTimeMs: backoffWaitTimeMs,
                    transport: lastTransport,
                    context: preAdaptContext,
                    host: initialEndpoint.host,
                    path: initialEndpoint.path
                )
            }

            let resolvedHeaders = BlazeHeaderExtractor.extract(from: adaptedRequest.allHTTPHeaderFields)
            let targetEndpoint = BlazeRuntimeSupport.targetEndpoint(for: adaptedRequest, fallbackBaseURL: baseURL)
            let host = targetEndpoint.host

            let context = BlazeInterceptorRequestContext(
                requestID: requestID,
                method: method,
                url: targetEndpoint.url,
                headers: resolvedHeaders,
                attempt: latestAttempt,
                redactedQueryKeys: redactedQueryParameters
            )

            for interceptor in interceptors {
                await interceptor.willSend(context: context)
            }

            var passedBreakerCheck = false
            do {
                if let breaker = circuitBreaker, !host.isEmpty {
                    try await breaker.checkAvailability(for: host)
                    passedBreakerCheck = true
                }
                if let limiter = rateLimiter, !host.isEmpty {
                    try await limiter.acquire(host: host)
                }

                let attemptOutcome: BlazeAttemptOutcome<Output>
                do {
                    attemptOutcome = try await performAttempt(adaptedRequest)
                    if let limiter = rateLimiter, !host.isEmpty {
                        await limiter.release(host: host)
                    }
                } catch {
                    if let limiter = rateLimiter, !host.isEmpty {
                        await limiter.release(host: host)
                    }
                    throw error
                }

                switch attemptOutcome {
                case .success(let output, let statusCode, let responseHeaders, let rawMetrics):
                    await notifyDidReceiveResponse(
                        statusCode: statusCode,
                        headers: responseHeaders,
                        requestContext: context
                    )
                    if let breaker = circuitBreaker, !host.isEmpty {
                        await breaker.recordSuccess(for: host)
                    }
                    let transport = rawMetrics.map { BlazeTransportMetrics.from($0) }
                    return BlazeResilientResult(
                        resolution: .success(output),
                        statusCode: statusCode,
                        headers: responseHeaders,
                        transport: transport,
                        rawMetrics: rawMetrics,
                        retryCount: totalRetries,
                        networkTimeMs: networkStart.duration(to: .now).milliseconds,
                        backoffWaitTimeMs: backoffWaitTimeMs,
                        lastContext: context,
                        finalURL: targetEndpoint.url,
                        finalHeaders: resolvedHeaders
                    )

                case .httpStatus(let statusCode, let responseHeaders, let bodyData, let rawMetrics):
                    await notifyDidReceiveResponse(
                        statusCode: statusCode,
                        headers: responseHeaders,
                        requestContext: context
                    )
                    let transport = rawMetrics.map { BlazeTransportMetrics.from($0) }
                    lastTransport = transport

                    if allow304 && statusCode == 304 {
                        if let breaker = circuitBreaker, !host.isEmpty {
                            await breaker.recordSuccess(for: host)
                        }
                        return BlazeResilientResult(
                            resolution: .notModified,
                            statusCode: 304,
                            headers: responseHeaders,
                            transport: transport,
                            rawMetrics: rawMetrics,
                            retryCount: totalRetries,
                            networkTimeMs: networkStart.duration(to: .now).milliseconds,
                            backoffWaitTimeMs: backoffWaitTimeMs,
                            lastContext: context,
                            finalURL: targetEndpoint.url,
                            finalHeaders: resolvedHeaders
                        )
                    }

                    // Single-flight credential refresh check (e.g. 401 Unauthorized)
                    if let authRefreshHandler,
                       authRefreshHandler.shouldAttemptRefresh(
                           statusCode: statusCode,
                           headers: responseHeaders,
                           attempt: authRefreshCount
                       ),
                       canScheduleRetry(totalRetries: totalRetries, plannedDelay: 0, deadline: deadline) {
                        if let breaker = circuitBreaker, !host.isEmpty {
                            await breaker.releaseProbe(for: host)
                        }
                        authRefreshCount += 1
                        totalRetries += 1
                        latestAttempt += 1
                        try await authCoordinator.refreshIfNeeded(
                            using: authRefreshHandler,
                            seenGeneration: seenAuthGeneration
                        )
                        continue
                    }

                    if let breaker = circuitBreaker, !host.isEmpty {
                        await breaker.recordFailure(for: host, statusCode: statusCode)
                    }

                    // Exponential backoff retry for retryable backend status codes
                    if allowsRetry,
                       let backoff = exponentialBackoffPolicy,
                       backoff.shouldRetry(statusCode: statusCode, currentAttempt: backendRetryCount) {
                        let waitSeconds = backoff.delay(
                            forRetryAttempt: backendRetryCount,
                            retryAfterHeader: responseHeaders["Retry-After"]
                        )
                        if canScheduleRetry(totalRetries: totalRetries, plannedDelay: waitSeconds, deadline: deadline) {
                            backendRetryCount += 1
                            totalRetries += 1
                            latestAttempt += 1
                            if waitSeconds > 0 {
                                let waitStart = ContinuousClock.now
                                try await Task.sleep(for: .seconds(waitSeconds))
                                backoffWaitTimeMs += waitStart.duration(to: .now).milliseconds
                            }
                            continue
                        }
                    }

                    let errorBody = captureBackendErrorBody ? bodyData : nil
                    throw BlazeError.backendFailure(
                        statusCode: statusCode,
                        headers: responseHeaders,
                        bodyData: errorBody
                    )
                }
            } catch {
                let classified = BlazeError.classify(error)

                if case .networkFailure(let urlError) = classified {
                    let isLocalOfflineError =
                        urlError.code == .notConnectedToInternet ||
                        urlError.code == .internationalRoamingOff ||
                        urlError.code == .dataNotAllowed
                    if let breaker = circuitBreaker, !host.isEmpty, passedBreakerCheck {
                        if isLocalOfflineError {
                            await breaker.releaseProbe(for: host)
                        } else {
                            await breaker.recordFailure(for: host, statusCode: nil)
                        }
                    }
                    if allowsRetry,
                       let networkRetry = networkRetryPolicy,
                       networkRetry.shouldRetry(error: urlError, currentAttempt: networkRetryCount) {
                        let plannedDelay = (urlError.code == .notConnectedToInternet && networkRetry.waitForConnectivityBeforeRetry)
                            ? 0
                            : networkRetry.delay
                        if canScheduleRetry(totalRetries: totalRetries, plannedDelay: plannedDelay, deadline: deadline) {
                            networkRetryCount += 1
                            totalRetries += 1
                            latestAttempt += 1

                            let waitStart = ContinuousClock.now
                            if urlError.code == .notConnectedToInternet,
                               networkRetry.waitForConnectivityBeforeRetry {
                                try await BlazeConnectivityWaiter.waitUntilReachable(
                                    timeout: networkRetry.connectivityWaitTimeout
                                )
                            } else if networkRetry.delay > 0 {
                                try await Task.sleep(for: .seconds(networkRetry.delay))
                            }
                            backoffWaitTimeMs += waitStart.duration(to: .now).milliseconds
                            continue
                        }
                    }
                } else if let breaker = circuitBreaker, !host.isEmpty, passedBreakerCheck {
                    await breaker.releaseProbe(for: host)
                }

                throw BlazeResilientFailure(
                    error: classified,
                    retryCount: totalRetries,
                    networkTimeMs: networkStart.duration(to: .now).milliseconds,
                    backoffWaitTimeMs: backoffWaitTimeMs,
                    transport: lastTransport,
                    context: context,
                    host: host,
                    path: targetEndpoint.path
                )
            }
        }
        throw CancellationError()
    }

    func recordSuccess(
        requestID: UUID,
        method: BlazeHTTPMethod,
        host: String,
        path: String,
        statusCode: Int,
        initMs: Double,
        networkMs: Double,
        backoffWaitMs: Double = 0,
        parsingMs: Double,
        isCacheHit: Bool = false,
        retryCount: Int,
        transport: BlazeTransportMetrics?,
        context: BlazeInterceptorRequestContext
    ) async -> BlazeAPIMetric? {
        let metric: BlazeAPIMetric?
        let isMetricsEnabled = await metricsTracker.isEnabled
        if isMetricsEnabled {
            let recorded = BlazeAPIMetric(
                requestID: requestID,
                method: method,
                host: host,
                path: path,
                statusCode: statusCode,
                outcome: .success,
                initTimeMs: initMs,
                networkTimeMs: networkMs,
                backoffWaitTimeMs: backoffWaitMs,
                parsingTimeMs: parsingMs,
                isCacheHit: isCacheHit,
                retryCount: retryCount,
                transport: transport
            )
            await metricsTracker.record(recorded)
            metric = recorded
        } else {
            metric = nil
        }

        let entry = BlazeNetworkLogEntry(
            context: context,
            status: .success,
            httpStatusCode: statusCode,
            errorType: nil,
            metric: metric
        )
        for interceptor in interceptors {
            await interceptor.didComplete(entry: entry)
        }
        return metric
    }

    func recordFailure(
        context: BlazeInterceptorRequestContext,
        error: BlazeError,
        initMs: Double,
        networkMs: Double,
        backoffWaitMs: Double = 0,
        parsingMs: Double,
        retryCount: Int,
        transport: BlazeTransportMetrics?,
        host: String,
        path: String,
        method: BlazeHTTPMethod
    ) async {
        let metric: BlazeAPIMetric?
        let isMetricsEnabled = await metricsTracker.isEnabled
        if isMetricsEnabled {
            let failedMetric = BlazeAPIMetric(
                requestID: context.requestID,
                method: method,
                host: host,
                path: path,
                statusCode: error.statusCode,
                outcome: .failure(error.errorType),
                initTimeMs: initMs,
                networkTimeMs: networkMs,
                backoffWaitTimeMs: backoffWaitMs,
                parsingTimeMs: parsingMs,
                retryCount: retryCount,
                transport: transport
            )
            await metricsTracker.record(failedMetric)
            metric = failedMetric
        } else {
            metric = nil
        }

        let entry = BlazeNetworkLogEntry(
            context: context,
            status: .failure,
            httpStatusCode: error.statusCode,
            errorType: error.errorType,
            metric: metric
        )
        for interceptor in interceptors {
            await interceptor.didComplete(entry: entry)
        }
    }
}
