import Foundation

/// Swift 6 structured-concurrency HTTP network client.
///
/// Built around segregated configuration protocols (`BlazeClientConfiguring`) with all optional capabilities
/// disabled by default and dependency-inverted abstractions (`BlazeJSONDecoding`, `BlazePayloadCompressing`,
/// `BlazeAPIResponseCaching`, `BlazeCircuitBreaking`, `BlazeRateLimiting`, `BlazeMetricsTracking`,
/// `BlazeNetworkTransport`).
public final class BlazeClient: @unchecked Sendable {
    public static let didPurgeMemoryNotification = Notification.Name("BlazeClientDidPurgeMemoryNotification")

    public let configuration: any BlazeClientConfiguring
    public let hostManager: BlazeHostManager
    public let userAgentProvider: BlazeUserAgentProvider?
    public let metrics: any BlazeMetricsTracking
    public let debouncer: BlazeDebouncer
    public let circuitBreaker: (any BlazeCircuitBreaking)?
    public let rateLimiter: (any BlazeRateLimiting)?

    internal let isBackgroundSession: Bool
    internal let requestRegistry: BlazeRequestRegistry
    private let coalescer: BlazeInFlightCoalescer
    private let responseCache: any BlazeAPIResponseCaching
    private var memoryPressureMonitor: BlazeMemoryPressureMonitor?
    private let purgeCountLock = BlazeLock(0)
    internal let jsonDecoder: any BlazeJSONDecoding
    private let compressor: any BlazePayloadCompressing
    private let customTransport: (any BlazeNetworkTransport)?
    internal let session: URLSession
    internal let trustDelegate: BlazeDefaultTrustDelegate
    internal let executor: BlazeResilientExecutor

    public init(
        configuration: any BlazeClientConfiguring,
        jsonDecoder: (any BlazeJSONDecoding)? = nil,
        compressor: (any BlazePayloadCompressing)? = nil,
        responseCache: (any BlazeAPIResponseCaching)? = nil,
        circuitBreaker: (any BlazeCircuitBreaking)? = nil,
        rateLimiter: (any BlazeRateLimiting)? = nil,
        metricsTracker: (any BlazeMetricsTracking)? = nil,
        transport: (any BlazeNetworkTransport)? = nil,
        userAgentProvider: BlazeUserAgentProvider? = nil,
        startNetworkMonitor: Bool = false
    ) {
        self.configuration = configuration
        self.hostManager = BlazeHostManager(baseURL: configuration.baseURL)
        self.customTransport = transport

        if let userAgentProvider {
            self.userAgentProvider = userAgentProvider
        } else if let uaConfig = configuration.userAgentConfiguration {
            self.userAgentProvider = BlazeUserAgentProvider(
                configuration: uaConfig,
                startMonitoring: startNetworkMonitor
            )
        } else {
            self.userAgentProvider = nil
        }

        let resolvedMetrics: any BlazeMetricsTracking = metricsTracker ?? BlazeMetricTracker(
            isEnabled: configuration.enableMetricsTracking,
            sinks: configuration.metricSinks
        )
        self.metrics = resolvedMetrics
        self.debouncer = BlazeDebouncer()

        let resolvedBreaker = circuitBreaker ?? configuration.circuitBreakerPolicy.map { BlazeCircuitBreaker(policy: $0) }
        let resolvedLimiter = rateLimiter ?? configuration.rateLimiterPolicy.map { BlazeRateLimiter(policy: $0) }
        self.circuitBreaker = resolvedBreaker
        self.rateLimiter = resolvedLimiter

        self.requestRegistry = BlazeRequestRegistry()
        self.coalescer = BlazeInFlightCoalescer()
        self.responseCache = responseCache ?? BlazeTwoTierResponseCache(
            memoryLimitBytes: configuration.responseCacheMemoryLimitBytes,
            diskLimitBytes: configuration.responseCacheDiskLimitBytes,
            namespace: configuration.responseCacheNamespace,
            encryptionKey: configuration.cacheEncryptionKey
        )
        self.jsonDecoder = jsonDecoder ?? BlazeJSONParser(
            useZippyJSON: configuration.useZippyJSON,
            options: configuration.jsonDecodingOptions
        )
        self.compressor = compressor ?? BlazeBrotliCompressor()

        var resolvedInterceptors: [any BlazeInterceptor] = []
        if configuration.enableInterceptorLogging {
            let outputs = configuration.logOutputs.isEmpty ? [BlazeOSLogOutput()] : configuration.logOutputs
            resolvedInterceptors.append(BlazeNetworkLogger(isEnabled: true, outputs: outputs))
        }
        resolvedInterceptors.append(contentsOf: configuration.interceptors)

        self.executor = BlazeResilientExecutor(
            baseURL: configuration.baseURL,
            exponentialBackoffPolicy: configuration.exponentialBackoffPolicy,
            networkRetryPolicy: configuration.networkRetryPolicy,
            overallTimeout: configuration.resourceTimeout,
            maxTotalRetries: configuration.maxTotalRetries,
            requestAdapters: configuration.requestAdapters,
            authRefreshHandler: configuration.authRefreshHandler,
            authCoordinator: BlazeAuthRefreshCoordinator(),
            circuitBreaker: resolvedBreaker,
            rateLimiter: resolvedLimiter,
            interceptors: resolvedInterceptors,
            redactedQueryParameters: configuration.redactedQueryParameters,
            metricsTracker: resolvedMetrics
        )

        let sessionConfig: URLSessionConfiguration
        if let bgID = configuration.backgroundSessionIdentifier, !bgID.isEmpty {
            let bgConfig = URLSessionConfiguration.background(withIdentifier: bgID)
            bgConfig.sharedContainerIdentifier = configuration.sharedContainerIdentifier
            sessionConfig = bgConfig
            self.isBackgroundSession = true
        } else {
            sessionConfig = URLSessionConfiguration.ephemeral
            self.isBackgroundSession = false
        }
        sessionConfig.timeoutIntervalForRequest = configuration.requestTimeout
        sessionConfig.timeoutIntervalForResource = configuration.resourceTimeout
        sessionConfig.waitsForConnectivity = configuration.waitsForConnectivity
        sessionConfig.allowsConstrainedNetworkAccess = configuration.allowsConstrainedNetworkAccess
        sessionConfig.allowsExpensiveNetworkAccess = configuration.allowsExpensiveNetworkAccess
        sessionConfig.allowsCellularAccess = configuration.allowsCellularAccess
        sessionConfig.httpMaximumConnectionsPerHost = max(1, configuration.httpMaximumConnectionsPerHost)
        sessionConfig.urlCache = nil
        sessionConfig.httpShouldSetCookies = false
        sessionConfig.httpCookieStorage = nil
        // Explicitly do NOT set httpAdditionalHeaders so session state can never bleed headers.
        sessionConfig.httpAdditionalHeaders = nil
        if let protocolClasses = configuration.protocolClasses {
            sessionConfig.protocolClasses = protocolClasses
        }

        let delegate = BlazeDefaultTrustDelegate(
            redirectPolicy: configuration.redirectPolicy,
            additionalSensitiveRedirectHeaders: configuration.additionalSensitiveRedirectHeaders,
            authenticationChallengeHandler: configuration.authenticationChallengeHandler,
            onBackgroundDownloadCompleted: configuration.onBackgroundDownloadCompleted
        )
        let delegateQueue = OperationQueue()
        delegateQueue.name = "com.blaze.api.urlsession"
        delegateQueue.qualityOfService = .utility
        delegateQueue.maxConcurrentOperationCount = 1

        self.trustDelegate = delegate
        self.session = URLSession(configuration: sessionConfig, delegate: delegate, delegateQueue: delegateQueue)

        if configuration.enableAutomaticMemoryWarningPurge {
            self.memoryPressureMonitor = BlazeMemoryPressureMonitor(enabled: true) { [weak self] reason in
                self?.purgeInMemoryAssets(reason: reason)
            }
        } else {
            self.memoryPressureMonitor = nil
        }
    }

    deinit {
        memoryPressureMonitor = nil
        session.invalidateAndCancel()
    }

    // MARK: - Memory / OOM Management & Background Events

    /// Purges all in-memory API caches and URLSession cached responses without discarding disk caches.
    /// Automatically called when `UIApplication.didReceiveMemoryWarningNotification` or kernel memory pressure fires.
    public func purgeInMemoryAssets(reason: BlazeMemoryPurgeReason = .manual) {
        responseCache.purgeInMemory()
        session.configuration.urlCache?.removeAllCachedResponses()
        let metricTracker = metrics
        Task.detached(priority: .utility) {
            await metricTracker.clear()
        }
        purgeCountLock.withLock { $0 += 1 }
        NotificationCenter.default.post(
            name: Self.didPurgeMemoryNotification,
            object: self,
            userInfo: ["reason": reason.rawValue]
        )
    }

    /// Clears both in-memory and persistent disk API caches.
    public func clearAllCaches() {
        purgeInMemoryAssets(reason: .manual)
        responseCache.clearAll()
    }

    public var memoryPurgeCount: Int {
        purgeCountLock.value
    }

    public var cachedResponseCount: Int {
        responseCache.inMemoryEntryCount
    }

    public var diskCachedResponseCount: Int {
        responseCache.diskEntryCount
    }

    /// Registers the system completion handler received in `handleEventsForBackgroundURLSession`.
    public func handleBackgroundSessionEvents(completionHandler: @escaping @Sendable () -> Void) {
        trustDelegate.setBackgroundCompletionHandler(completionHandler)
    }

    // MARK: - Runtime Host Switching

    public var currentBaseURL: URL {
        hostManager.currentBaseURL
    }

    public func updateHost(_ host: String, scheme: String? = nil, port: Int? = nil) throws {
        try hostManager.updateHost(host, scheme: scheme, port: port)
    }

    public func updateBaseURL(_ url: URL) {
        hostManager.updateBaseURL(url)
    }

    // MARK: - Execution, Cancellation & Debouncing

    /// Executes a `BlazeRequest` on a background executor respecting `executionPriority` and returns `BlazeResponse`.
    public func send<R: BlazeRequest>(_ request: R) async throws -> BlazeResponse<R.Response> {
        let handle = enqueue(request)
        return try await withTaskCancellationHandler {
            try await handle.value
        } onCancel: {
            handle.cancel()
        }
    }

    /// Convenience helper returning just the decoded model value.
    public func request<R: BlazeRequest>(_ request: R) async throws -> R.Response {
        try await send(request).value
    }

    /// Enqueues a `BlazeRequest` and returns a cancellable `BlazeRequestHandle` with progress stream.
    public func enqueue<R: BlazeRequest>(_ request: R) -> BlazeRequestHandle<R.Response> {
        let requestID = UUID()
        let priority = request.executionPriority ?? configuration.defaultPriority
        let cancellationKey = request.cancellationKey

        let progressLock = BlazeLock<AsyncStream<BlazeTransferProgress>.Continuation?>(nil)
        let progressStream = AsyncStream<BlazeTransferProgress>(bufferingPolicy: .bufferingNewest(64)) { continuation in
            progressLock.setValue(continuation)
            continuation.onTermination = { _ in
                progressLock.setValue(nil)
            }
        }

        let cancelToken = BlazeCancelToken()
        requestRegistry.register(id: requestID, key: cancellationKey) {
            cancelToken.cancel()
        }

        let task = Task.detached(priority: priority.taskPriority) { [self] () -> BlazeResponse<R.Response> in
            defer {
                progressLock.value?.finish()
                self.requestRegistry.unregister(id: requestID)
            }

            if cancelToken.isCancelled {
                throw BlazeError.cancelled
            }
            try Task.checkCancellation()

            let emitProgress: @Sendable (BlazeTransferProgress) -> Void = { progress in
                progressLock.value?.yield(progress)
            }

            if self.configuration.enableRequestCoalescing, request.method == .get, request.body == nil {
                let coalescingKey = try await self.resolveCoalescingKey(for: request, requestID: requestID)
                return try await self.coalescer.run(
                    key: coalescingKey,
                    priority: priority.taskPriority,
                    onProgress: emitProgress
                ) { coalescedProgress in
                    try await self.performRequest(
                        request,
                        requestID: requestID,
                        priority: priority,
                        progressHandler: coalescedProgress
                    )
                }
            }

            return try await self.performRequest(
                request,
                requestID: requestID,
                priority: priority,
                progressHandler: emitProgress
            )
        }

        cancelToken.attach {
            task.cancel()
        }

        return BlazeRequestHandle(
            requestID: requestID,
            cancellationKey: cancellationKey,
            task: task,
            progress: progressStream,
            onCancel: { [weak self] in
                cancelToken.cancel()
                self?.requestRegistry.unregister(id: requestID)
            }
        )
    }

    /// Debounces rapid API requests sharing the same `key` (or request `cancellationKey`/`path`).
    /// Only the final request after `duration` of inactivity hits the network; superseded calls throw `BlazeError.cancelled`.
    public func sendDebounced<R: BlazeRequest>(
        _ request: R,
        key: String? = nil,
        duration: Duration? = nil,
        cancelInFlight: Bool = true
    ) async throws -> BlazeResponse<R.Response> {
        let resolvedKey = key ?? request.cancellationKey ?? "\(request.method.rawValue):\(request.path)"
        let resolvedDuration = duration ?? request.debounceInterval ?? configuration.defaultDebounceInterval
        return try await debouncer.debounce(
            key: resolvedKey,
            duration: resolvedDuration,
            cancelInFlight: cancelInFlight
        ) { [self] in
            try await self.send(request)
        }
    }

    /// Cancels a specific active request by its `requestID`.
    @discardableResult
    public func cancelRequest(id: UUID) -> Bool {
        requestRegistry.cancel(id: id)
    }

    /// Cancels all active requests matching `cancellationKey` and any pending debounced tasks for that key.
    @discardableResult
    public func cancelRequests(withKey key: String) async -> Int {
        await debouncer.cancel(key: key)
        return requestRegistry.cancel(key: key)
    }

    /// Cancels all in-flight API requests and pending debounced operations.
    @discardableResult
    public func cancelAllRequests() async -> Int {
        await debouncer.cancelAll()
        return requestRegistry.cancelAll()
    }

    /// Records UI rendering time for an earlier request's `requestID` when metrics tracking is enabled.
    @discardableResult
    public func recordRenderingTime(requestID: UUID, durationMs: Double) async -> BlazeAPIMetric? {
        await metrics.recordRenderingTime(requestID: requestID, durationMs: durationMs)
    }

    /// Measures rendering work for `requestID` on the caller's actor isolation and attaches `renderingTimeMs` to the stored metric.
    @discardableResult
    public func measureRender<T>(
        requestID: UUID,
        isolation: isolated (any Actor)? = #isolation,
        work: () throws -> T
    ) async rethrows -> T {
        let start = ContinuousClock.now
        let value = try work()
        let ms = start.duration(to: .now).milliseconds
        _ = await metrics.recordRenderingTime(requestID: requestID, durationMs: ms)
        return value
    }

    /// Builds an isolated `URLRequest` for inspection or execution (headers are strictly scoped to this request).
    public func buildURLRequest<R: BlazeRequest>(
        _ request: R,
        includeEncodedBody: Bool = true,
        defaultAcceptHeader: String = "application/json"
    ) throws -> URLRequest {
        if !request.method.allowsRequestBody && request.body != nil {
            throw BlazeError.encodingFailed("HTTP \(request.method.rawValue) requests must not carry a request body.")
        }

        let targetURL = try resolveURL(for: request)

        var urlRequest = URLRequest(
            url: targetURL,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: request.timeoutInterval ?? configuration.requestTimeout
        )
        urlRequest.httpMethod = request.method.rawValue
        urlRequest.assumesHTTP3Capable = BlazeRuntimeSupport.resolvesHTTP3Capable(
            enableHTTP3: configuration.enableHTTP3,
            disableHTTP3OnSimulator: configuration.disableHTTP3OnSimulator,
            protocolClasses: configuration.protocolClasses
        )

        // Strict per-request header isolation: merge defaults -> common -> request headers into a fresh value-type copy.
        var isolatedHeaders = configuration.commonHeaders
        if configuration.enableBrotliResponseDecompression, isolatedHeaders["Accept-Encoding"] == nil {
            isolatedHeaders.set("Accept-Encoding", value: "\(compressor.contentEncodingToken), gzip, deflate")
        }
        if let userAgentProvider, isolatedHeaders["User-Agent"] == nil {
            isolatedHeaders.set("User-Agent", value: userAgentProvider.userAgentString())
        }
        if isolatedHeaders["Accept"] == nil {
            isolatedHeaders.set("Accept", value: defaultAcceptHeader)
        }

        if let idempotencyKey = request.idempotencyKey, !idempotencyKey.isEmpty {
            isolatedHeaders.set("Idempotency-Key", value: idempotencyKey)
        }

        // Request-specific headers take highest precedence without touching configuration.commonHeaders.
        isolatedHeaders = isolatedHeaders.merging(request.headers)

        if let body = request.body {
            let encoder = request.contentType.makeEncoder()
            if includeEncodedBody {
                let rawEncoded = try encoder.encode(body)
                let shouldCompress = request.compressBody ?? configuration.enableBrotliRequestBodyCompression
                if shouldCompress && !rawEncoded.isEmpty {
                    urlRequest.httpBody = try compressor.compress(rawEncoded)
                    if isolatedHeaders["Content-Encoding"] == nil {
                        isolatedHeaders.set("Content-Encoding", value: compressor.contentEncodingToken)
                    }
                } else {
                    urlRequest.httpBody = rawEncoded
                }
            }
            if request.headers["Content-Type"] == nil {
                isolatedHeaders.set("Content-Type", value: encoder.contentTypeHeader)
            }
        }

        isolatedHeaders.apply(to: &urlRequest)
        return urlRequest
    }

    // MARK: - Internal Pipeline

    private func resolveURL<R: BlazeRequest>(for request: R) throws -> URL {
        let resolvedBaseURL = try hostManager.resolveBaseURL(
            baseURLOverride: request.baseURLOverride,
            hostOverride: request.hostOverride
        )
        return try request.query.buildURL(baseURL: resolvedBaseURL, relativePath: request.path)
    }

    private func resolveCoalescingKey<R: BlazeRequest>(for request: R, requestID: UUID) async throws -> String {
        if !executor.requestAdapters.isEmpty {
            let baseRequest = try buildURLRequest(request, includeEncodedBody: false)
            let adapted = try await executor.adaptRequest(
                baseRequest,
                requestID: requestID,
                method: request.method,
                attempt: 0
            )
            let endpoint = BlazeRuntimeSupport.targetEndpoint(for: adapted, fallbackBaseURL: configuration.baseURL)
            let adaptedHeaders = BlazeHeaderExtractor.extract(from: adapted.allHTTPHeaderFields)
            return cacheKey(for: request, resolvedURL: endpoint.url, effectiveHeaders: adaptedHeaders)
        }
        let targetURL = try resolveURL(for: request)
        return cacheKey(for: request, resolvedURL: targetURL)
    }

    internal func cacheKey<R: BlazeRequest>(
        for request: R,
        resolvedURL: URL,
        effectiveHeaders: BlazeHeaders? = nil
    ) -> String {
        let mergedHeaders = effectiveHeaders ?? configuration.commonHeaders.merging(request.headers)
        let headerPart = mergedHeaders.sortedPairs
            .map { "\($0.name.lowercased())=\($0.value)" }
            .joined(separator: ";")
        let responseTypeName = String(reflecting: R.Response.self)
        let scope = request.cacheScope ?? ""
        return "\(request.method.rawValue)|\(resolvedURL.absoluteString)|\(responseTypeName)|\(scope)|\(headerPart)"
    }

    private func performRequest<R: BlazeRequest>(
        _ request: R,
        requestID: UUID,
        priority: BlazeExecutionPriority,
        progressHandler: @escaping @Sendable (BlazeTransferProgress) -> Void
    ) async throws -> BlazeResponse<R.Response> {
        let initStart = ContinuousClock.now
        let effectiveCachePolicy = (request.method == .get && request.body == nil)
            ? (request.cachePolicy ?? configuration.defaultCachePolicy)
            : .networkOnly

        let baseURLRequest: URLRequest
        let resolvedCacheKey: String?
        do {
            baseURLRequest = try buildURLRequest(request)
            if effectiveCachePolicy != .networkOnly {
                if !executor.requestAdapters.isEmpty {
                    let adapted = try await executor.adaptRequest(
                        baseURLRequest,
                        requestID: requestID,
                        method: request.method,
                        attempt: 0
                    )
                    let endpoint = BlazeRuntimeSupport.targetEndpoint(for: adapted, fallbackBaseURL: configuration.baseURL)
                    let adaptedHeaders = BlazeHeaderExtractor.extract(from: adapted.allHTTPHeaderFields)
                    resolvedCacheKey = cacheKey(for: request, resolvedURL: endpoint.url, effectiveHeaders: adaptedHeaders)
                } else {
                    let endpoint = BlazeRuntimeSupport.targetEndpoint(for: baseURLRequest, fallbackBaseURL: configuration.baseURL)
                    let baseHeaders = BlazeHeaderExtractor.extract(from: baseURLRequest.allHTTPHeaderFields)
                    resolvedCacheKey = cacheKey(for: request, resolvedURL: endpoint.url, effectiveHeaders: baseHeaders)
                }
            } else {
                resolvedCacheKey = nil
            }
        } catch {
            let classified = BlazeError.classify(error)
            let initMs = initStart.duration(to: .now).milliseconds
            let fallbackEndpoint = BlazeRuntimeSupport.targetEndpoint(for: nil, fallbackBaseURL: configuration.baseURL)
            let context = BlazeInterceptorRequestContext(
                requestID: requestID,
                method: request.method,
                url: fallbackEndpoint.url,
                headers: request.headers,
                attempt: 0,
                redactedQueryKeys: configuration.redactedQueryParameters
            )
            await executor.recordFailure(
                context: context,
                error: classified,
                initMs: initMs,
                networkMs: 0,
                backoffWaitMs: 0,
                parsingMs: 0,
                retryCount: 0,
                transport: nil,
                host: fallbackEndpoint.host,
                path: request.path,
                method: request.method
            )
            throw classified
        }

        let initMs = initStart.duration(to: .now).milliseconds

        // Fast-path RAM -> Disk cache hit respecting client & HTTP Cache-Control max-age / no-cache
        if let resolvedCacheKey,
           case .returnCacheDataElseLoad(let maxAge) = effectiveCachePolicy,
           let cached = responseCache.entry(for: resolvedCacheKey),
           Self.isCacheEntryFresh(cached, clientMaxAge: maxAge) {
            let decoded = try decodePayload(
                R.Response.self,
                data: cached.data,
                statusCode: cached.statusCode,
                options: request.jsonDecodingOptions
            )
            let recordedMetric: BlazeAPIMetric?
            if await metrics.isEnabled {
                let endpoint = BlazeRuntimeSupport.targetEndpoint(for: baseURLRequest, fallbackBaseURL: configuration.baseURL)
                let cacheMetric = BlazeAPIMetric(
                    requestID: requestID,
                    method: request.method,
                    host: endpoint.host,
                    path: endpoint.path,
                    statusCode: cached.statusCode,
                    outcome: .success,
                    initTimeMs: initMs,
                    networkTimeMs: 0,
                    backoffWaitTimeMs: 0,
                    parsingTimeMs: decoded.parsingMs,
                    isCacheHit: true,
                    retryCount: 0,
                    transport: nil
                )
                await metrics.record(cacheMetric)
                recordedMetric = cacheMetric
            } else {
                recordedMetric = nil
            }
            return BlazeResponse(
                requestID: requestID,
                value: decoded.value,
                statusCode: cached.statusCode,
                headers: cached.headers,
                url: cached.url,
                metric: recordedMetric
            )
        }

        return try await executePipeline(
            request: request,
            baseURLRequest: baseURLRequest,
            requestID: requestID,
            initMs: initMs,
            cacheKey: resolvedCacheKey,
            cachePolicy: effectiveCachePolicy,
            transportCall: { adapted in
                if let customTransport = self.customTransport {
                    return try await customTransport.executeDataTask(
                        adapted,
                        priority: priority,
                        progressHandler: progressHandler
                    )
                }
                return try await self.executeDataTask(adapted, priority: priority, progressHandler: progressHandler)
            }
        )
    }

    internal func executePipeline<R: BlazeRequest>(
        request: R,
        baseURLRequest: URLRequest,
        requestID: UUID,
        initMs: Double,
        cacheKey: String?,
        cachePolicy: BlazeAPICachePolicy,
        allow304Override: Bool? = nil,
        transportCall: @escaping @Sendable (URLRequest) async throws -> (data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?)
    ) async throws -> BlazeResponse<R.Response> {
        var outboundRequest = baseURLRequest
        let cachedForRevalidation = (cachePolicy == .revalidateETag)
            ? cacheKey.flatMap { responseCache.entry(for: $0) }
            : nil

        if let cachedForRevalidation {
            if let etag = cachedForRevalidation.etag, !etag.isEmpty {
                outboundRequest.setValue(etag, forHTTPHeaderField: "If-None-Match")
            } else if let lastModified = cachedForRevalidation.lastModified, !lastModified.isEmpty {
                outboundRequest.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
            }
        }

        let result: BlazeResilientResult<(Data, URL?)>
        do {
            result = try await executor.execute(
                requestID: requestID,
                method: request.method,
                baseRequest: outboundRequest,
                allowsRetry: request.allowsRetry,
                allow304: allow304Override ?? (cachedForRevalidation != nil),
                captureBackendErrorBody: configuration.captureBackendErrorBody
            ) { adapted in
                let execution = try await transportCall(adapted)
                let responseHeaders = BlazeHeaderExtractor.extract(from: execution.response)
                if (200..<300).contains(execution.response.statusCode) {
                    return .success(
                        (execution.data, execution.response.url),
                        statusCode: execution.response.statusCode,
                        headers: responseHeaders,
                        metrics: execution.metrics
                    )
                }
                return .httpStatus(
                    statusCode: execution.response.statusCode,
                    headers: responseHeaders,
                    bodyData: execution.data,
                    metrics: execution.metrics
                )
            }
        } catch let failure as BlazeResilientFailure {
            await executor.recordFailure(
                context: failure.context,
                error: failure.error,
                initMs: initMs,
                networkMs: failure.networkTimeMs,
                backoffWaitMs: failure.backoffWaitTimeMs,
                parsingMs: 0,
                retryCount: failure.retryCount,
                transport: failure.transport,
                host: failure.host,
                path: failure.path,
                method: request.method
            )
            throw failure.error
        } catch {
            throw BlazeError.classify(error)
        }

        let endpoint = BlazeRuntimeSupport.targetEndpoint(for: outboundRequest, fallbackBaseURL: configuration.baseURL)
        let host = endpoint.host
        let path = endpoint.path

        do {
            switch result.resolution {
            case .notModified:
                guard let cached = cachedForRevalidation else {
                    throw BlazeError.invalidResponse
                }
                let decoded = try decodePayload(
                    R.Response.self,
                    data: cached.data,
                    statusCode: cached.statusCode,
                    options: request.jsonDecodingOptions
                )
                let mergedHeaders = cached.headers.merging(result.headers)
                if cacheKey != nil,
                   !Self.shouldSkipCacheStorage(headers: mergedHeaders, statusCode: cached.statusCode, policy: cachePolicy) {
                    let storeKey = self.cacheKey(
                        for: request,
                        resolvedURL: result.finalURL,
                        effectiveHeaders: result.finalHeaders
                    )
                    responseCache.store(
                        BlazeCachedAPIResponse(
                            data: cached.data,
                            statusCode: cached.statusCode,
                            headers: mergedHeaders,
                            url: cached.url,
                            cachedAt: Date(),
                            etag: result.headers["ETag"] ?? cached.etag,
                            lastModified: result.headers["Last-Modified"] ?? cached.lastModified
                        ),
                        for: storeKey
                    )
                }
                let metric = await executor.recordSuccess(
                    requestID: requestID,
                    method: request.method,
                    host: host,
                    path: path,
                    statusCode: 304,
                    initMs: initMs,
                    networkMs: result.networkTimeMs,
                    backoffWaitMs: result.backoffWaitTimeMs,
                    parsingMs: decoded.parsingMs,
                    retryCount: result.retryCount,
                    transport: result.transport,
                    context: result.lastContext
                )
                return BlazeResponse(
                    requestID: requestID,
                    value: decoded.value,
                    statusCode: cached.statusCode,
                    headers: mergedHeaders,
                    url: cached.url,
                    metric: metric
                )

            case .success(let (rawData, responseURL)):
                if let maxBytes = configuration.maxResponseBodyBytes, rawData.count > maxBytes {
                    throw BlazeError.decodingFailed("Response body exceeded limit of \(maxBytes) bytes.")
                }
                let wasDecodedByTransport = Self.wasResponseDecodedByTransport(
                    result.rawMetrics,
                    deliveredByteCount: rawData.count
                )
                let decompressedData: Data
                if configuration.enableBrotliResponseDecompression {
                    decompressedData = try compressor.decompressIfNeeded(
                        rawData,
                        contentEncoding: result.headers["Content-Encoding"],
                        wasDecodedByTransport: wasDecodedByTransport
                    )
                    if let maxBytes = configuration.maxResponseBodyBytes, decompressedData.count > maxBytes {
                        throw BlazeError.decodingFailed("Decompressed response body exceeded limit of \(maxBytes) bytes.")
                    }
                } else {
                    decompressedData = rawData
                }

                if cacheKey != nil,
                   cachePolicy != .networkOnly,
                   !Self.shouldSkipCacheStorage(headers: result.headers, statusCode: result.statusCode, policy: cachePolicy) {
                    let storeKey = self.cacheKey(
                        for: request,
                        resolvedURL: result.finalURL,
                        effectiveHeaders: result.finalHeaders
                    )
                    responseCache.store(
                        BlazeCachedAPIResponse(
                            data: decompressedData,
                            statusCode: result.statusCode,
                            headers: result.headers,
                            url: responseURL,
                            cachedAt: Date(),
                            etag: result.headers["ETag"],
                            lastModified: result.headers["Last-Modified"]
                        ),
                        for: storeKey
                    )
                }

                let decoded = try decodePayload(
                    R.Response.self,
                    data: decompressedData,
                    statusCode: result.statusCode,
                    options: request.jsonDecodingOptions
                )

                let metric = await executor.recordSuccess(
                    requestID: requestID,
                    method: request.method,
                    host: host,
                    path: path,
                    statusCode: result.statusCode,
                    initMs: initMs,
                    networkMs: result.networkTimeMs,
                    backoffWaitMs: result.backoffWaitTimeMs,
                    parsingMs: decoded.parsingMs,
                    retryCount: result.retryCount,
                    transport: result.transport,
                    context: result.lastContext
                )

                return BlazeResponse(
                    requestID: requestID,
                    value: decoded.value,
                    statusCode: result.statusCode,
                    headers: result.headers,
                    url: responseURL,
                    metric: metric
                )
            }
        } catch {
            let classified = BlazeError.classify(error)
            await executor.recordFailure(
                context: result.lastContext,
                error: classified,
                initMs: initMs,
                networkMs: result.networkTimeMs,
                backoffWaitMs: result.backoffWaitTimeMs,
                parsingMs: 0,
                retryCount: result.retryCount,
                transport: result.transport,
                host: host,
                path: path,
                method: request.method
            )
            throw classified
        }
    }

    private func decodePayload<T: Decodable>(
        _ type: T.Type,
        data: Data,
        statusCode: Int,
        options: BlazeJSONDecodingOptions?
    ) throws -> (value: T, parsingMs: Double) {
        if type == BlazeEmptyResponse.self && (data.isEmpty || statusCode == 204 || statusCode == 205) {
            return (BlazeEmptyResponse() as! T, 0)
        }
        let parseStart = ContinuousClock.now
        let activeDecoder: any BlazeJSONDecoding
        if let options, let parser = jsonDecoder as? BlazeJSONParser {
            activeDecoder = parser.with(options: options)
        } else {
            activeDecoder = jsonDecoder
        }
        let value = try activeDecoder.decode(type, from: data)
        let parsingMs = parseStart.duration(to: .now).milliseconds
        return (value, parsingMs)
    }

    private static func cacheDirectives(from headers: BlazeHeaders) -> [String] {
        guard let raw = headers["Cache-Control"] else { return [] }
        return raw
            .lowercased()
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private static func serverMaxAge(from directives: [String]) -> TimeInterval? {
        for directive in directives where directive.hasPrefix("max-age=") {
            if let seconds = TimeInterval(directive.dropFirst("max-age=".count)) {
                return max(0, seconds)
            }
        }
        return nil
    }

    internal static func shouldSkipCacheStorage(
        headers: BlazeHeaders,
        statusCode: Int = 200,
        policy: BlazeAPICachePolicy
    ) -> Bool {
        guard statusCode == 200 || statusCode == 203 else {
            return true
        }
        if let vary = headers["Vary"],
           vary.split(separator: ",").contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines) == "*" }) {
            return true
        }
        let directives = cacheDirectives(from: headers)
        if directives.contains("no-store") {
            return true
        }
        if directives.contains("no-cache") || serverMaxAge(from: directives) == 0 {
            return policy != .revalidateETag
        }
        if directives.isEmpty,
           let pragma = headers["Pragma"]?.lowercased(),
           pragma.contains("no-cache") {
            return policy != .revalidateETag
        }
        return false
    }

    private static func isCacheEntryFresh(_ cached: BlazeCachedAPIResponse, clientMaxAge: TimeInterval?) -> Bool {
        let directives = cacheDirectives(from: cached.headers)
        if directives.contains("no-store") || directives.contains("no-cache") {
            return false
        }
        if directives.isEmpty,
           let pragma = cached.headers["Pragma"]?.lowercased(),
           pragma.contains("no-cache") {
            return false
        }
        let headerMaxAge = serverMaxAge(from: directives)
        if headerMaxAge == 0 {
            return false
        }
        let age = Date().timeIntervalSince(cached.cachedAt)
        if let clientMaxAge, age > clientMaxAge {
            return false
        }
        if let headerMaxAge, age > headerMaxAge {
            return false
        }
        return true
    }

    internal static func wasResponseDecodedByTransport(
        _ metrics: URLSessionTaskMetrics?,
        deliveredByteCount: Int
    ) -> Bool {
        guard let metrics else { return false }
        let lastTx = metrics.transactionMetrics.last { $0.resourceFetchType == .networkLoad }
            ?? metrics.transactionMetrics.last
        guard let tx = lastTx else { return false }
        return tx.networkProtocolName != nil &&
            tx.countOfResponseBodyBytesReceived > 0 &&
            tx.countOfResponseBodyBytesAfterDecoding > 0 &&
            tx.countOfResponseBodyBytesAfterDecoding != tx.countOfResponseBodyBytesReceived &&
            tx.countOfResponseBodyBytesAfterDecoding == Int64(deliveredByteCount)
    }
}
