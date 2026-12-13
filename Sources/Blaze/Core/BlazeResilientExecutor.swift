import Foundation
import os

/// Shared runtime helpers DRY-consolidated across `BlazeClient`, `BlazeCDNClient`, and `BlazeResilientExecutor`.
internal enum BlazeRuntimeSupport {
    private static let hexAlphabet: [UInt8] = Array("0123456789abcdef".utf8)
    private static let ioQueue = DispatchQueue(
        label: "com.blaze.runtime.io",
        qos: .utility,
        attributes: .concurrent
    )
    private static let cpuQueue = DispatchQueue(
        label: "com.blaze.runtime.cpu",
        qos: .userInitiated,
        attributes: .concurrent
    )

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

    static func sha256Hex(_ digestBytes: some Sequence<UInt8>) -> String {
        var utf8: [UInt8] = []
        utf8.reserveCapacity(64)
        for byte in digestBytes {
            utf8.append(hexAlphabet[Int(byte >> 4)])
            utf8.append(hexAlphabet[Int(byte & 0x0F)])
        }
        return String(decoding: utf8, as: UTF8.self)
    }

    /// Offloads blocking file I/O off Swift Concurrency's cooperative thread pool.
    static func offloadIO<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            ioQueue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Offloads CPU-intensive JSON parsing, compression, or cryptographic work off Swift Concurrency's
    /// cooperative thread pool without competing with slow disk/network I/O queues.
    static func offloadCPU<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            cpuQueue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Re-resolves a persisted sandbox `file://` URL across iOS container UUID rotations when possible.
    static func reresolvedContainerFileURL(_ url: URL, fileManager: FileManager = .default) -> URL {
        guard url.isFileURL else { return url }
        let path = url.path
        let candidates: [(FileManager.SearchPathDirectory, URL?)] = [
            (.documentDirectory, fileManager.urls(for: .documentDirectory, in: .userDomainMask).first),
            (.applicationSupportDirectory, fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first),
            (.cachesDirectory, fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first)
        ]
        for (dir, currentRoot) in candidates {
            guard let currentRoot else { continue }
            let marker: String
            switch dir {
            case .documentDirectory: marker = "/Documents/"
            case .applicationSupportDirectory: marker = "/Library/Application Support/"
            case .cachesDirectory: marker = "/Library/Caches/"
            default: continue
            }
            if let range = path.range(of: marker) {
                let relative = String(path[range.upperBound...])
                return currentRoot.appendingPathComponent(relative)
            }
        }
        if let range = path.range(of: "/tmp/") {
            let relative = String(path[range.upperBound...])
            return fileManager.temporaryDirectory.appendingPathComponent(relative)
        }
        return url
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
    let underlyingErrorInfo: BlazeUnderlyingErrorInfo?
    let retryCount: Int
    let networkTimeMs: Double
    let backoffWaitTimeMs: Double
    let transport: BlazeTransportMetrics?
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
        self.context = context
        self.host = host
        self.path = path
    }
}

/// Shared DRY resilience engine handling request adaptation, interceptor hooks, circuit breaking,
/// rate limiting, single-flight `401` credential refresh, exponential backoff, overall retry budgets,
/// `OSSignposter` intervals, and connectivity-aware retries across both `BlazeClient` and `BlazeCDNClient`.
internal struct BlazeResilientExecutor: Sendable {
    private static let signposter = OSSignposter(subsystem: "com.blaze.networking", category: "Requests")
    private static let deadlineQueue = DispatchQueue(
        label: "com.blaze.executor.deadline",
        qos: .utility,
        attributes: .concurrent
    )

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

    private final class DeadlineCoordinator<Output: Sendable>: @unchecked Sendable {
        private enum Lock2Decision {
            case schedule
            case alreadyResolved
            case cancelImmediately(CheckedContinuation<BlazeAttemptOutcome<Output>, Error>?)
        }

        private struct State {
            var cancelled = false
            var resolved = false
            var continuation: CheckedContinuation<BlazeAttemptOutcome<Output>, Error>?
            var task: Task<Void, Never>?
            var workItem: DispatchWorkItem?
        }

        private let stateLock = OSAllocatedUnfairLock<State>(uncheckedState: State())

        func attach(
            _ continuation: CheckedContinuation<BlazeAttemptOutcome<Output>, Error>,
            timeoutSeconds: TimeInterval,
            onTimeout: DispatchQueue,
            startAttempt: () -> Task<Void, Never>
        ) {
            let abortEarly = stateLock.withLockUnchecked { state -> Bool in
                if state.cancelled || Task.isCancelled {
                    state.cancelled = true
                    state.resolved = true
                    return true
                }
                state.continuation = continuation
                return false
            }
            if abortEarly {
                continuation.resume(with: .failure(BlazeError.cancelled))
                return
            }

            let attemptTask = startAttempt()
            let timerItem = DispatchWorkItem { [weak self] in
                self?.timeout()
            }

            let decision = stateLock.withLockUnchecked { state -> Lock2Decision in
                if state.cancelled {
                    let cont = state.continuation
                    state.continuation = nil
                    state.resolved = true
                    return .cancelImmediately(cont)
                }
                if state.resolved || state.continuation == nil {
                    return .alreadyResolved
                }
                state.task = attemptTask
                state.workItem = timerItem
                return .schedule
            }

            switch decision {
            case .schedule:
                onTimeout.asyncAfter(deadline: .now() + timeoutSeconds, execute: timerItem)
            case .alreadyResolved:
                timerItem.cancel()
            case .cancelImmediately(let pendingContinuation):
                timerItem.cancel()
                pendingContinuation?.resume(with: .failure(BlazeError.cancelled))
                attemptTask.cancel()
            }
        }

        func resolve(with result: Result<BlazeAttemptOutcome<Output>, Error>) {
            let (continuation, workItem) = stateLock.withLockUnchecked { state -> (CheckedContinuation<BlazeAttemptOutcome<Output>, Error>?, DispatchWorkItem?) in
                state.resolved = true
                let cont = state.continuation
                let item = state.workItem
                state.continuation = nil
                state.workItem = nil
                state.task = nil
                return (cont, item)
            }
            workItem?.cancel()
            continuation?.resume(with: result)
        }

        private func timeout() {
            let (continuation, task) = stateLock.withLockUnchecked { state -> (CheckedContinuation<BlazeAttemptOutcome<Output>, Error>?, Task<Void, Never>?) in
                state.cancelled = true
                state.resolved = true
                let cont = state.continuation
                let activeTask = state.task
                state.continuation = nil
                state.task = nil
                state.workItem = nil
                return (cont, activeTask)
            }
            continuation?.resume(with: .failure(BlazeError.networkFailure(URLError(.timedOut))))
            task?.cancel()
        }

        func cancel() {
            let (continuation, task, workItem) = stateLock.withLockUnchecked { state -> (CheckedContinuation<BlazeAttemptOutcome<Output>, Error>?, Task<Void, Never>?, DispatchWorkItem?) in
                state.cancelled = true
                state.resolved = true
                let cont = state.continuation
                let activeTask = state.task
                let item = state.workItem
                state.continuation = nil
                state.task = nil
                state.workItem = nil
                return (cont, activeTask, item)
            }
            workItem?.cancel()
            continuation?.resume(with: .failure(BlazeError.cancelled))
            task?.cancel()
        }
    }

    private func performWithDeadline<Output: Sendable>(
        _ adaptedRequest: URLRequest,
        deadline: ContinuousClock.Instant?,
        performAttempt: @escaping @Sendable (URLRequest) async throws -> BlazeAttemptOutcome<Output>
    ) async throws -> BlazeAttemptOutcome<Output> {
        guard let deadline else {
            return try await performAttempt(adaptedRequest)
        }
        let remaining = deadline - ContinuousClock.now
        guard remaining > .zero else {
            throw BlazeError.networkFailure(URLError(.timedOut))
        }
        let remainingSeconds = max(
            0.001,
            Double(remaining.components.seconds) + Double(remaining.components.attoseconds) / 1_000_000_000_000_000_000.0
        )

        let coordinator = DeadlineCoordinator<Output>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<BlazeAttemptOutcome<Output>, Error>) in
                coordinator.attach(
                    continuation,
                    timeoutSeconds: remainingSeconds,
                    onTimeout: Self.deadlineQueue
                ) {
                    Task {
                        do {
                            let outcome = try await performAttempt(adaptedRequest)
                            coordinator.resolve(with: .success(outcome))
                        } catch {
                            coordinator.resolve(with: .failure(error))
                        }
                    }
                }
            }
        } onCancel: {
            coordinator.cancel()
        }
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
            if latestAttempt == 0, let preAdaptedInitialRequest {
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
                        context: preAdaptContext,
                        host: initialEndpoint.host,
                        path: initialEndpoint.path
                    )
                }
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

            for interceptor in effectiveInterceptors {
                await interceptor.didAdaptRequest(context: context)
                await interceptor.willSend(context: context)
            }

            var passedBreakerCheck = false
            var refreshRequested = false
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
                    attemptOutcome = try await performWithDeadline(
                        adaptedRequest,
                        deadline: deadline,
                        performAttempt: performAttempt
                    )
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
                            finalURL: responseURL ?? targetEndpoint.url,
                            finalHeaders: resolvedHeaders
                        )
                    }

                    // Single-flight credential refresh check (e.g. 401 Unauthorized) decoupled from `maxTotalRetries`
                    // so requests with `maxTotalRetries: 0` still seamlessly refresh expired tokens once.
                    let hasDeadlineBudget = deadline.map { ($0 - ContinuousClock.now) > .zero } ?? true
                    if let authRefreshHandler,
                       authRefreshCount == 0,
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
                                    try await Task.sleep(for: .seconds(waitSeconds))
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
                            try await BlazeConnectivityWaiter.waitUntilReachable(
                                timeout: networkRetry.connectivityWaitTimeout
                            )
                        } else if networkRetry.delay > 0 {
                            try await Task.sleep(for: .seconds(networkRetry.delay))
                        }
                        backoffWaitTimeMs += waitStart.duration(to: .now).milliseconds
                        continue
                    }

                    if let breaker = circuitBreaker, !host.isEmpty, passedBreakerCheck {
                        if isLocalOfflineError {
                            await breaker.releaseProbe(for: host)
                        } else {
                            await breaker.recordFailure(for: host, statusCode: nil)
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
                do {
                    try await authCoordinator.refreshIfNeeded(
                        using: authRefreshHandler,
                        seenGeneration: seenAuthGeneration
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
                        context: context,
                        host: host,
                        path: targetEndpoint.path
                    )
                }
                continue
            }
        }
        throw CancellationError()
    }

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
        var backoffWaitTimeMs = 0.0
        var totalRetries = 0
        var networkRetryCount = 0
        var backendRetryCount = 0
        var authRefreshCount = 0
        var attempt = 0
        var passedBreakerCheck = false
        var acquiredRateLimit = false
        var lastTransport: BlazeTransportMetrics?
        let hasYieldedLock = BlazeLock(false)
        let markYielded: @Sendable () -> Void = { hasYieldedLock.setValue(true) }

        do {
            while !Task.isCancelled {
                let seenAuthGeneration = await authCoordinator.currentGeneration
                let adapted = try await adaptRequest(
                    baseRequest,
                    requestID: requestID,
                    method: method,
                    attempt: attempt,
                    additionalAdapters: additionalAdapters
                )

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
                var refreshRequested = false

                do {
                    if let breaker = circuitBreaker, !host.isEmpty {
                        try await breaker.checkAvailability(for: host)
                        passedBreakerCheck = true
                    }
                    if let limiter = rateLimiter, !host.isEmpty {
                        try await limiter.acquire(host: host)
                        acquiredRateLimit = true
                    }

                    try Task.checkCancellation()
                    if attempt == 0 {
                        networkStart = ContinuousClock.now
                    }

                    let streamResult = try await runStreamAttempt(adapted, ctx, effectiveInterceptors, markYielded)
                    lastTransport = streamResult.transport ?? lastTransport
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
                        context: ctx,
                        additionalInterceptors: additionalInterceptors
                    )
                    return
                } catch {
                    if acquiredRateLimit, let limiter = rateLimiter, !host.isEmpty {
                        await limiter.release(host: host)
                        acquiredRateLimit = false
                    }

                    let classified = BlazeError.classify(error)

                    if !hasYieldedLock.value {
                        if case .backendFailure(let statusCode, let responseHeaders, let bodyData) = classified {
                            if let authHandler = authRefreshHandler,
                               authRefreshCount == 0,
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

                // Isolate credential refresh outside host breaker / network-retry catch scope so
                // auth server failures never trip the API host's circuit breaker.
                if refreshRequested, let authHandler = authRefreshHandler {
                    authRefreshCount += 1
                    attempt += 1
                    try await authCoordinator.refreshIfNeeded(
                        using: authHandler,
                        seenGeneration: seenAuthGeneration
                    )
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
                    } else {
                        await breaker.recordFailure(for: host, statusCode: nil)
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
                host: host,
                path: path,
                method: method,
                additionalInterceptors: additionalInterceptors
            )
            throw classified
        }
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
        context: BlazeInterceptorRequestContext,
        additionalInterceptors: [any BlazeInterceptor] = [],
        shouldRecordMetric: Bool = true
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
        host: String,
        path: String,
        method: BlazeHTTPMethod,
        additionalInterceptors: [any BlazeInterceptor] = [],
        shouldRecordMetric: Bool = true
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
