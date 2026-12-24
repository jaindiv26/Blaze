import Foundation
import os

/// Shared DRY resilience engine handling request adaptation, interceptor hooks, event monitoring,
/// circuit breaking, rate limiting, proactive & reactive single-flight `401` credential refresh,
/// exponential backoff, overall retry budgets, `OSSignposter` intervals, and connectivity-aware retries
/// across both `BlazeClient` and `BlazeCDNClient`.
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
    let eventMonitor: (any BlazeEventMonitor)?
    let offlineFastFail: Bool
    let isOfflineCheck: @Sendable () -> Bool
    let redactedQueryParameters: Set<String>
    let metricsTracker: any BlazeMetricsTracking
    let retryAfterCoordinator: BlazeRetryAfterCoordinator?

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
        eventMonitor: (any BlazeEventMonitor)? = nil,
        offlineFastFail: Bool = false,
        isOfflineCheck: @escaping @Sendable () -> Bool = { BlazeSharedPathMonitor.shared.isDefinitelyOffline },
        redactedQueryParameters: Set<String>,
        metricsTracker: any BlazeMetricsTracking,
        retryAfterCoordinator: BlazeRetryAfterCoordinator? = nil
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
        self.eventMonitor = eventMonitor
        self.offlineFastFail = offlineFastFail
        self.isOfflineCheck = isOfflineCheck
        self.redactedQueryParameters = redactedQueryParameters
        self.metricsTracker = metricsTracker
        self.retryAfterCoordinator = retryAfterCoordinator
    }

    func adaptRequest(
        _ baseRequest: URLRequest,
        requestID: UUID,
        method: BlazeHTTPMethod,
        attempt: Int,
        additionalAdapters: [any BlazeRequestAdapter] = []
    ) async throws -> URLRequest {
        var adapted = baseRequest
        let context = BlazeAdapterContext(requestID: requestID, method: method, attempt: attempt)
        for adapter in requestAdapters {
            adapted = try await adapter.adapt(adapted, context: context)
        }
        for adapter in additionalAdapters {
            adapted = try await adapter.adapt(adapted, context: context)
        }
        return adapted
    }

    /// Wait without occupying concurrency permits, then recheck after FIFO handoff
    /// because a 429 may have arrived while this request was queued at the limiter.
    func waitForDispatch(host: String, url: URL?, deadline: ContinuousClock.Instant? = nil) async throws -> UUID? {
        while true {
            if let retryAfterCoordinator {
                try await BlazeDeadlineExecutor.run(deadline: deadline) {
                    try await retryAfterCoordinator.wait(for: url)
                }
            }
            guard let rateLimiter, !host.isEmpty else {
                try Task.checkCancellation()
                return nil
            }
            let reservation = BlazeLock<(acquired: Bool, id: UUID?)>((false, nil))
            let permitID: UUID?
            do {
                permitID = try await BlazeDeadlineExecutor.run(deadline: deadline) {
                    let token: UUID?
                    if let limiter = rateLimiter as? BlazeRateLimiter {
                        token = try await limiter.acquireForDispatch(host: host)
                    } else {
                        try await rateLimiter.acquire(host: host)
                        token = nil
                    }
                    reservation.setValue((true, token))
                    return token
                }
            } catch {
                let state = reservation.value
                if state.acquired {
                    await releaseUnsentRateLimit(host: host, permitID: state.id)
                }
                throw error
            }
            if let retryAfterCoordinator, await retryAfterCoordinator.hasPendingCooldown(for: url) {
                await releaseUnsentRateLimit(host: host, permitID: permitID)
                continue
            }
            do {
                try Task.checkCancellation()
            } catch {
                await releaseUnsentRateLimit(host: host, permitID: permitID)
                throw error
            }
            return permitID
        }
    }

    func releaseUnsentRateLimit(host: String, permitID: UUID?) async {
        guard let rateLimiter else { return }
        if let permitID, let limiter = rateLimiter as? BlazeRateLimiter {
            await limiter.releaseUnsent(host: host, permitID: permitID)
        } else {
            await rateLimiter.release(host: host)
        }
    }

    func canScheduleRetry(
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
        requestContext: BlazeInterceptorRequestContext,
        effectiveInterceptors: [any BlazeInterceptor]
    ) async {
        guard !effectiveInterceptors.isEmpty else { return }
        let responseContext = BlazeInterceptorResponseContext(
            requestContext: requestContext,
            statusCode: statusCode,
            headers: headers
        )
        for interceptor in effectiveInterceptors {
            await interceptor.didReceiveResponse(context: responseContext)
        }
    }

    private func isMetricsCollectionEnabled() async -> Bool {
        if let fast = metricsTracker as? any BlazeMetricsFastReadable {
            return fast.isMetricsEnabledFast
        }
        return await metricsTracker.isEnabled
    }

    func execute<Output: Sendable>(
        requestID: UUID,
        method: BlazeHTTPMethod,
        baseRequest: URLRequest,
        preAdaptedInitialRequest: URLRequest? = nil,
        allowsRetry: Bool,
        allow304: Bool,
        captureBackendErrorBody: Bool,
        additionalAdapters: [any BlazeRequestAdapter] = [],
        additionalInterceptors: [any BlazeInterceptor] = [],
        performAttempt: @escaping @Sendable (URLRequest) async throws -> BlazeAttemptOutcome<Output>
    ) async throws -> BlazeResilientResult<Output> {
        let signpostID = Self.signposter.makeSignpostID()
        let signpostState = Self.signposter.beginInterval("ResilientExecute", id: signpostID)
        defer { Self.signposter.endInterval("ResilientExecute", signpostState) }

        let effectiveInterceptors = additionalInterceptors.isEmpty ? interceptors : (interceptors + additionalInterceptors)
        let networkStart = ContinuousClock.now
        let deadline: ContinuousClock.Instant? = overallTimeout.map { networkStart + .seconds($0) }
        var backendRetryCount = 0
        var networkRetryCount = 0
        var authRefreshCount = 0
        var totalRetries = 0
        var latestAttempt = 0
        var backoffWaitTimeMs = 0.0
        var lastTransport: BlazeTransportMetrics?
        var attemptMetrics: [BlazeTransportMetrics] = []

        if offlineFastFail && isOfflineCheck() {
            let initialEndpoint = BlazeRuntimeSupport.targetEndpoint(for: baseRequest, fallbackBaseURL: baseURL)
            let initialHeaders = BlazeHeaderExtractor.extract(from: baseRequest.allHTTPHeaderFields)
            let offlineContext = BlazeInterceptorRequestContext(
                requestID: requestID,
                method: method,
                url: initialEndpoint.url,
                headers: initialHeaders,
                attempt: 0,
                redactedQueryKeys: redactedQueryParameters
            )
            let offlineError = BlazeError.networkFailure(URLError(.notConnectedToInternet))
            throw BlazeResilientFailure(
                error: offlineError,
                underlyingErrorInfo: nil,
                retryCount: 0,
                networkTimeMs: networkStart.duration(to: .now).milliseconds,
                backoffWaitTimeMs: 0,
                transport: nil,
                attemptMetrics: [],
                context: offlineContext,
                host: initialEndpoint.host,
                path: initialEndpoint.path
            )
        }

        while !Task.isCancelled {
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

            var proactivelyRefreshed = false
            let seenAuthGeneration: UInt64
            if let authRefreshHandler {
                if latestAttempt == 0 {
                    do {
                        proactivelyRefreshed = try await BlazeDeadlineExecutor.run(deadline: deadline) {
                            try await authCoordinator.refreshProactivelyIfNeeded(using: authRefreshHandler)
                        }
                    } catch {
                        let detailed = BlazeError.classifyDetailed(error)
                        throw BlazeResilientFailure(
                            error: detailed.error,
                            underlyingErrorInfo: detailed.underlyingInfo,
                            retryCount: totalRetries,
                            networkTimeMs: networkStart.duration(to: .now).milliseconds,
                            backoffWaitTimeMs: backoffWaitTimeMs,
                            transport: lastTransport,
                            attemptMetrics: attemptMetrics,
                            context: preAdaptContext,
                            host: initialEndpoint.host,
                            path: initialEndpoint.path
                        )
                    }
                }
                seenAuthGeneration = await authCoordinator.currentGeneration
            } else {
                seenAuthGeneration = 0
            }

            let adaptedRequest: URLRequest
            if latestAttempt == 0, !proactivelyRefreshed, let preAdaptedInitialRequest {
                adaptedRequest = preAdaptedInitialRequest
            } else {
                do {
                    adaptedRequest = try await adaptRequest(
                        baseRequest,
                        requestID: requestID,
                        method: method,
                        attempt: latestAttempt,
                        additionalAdapters: additionalAdapters
                    )
                } catch {
                    let detailed = BlazeError.classifyDetailed(error)
                    throw BlazeResilientFailure(
                        error: detailed.error,
                        underlyingErrorInfo: detailed.underlyingInfo,
                        retryCount: totalRetries,
                        networkTimeMs: networkStart.duration(to: .now).milliseconds,
                        backoffWaitTimeMs: backoffWaitTimeMs,
                        transport: lastTransport,
                        attemptMetrics: attemptMetrics,
                        context: preAdaptContext,
                        host: initialEndpoint.host,
                        path: initialEndpoint.path
                    )
                }
            }

            eventMonitor?.request(requestID, didCreateURLRequest: adaptedRequest, attempt: latestAttempt)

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

            for interceptor in effectiveInterceptors {
                await interceptor.didAdaptRequest(context: context)
                await interceptor.willSend(context: context)
            }

            var passedBreakerCheck = false
            var refreshRequested = false
            let attemptStarted = BlazeLock(false)
            do {
                let permitID = try await waitForDispatch(host: host, url: adaptedRequest.url, deadline: deadline)
                if let breaker = circuitBreaker, !host.isEmpty {
                    do {
                        try await breaker.checkAvailability(for: host)
                        passedBreakerCheck = true
                    } catch {
                        await releaseUnsentRateLimit(host: host, permitID: permitID)
                        throw error
                    }
                }

                let attemptOutcome: BlazeAttemptOutcome<Output>
                do {
                    attemptOutcome = try await BlazeDeadlineExecutor.run(deadline: deadline) {
                        try Task.checkCancellation()
                        attemptStarted.setValue(true)
                        return try await performAttempt(adaptedRequest)
                    }
                    switch attemptOutcome {
                    case .success(_, let status, let headers, _, let url),
                         .httpStatus(let status, let headers, _, _, let url):
                        if status == 429 {
                            await retryAfterCoordinator?.record(headers["Retry-After"], for: url ?? adaptedRequest.url)
                        }
                    }
                    if let limiter = rateLimiter, !host.isEmpty {
                        await limiter.release(host: host)
                    }
                } catch {
                    if attemptStarted.value {
                        if let limiter = rateLimiter, !host.isEmpty {
                            await limiter.release(host: host)
                        }
                    } else {
                        await releaseUnsentRateLimit(host: host, permitID: permitID)
                    }
                    throw error
                }

                switch attemptOutcome {
                case .success(let output, let statusCode, let responseHeaders, let rawMetrics, let responseURL):
                    await notifyDidReceiveResponse(
                        statusCode: statusCode,
                        headers: responseHeaders,
                        requestContext: context,
                        effectiveInterceptors: effectiveInterceptors
                    )
                    if let breaker = circuitBreaker, !host.isEmpty {
                        await breaker.recordSuccess(for: host)
                    }
                    let transport = rawMetrics.map { BlazeTransportMetrics.from($0) }
                    if let transport {
                        attemptMetrics.append(transport)
                        lastTransport = transport
                    }
                    return BlazeResilientResult(
                        resolution: .success(output),
                        statusCode: statusCode,
                        headers: responseHeaders,
                        transport: transport,
                        rawMetrics: rawMetrics,
                        attemptMetrics: attemptMetrics,
                        retryCount: totalRetries,
                        networkTimeMs: networkStart.duration(to: .now).milliseconds,
                        backoffWaitTimeMs: backoffWaitTimeMs,
                        lastContext: context,
                        finalURL: responseURL ?? targetEndpoint.url,
                        finalHeaders: resolvedHeaders
                    )

                case .httpStatus(let statusCode, let responseHeaders, let bodyData, let rawMetrics, let responseURL):
                    await notifyDidReceiveResponse(
                        statusCode: statusCode,
                        headers: responseHeaders,
                        requestContext: context,
                        effectiveInterceptors: effectiveInterceptors
                    )
                    let transport = rawMetrics.map { BlazeTransportMetrics.from($0) }
                    if let transport {
                        attemptMetrics.append(transport)
                        lastTransport = transport
                    }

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
                            attemptMetrics: attemptMetrics,
                            retryCount: totalRetries,
                            networkTimeMs: networkStart.duration(to: .now).milliseconds,
                            backoffWaitTimeMs: backoffWaitTimeMs,
                            lastContext: context,
                            finalURL: responseURL ?? targetEndpoint.url,
                            finalHeaders: resolvedHeaders
                        )
                    }

                    // Single-flight credential refresh check (e.g. 401 Unauthorized) decoupled from `maxTotalRetries`
                    // so requests with `maxTotalRetries: 0` still seamlessly refresh expired tokens within `maxRefreshAttempts`.
                    let hasDeadlineBudget = deadline.map { ($0 - ContinuousClock.now) > .zero } ?? true
                    if let authRefreshHandler,
                       authRefreshCount < max(1, authRefreshHandler.maxRefreshAttempts),
                       hasDeadlineBudget,
                       authRefreshHandler.shouldAttemptRefresh(
                           statusCode: statusCode,
                           headers: responseHeaders,
                           responseData: bodyData,
                           attempt: authRefreshCount
                       ) {
                        if let breaker = circuitBreaker, !host.isEmpty {
                            await breaker.releaseProbe(for: host)
                        }
                        refreshRequested = true
                    } else {
                        // Check if another retryable HTTP status attempt remains before tripping `.halfOpen` -> `.open`.
                        if allowsRetry,
                           let backoff = exponentialBackoffPolicy,
                           backoff.shouldRetry(statusCode: statusCode, currentAttempt: backendRetryCount) {
                            let waitSeconds = backoff.delay(
                                forRetryAttempt: backendRetryCount,
                                retryAfterHeader: responseHeaders["Retry-After"]
                            )
                            if canScheduleRetry(totalRetries: totalRetries, plannedDelay: waitSeconds, deadline: deadline) {
                                if let breaker = circuitBreaker, !host.isEmpty {
                                    await breaker.releaseProbe(for: host)
                                }
                                let retryError = BlazeError.backendFailure(
                                    statusCode: statusCode,
                                    headers: responseHeaders,
                                    bodyData: captureBackendErrorBody ? bodyData : nil
                                )
                                for interceptor in effectiveInterceptors {
                                    await interceptor.willRetry(
                                        context: context,
                                        error: retryError,
                                        nextAttempt: latestAttempt + 1,
                                        delaySeconds: waitSeconds
                                    )
                                }
                                backendRetryCount += 1
                                totalRetries += 1
                                latestAttempt += 1
                                if waitSeconds > 0 {
                                    let waitStart = ContinuousClock.now
                                    try await BlazeDeadlineExecutor.sleep(duration: waitSeconds, deadline: deadline)
                                    backoffWaitTimeMs += waitStart.duration(to: .now).milliseconds
                                }
                                continue
                            }
                        }

                        if let breaker = circuitBreaker, !host.isEmpty {
                            await breaker.recordFailure(for: host, statusCode: statusCode)
                        }

                        let errorBody = captureBackendErrorBody ? bodyData : nil
                        throw BlazeError.backendFailure(
                            statusCode: statusCode,
                            headers: responseHeaders,
                            bodyData: errorBody
                        )
                    }
                }
            } catch {
                let detailed = BlazeError.classifyDetailed(error)
                let classified = detailed.error

                if case .networkFailure(let urlError) = classified {
                    let isLocalOfflineError =
                        urlError.code == .notConnectedToInternet ||
                        urlError.code == .internationalRoamingOff ||
                        urlError.code == .dataNotAllowed
                    let willRetryNetwork: Bool
                    let plannedDelay: TimeInterval
                    if allowsRetry,
                       !(offlineFastFail && isOfflineCheck()),
                       let networkRetry = networkRetryPolicy,
                       networkRetry.shouldRetry(error: urlError, currentAttempt: networkRetryCount) {
                        plannedDelay = (urlError.code == .notConnectedToInternet && networkRetry.waitForConnectivityBeforeRetry)
                            ? 0
                            : networkRetry.delay
                        willRetryNetwork = canScheduleRetry(totalRetries: totalRetries, plannedDelay: plannedDelay, deadline: deadline)
                    } else {
                        plannedDelay = 0
                        willRetryNetwork = false
                    }

                    if willRetryNetwork, let networkRetry = networkRetryPolicy {
                        if let breaker = circuitBreaker, !host.isEmpty, passedBreakerCheck {
                            await breaker.releaseProbe(for: host)
                        }
                        for interceptor in effectiveInterceptors {
                            await interceptor.willRetry(
                                context: context,
                                error: classified,
                                nextAttempt: latestAttempt + 1,
                                delaySeconds: plannedDelay
                            )
                        }
                        networkRetryCount += 1
                        totalRetries += 1
                        latestAttempt += 1

                        let waitStart = ContinuousClock.now
                        if urlError.code == .notConnectedToInternet,
                           networkRetry.waitForConnectivityBeforeRetry {
                            try await BlazeDeadlineExecutor.run(deadline: deadline) {
                                try await BlazeConnectivityWaiter.waitUntilReachable(
                                    timeout: networkRetry.connectivityWaitTimeout
                                )
                            }
                        } else if networkRetry.delay > 0 {
                            try await BlazeDeadlineExecutor.sleep(duration: networkRetry.delay, deadline: deadline)
                        }
                        backoffWaitTimeMs += waitStart.duration(to: .now).milliseconds
                        continue
                    }

                    if let breaker = circuitBreaker, !host.isEmpty, passedBreakerCheck {
                        if isLocalOfflineError {
                            await breaker.releaseProbe(for: host)
                        } else if attemptStarted.value {
                            await breaker.recordFailure(for: host, statusCode: nil)
                        } else {
                            await breaker.releaseProbe(for: host)
                        }
                    }
                } else if let breaker = circuitBreaker, !host.isEmpty, passedBreakerCheck {
                    await breaker.releaseProbe(for: host)
                }

                throw BlazeResilientFailure(
                    error: classified,
                    underlyingErrorInfo: detailed.underlyingInfo,
                    retryCount: totalRetries,
                    networkTimeMs: networkStart.duration(to: .now).milliseconds,
                    backoffWaitTimeMs: backoffWaitTimeMs,
                    transport: lastTransport,
                    attemptMetrics: attemptMetrics,
                    context: context,
                    host: host,
                    path: targetEndpoint.path
                )
            }

            // Execute credential refresh outside the host breaker/network-retry catch scope
            // so auth server failures don't trip the API host's circuit breaker or trigger network retries.
            if refreshRequested, let authRefreshHandler {
                authRefreshCount += 1
                latestAttempt += 1
                if authRefreshHandler.isRequest(adaptedRequest, authenticatedWithCurrentCredentials: ()) {
                    do {
                        try await BlazeDeadlineExecutor.run(deadline: deadline) {
                            try await authCoordinator.refreshIfNeeded(
                                using: authRefreshHandler,
                                seenGeneration: seenAuthGeneration
                            )
                        }
                    } catch {
                        let detailed = BlazeError.classifyDetailed(error)
                        throw BlazeResilientFailure(
                            error: detailed.error,
                            underlyingErrorInfo: detailed.underlyingInfo,
                            retryCount: totalRetries,
                            networkTimeMs: networkStart.duration(to: .now).milliseconds,
                            backoffWaitTimeMs: backoffWaitTimeMs,
                            transport: lastTransport,
                            attemptMetrics: attemptMetrics,
                            context: context,
                            host: host,
                            path: targetEndpoint.path
                        )
                    }
                }
                continue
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
        attemptMetrics: [BlazeTransportMetrics] = [],
        context: BlazeInterceptorRequestContext,
        additionalInterceptors: [any BlazeInterceptor] = [],
        shouldRecordMetric: Bool = true
    ) async -> BlazeAPIMetric? {
        let metric: BlazeAPIMetric?
        let isMetricsEnabled = await isMetricsCollectionEnabled()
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
                transport: transport,
                attemptMetrics: attemptMetrics
            )
            if shouldRecordMetric {
                await metricsTracker.record(recorded)
            }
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
        let effective = additionalInterceptors.isEmpty ? interceptors : (interceptors + additionalInterceptors)
        for interceptor in effective {
            await interceptor.didComplete(entry: entry)
        }
        return metric
    }

    func recordFailure(
        context: BlazeInterceptorRequestContext,
        error: BlazeError,
        underlyingErrorInfo: BlazeUnderlyingErrorInfo? = nil,
        initMs: Double,
        networkMs: Double,
        backoffWaitMs: Double = 0,
        parsingMs: Double,
        retryCount: Int,
        transport: BlazeTransportMetrics?,
        attemptMetrics: [BlazeTransportMetrics] = [],
        host: String,
        path: String,
        method: BlazeHTTPMethod,
        additionalInterceptors: [any BlazeInterceptor] = [],
        shouldRecordMetric: Bool = true
    ) async {
        let metric: BlazeAPIMetric?
        let isMetricsEnabled = await isMetricsCollectionEnabled()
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
                transport: transport,
                attemptMetrics: attemptMetrics
            )
            if shouldRecordMetric {
                await metricsTracker.record(failedMetric)
            }
            metric = failedMetric
        } else {
            metric = nil
        }

        let entry = BlazeNetworkLogEntry(
            context: context,
            status: .failure,
            httpStatusCode: error.statusCode,
            errorType: error.errorType,
            metric: metric,
            underlyingErrorInfo: underlyingErrorInfo
        )
        let effective = additionalInterceptors.isEmpty ? interceptors : (interceptors + additionalInterceptors)
        for interceptor in effective {
            await interceptor.didComplete(entry: entry)
        }
    }
}
