import Foundation

internal extension BlazeResilientExecutor {
    func executeStream(
        requestID: UUID,
        method: BlazeHTTPMethod,
        baseRequest: URLRequest,
        allowsRetry: Bool,
        initMs: Double,
        additionalAdapters: [any BlazeRequestAdapter] = [],
        additionalInterceptors: [any BlazeInterceptor] = [],
        runStreamAttempt: @escaping @Sendable (
            _ adaptedRequest: URLRequest,
            _ context: BlazeInterceptorRequestContext,
            _ effectiveInterceptors: [any BlazeInterceptor],
            _ markYielded: @escaping @Sendable () -> Void
        ) async throws -> (statusCode: Int, transport: BlazeTransportMetrics?)
    ) async throws {
        let effectiveInterceptors = additionalInterceptors.isEmpty ? interceptors : (interceptors + additionalInterceptors)
        var host = baseURL.host ?? ""
        var path = baseRequest.url?.path ?? ""
        var requestContext: BlazeInterceptorRequestContext?
        var networkStart = ContinuousClock.now
        let deadline = overallTimeout.map { networkStart + .seconds($0) }
        var backoffWaitTimeMs = 0.0
        var totalRetries = 0
        var networkRetryCount = 0
        var backendRetryCount = 0
        var authRefreshCount = 0
        var attempt = 0
        var passedBreakerCheck = false
        var acquiredRateLimit = false
        var dispatchPermitID: UUID?
        var attemptStarted = false
        var lastTransport: BlazeTransportMetrics?
        var attemptMetrics: [BlazeTransportMetrics] = []
        let hasYieldedLock = BlazeLock(false)
        let markYielded: @Sendable () -> Void = { hasYieldedLock.setValue(true) }

        do {
            if offlineFastFail && isOfflineCheck() {
                throw BlazeError.networkFailure(URLError(.notConnectedToInternet))
            }

            while !Task.isCancelled {
                let seenAuthGeneration: UInt64
                if let authRefreshHandler {
                    if attempt == 0 {
                        _ = try await authCoordinator.refreshProactivelyIfNeeded(using: authRefreshHandler)
                    }
                    seenAuthGeneration = await authCoordinator.currentGeneration
                } else {
                    seenAuthGeneration = 0
                }

                let adapted = try await adaptRequest(
                    baseRequest,
                    requestID: requestID,
                    method: method,
                    attempt: attempt,
                    additionalAdapters: additionalAdapters
                )

                eventMonitor?.request(requestID, didCreateURLRequest: adapted, attempt: attempt)

                let endpoint = BlazeRuntimeSupport.targetEndpoint(for: adapted, fallbackBaseURL: baseURL)
                host = endpoint.host
                path = endpoint.path
                let adaptedHeaders = BlazeHeaderExtractor.extract(from: adapted.allHTTPHeaderFields)
                let ctx = BlazeInterceptorRequestContext(
                    requestID: requestID,
                    method: method,
                    url: endpoint.url,
                    headers: adaptedHeaders,
                    attempt: attempt,
                    redactedQueryKeys: redactedQueryParameters
                )
                requestContext = ctx

                for interceptor in effectiveInterceptors {
                    await interceptor.didAdaptRequest(context: ctx)
                    await interceptor.willSend(context: ctx)
                }

                passedBreakerCheck = false
                acquiredRateLimit = false
                dispatchPermitID = nil
                attemptStarted = false
                var refreshRequested = false

                do {
                    dispatchPermitID = try await waitForDispatch(
                        host: host,
                        url: adapted.url,
                        deadline: deadline
                    )
                    acquiredRateLimit = rateLimiter != nil && !host.isEmpty
                    if let breaker = circuitBreaker, !host.isEmpty {
                        do {
                            try await breaker.checkAvailability(for: host)
                            passedBreakerCheck = true
                        } catch {
                            if acquiredRateLimit {
                                await releaseUnsentRateLimit(host: host, permitID: dispatchPermitID)
                                acquiredRateLimit = false
                            }
                            throw error
                        }
                    }

                    try Task.checkCancellation()
                    if attempt == 0 {
                        networkStart = ContinuousClock.now
                    }

                    attemptStarted = true
                    let streamResult = try await runStreamAttempt(adapted, ctx, effectiveInterceptors, markYielded)
                    if let streamTransport = streamResult.transport {
                        attemptMetrics.append(streamTransport)
                        lastTransport = streamTransport
                    }
                    let networkMs = networkStart.duration(to: .now).milliseconds
                    if acquiredRateLimit, let limiter = rateLimiter, !host.isEmpty {
                        await limiter.release(host: host)
                        acquiredRateLimit = false
                    }
                    if let breaker = circuitBreaker, !host.isEmpty {
                        await breaker.recordSuccess(for: host)
                    }
                    _ = await recordSuccess(
                        requestID: requestID,
                        method: method,
                        host: host,
                        path: path,
                        statusCode: streamResult.statusCode,
                        initMs: initMs,
                        networkMs: networkMs,
                        backoffWaitMs: backoffWaitTimeMs,
                        parsingMs: 0,
                        retryCount: totalRetries,
                        transport: streamResult.transport,
                        attemptMetrics: attemptMetrics,
                        context: ctx,
                        additionalInterceptors: additionalInterceptors
                    )
                    return
                } catch {
                    let classified = BlazeError.classify(error)
                    if acquiredRateLimit, let limiter = rateLimiter, !host.isEmpty {
                        if attemptStarted {
                            await limiter.release(host: host)
                        } else {
                            await releaseUnsentRateLimit(host: host, permitID: dispatchPermitID)
                        }
                        acquiredRateLimit = false
                    }

                    if !hasYieldedLock.value {
                        if case .backendFailure(let statusCode, let responseHeaders, let bodyData) = classified {
                            if let authHandler = authRefreshHandler,
                               authRefreshCount < max(1, authHandler.maxRefreshAttempts),
                               authHandler.shouldAttemptRefresh(
                                   statusCode: statusCode,
                                   headers: responseHeaders,
                                   responseData: bodyData,
                                   attempt: authRefreshCount
                               ) {
                                if let breaker = circuitBreaker, !host.isEmpty, passedBreakerCheck {
                                    await breaker.releaseProbe(for: host)
                                }
                                passedBreakerCheck = false
                                refreshRequested = true
                            } else if allowsRetry,
                                      let backoff = exponentialBackoffPolicy,
                                      backoff.shouldRetry(statusCode: statusCode, currentAttempt: backendRetryCount),
                                      maxTotalRetries.map({ totalRetries < $0 }) ?? true {
                                let waitSeconds = backoff.delay(
                                    forRetryAttempt: backendRetryCount,
                                    retryAfterHeader: responseHeaders["Retry-After"]
                                )
                                if let breaker = circuitBreaker, !host.isEmpty, passedBreakerCheck {
                                    await breaker.releaseProbe(for: host)
                                }
                                passedBreakerCheck = false
                                for interceptor in effectiveInterceptors {
                                    await interceptor.willRetry(
                                        context: ctx,
                                        error: classified,
                                        nextAttempt: attempt + 1,
                                        delaySeconds: waitSeconds
                                    )
                                }
                                backendRetryCount += 1
                                totalRetries += 1
                                attempt += 1
                                if waitSeconds > 0 {
                                    let waitStart = ContinuousClock.now
                                    try await Task.sleep(for: .seconds(waitSeconds))
                                    backoffWaitTimeMs += waitStart.duration(to: .now).milliseconds
                                }
                                continue
                            }
                        } else if case .networkFailure(let urlError) = classified,
                                  allowsRetry,
                                  !(offlineFastFail && isOfflineCheck()),
                                  let networkRetry = networkRetryPolicy,
                                  networkRetry.shouldRetry(error: urlError, currentAttempt: networkRetryCount),
                                  maxTotalRetries.map({ totalRetries < $0 }) ?? true {
                            let waitSeconds = (urlError.code == .notConnectedToInternet && networkRetry.waitForConnectivityBeforeRetry)
                                ? 0
                                : networkRetry.delay
                            if let breaker = circuitBreaker, !host.isEmpty, passedBreakerCheck {
                                await breaker.releaseProbe(for: host)
                            }
                            passedBreakerCheck = false
                            for interceptor in effectiveInterceptors {
                                await interceptor.willRetry(
                                    context: ctx,
                                    error: classified,
                                    nextAttempt: attempt + 1,
                                    delaySeconds: waitSeconds
                                )
                            }
                            networkRetryCount += 1
                            totalRetries += 1
                            attempt += 1
                            let waitStart = ContinuousClock.now
                            if urlError.code == .notConnectedToInternet && networkRetry.waitForConnectivityBeforeRetry {
                                try await BlazeConnectivityWaiter.waitUntilReachable(timeout: networkRetry.connectivityWaitTimeout)
                            } else if waitSeconds > 0 {
                                try await Task.sleep(for: .seconds(waitSeconds))
                            }
                            backoffWaitTimeMs += waitStart.duration(to: .now).milliseconds
                            continue
                        }
                    }
                    if !refreshRequested {
                        throw classified
                    }
                }

                // Isolate credential refresh outside host breaker/network-retry catch scope so
                // auth server failures never trip the API host's circuit breaker.
                if refreshRequested, let authHandler = authRefreshHandler {
                    authRefreshCount += 1
                    attempt += 1
                    if authHandler.isRequest(adapted, authenticatedWithCurrentCredentials: ()) {
                        try await authCoordinator.refreshIfNeeded(
                            using: authHandler,
                            seenGeneration: seenAuthGeneration
                        )
                    }
                    continue
                }
            }
            throw BlazeError.cancelled
        } catch {
            let detailed = BlazeError.classifyDetailed(error)
            let classified = detailed.error
            let networkMs = networkStart.duration(to: .now).milliseconds
            if acquiredRateLimit, let limiter = rateLimiter, !host.isEmpty {
                await limiter.release(host: host)
            }
            if let breaker = circuitBreaker, !host.isEmpty, passedBreakerCheck {
                if case .backendFailure(let statusCode, _, _) = classified {
                    await breaker.recordFailure(for: host, statusCode: statusCode)
                } else if case .networkFailure(let urlError) = classified {
                    let isOffline =
                        urlError.code == .notConnectedToInternet ||
                        urlError.code == .internationalRoamingOff ||
                        urlError.code == .dataNotAllowed
                    if isOffline {
                        await breaker.releaseProbe(for: host)
                    } else if attemptStarted {
                        await breaker.recordFailure(for: host, statusCode: nil)
                    } else {
                        await breaker.releaseProbe(for: host)
                    }
                } else {
                    await breaker.releaseProbe(for: host)
                }
            }
            let fallbackCtx = requestContext ?? BlazeInterceptorRequestContext(
                requestID: requestID,
                method: method,
                url: baseRequest.url ?? baseURL,
                headers: BlazeHeaderExtractor.extract(from: baseRequest.allHTTPHeaderFields),
                attempt: attempt,
                redactedQueryKeys: redactedQueryParameters
            )
            await recordFailure(
                context: fallbackCtx,
                error: classified,
                underlyingErrorInfo: detailed.underlyingInfo,
                initMs: initMs,
                networkMs: networkMs,
                backoffWaitMs: backoffWaitTimeMs,
                parsingMs: 0,
                retryCount: totalRetries,
                transport: lastTransport,
                attemptMetrics: attemptMetrics,
                host: host,
                path: path,
                method: method,
                additionalInterceptors: additionalInterceptors
            )
            throw classified
        }
    }
}
