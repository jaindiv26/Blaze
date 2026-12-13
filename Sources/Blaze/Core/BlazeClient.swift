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
    private let staleRefreshKeys = BlazeLock<Set<String>>([])
    private var memoryPressureMonitor: BlazeMemoryPressureMonitor?
    private let purgeCountLock = BlazeLock(0)
    internal let jsonDecoder: any BlazeJSONDecoding
    private let compressor: any BlazePayloadCompressing
    private let customTransport: (any BlazeNetworkTransport)?
    internal let session: URLSession
    internal let trustDelegate: BlazeDefaultTrustDelegate
    internal let executor: BlazeResilientExecutor
    private let http3CooldownUntilByHost = BlazeLock<[String: ContinuousClock.Instant]>([:])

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
            authCoordinator: configuration.sharedAuthCoordinator ?? BlazeAuthRefreshCoordinator(),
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
        if #available(iOS 26.1, *) {
            sessionConfig.allowsUltraConstrainedNetworkAccess = configuration.allowsUltraConstrainedNetworkAccess
        }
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
        configuration.urlSessionConfigurationModifier?(sessionConfig)

        let delegate = BlazeDefaultTrustDelegate(
            redirectPolicy: configuration.redirectPolicy,
            redirectHandler: configuration.redirectHandler,
            additionalSensitiveRedirectHeaders: configuration.additionalSensitiveRedirectHeaders,
            authenticationChallengeHandler: configuration.authenticationChallengeHandler,
            onBackgroundDownloadCompleted: configuration.onBackgroundDownloadCompleted,
            captureBackendErrorBody: configuration.captureBackendErrorBody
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

        let tempDirectory = FileManager.default.temporaryDirectory
        DispatchQueue.global(qos: .utility).async {
            _ = Self.cleanupStaleTemporaryUploadFiles(olderThan: 3600, in: tempDirectory)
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
        let metricTracker = metrics
        Task(priority: .utility) {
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

    /// Executes a `BlazeRequest` and returns the raw (decompressed) response bytes without JSON decoding.
    public func requestData<R: BlazeRequest>(_ request: R) async throws -> BlazeResponse<Data> {
        let handle = enqueueTyped(request) { data, _ in
            (data, 0)
        }
        return try await withTaskCancellationHandler {
            try await handle.value
        } onCancel: {
            handle.cancel()
        }
    }

    /// Executes a `BlazeRequest` and returns the decompressed response body decoded as a `String`.
    public func requestString<R: BlazeRequest>(
        _ request: R,
        encoding: String.Encoding = .utf8
    ) async throws -> BlazeResponse<String> {
        let handle = enqueueTyped(request) { data, _ in
            guard let decoded = String(data: data, encoding: encoding) else {
                throw BlazeError.decodingFailed("Unable to decode response payload using encoding \(encoding.description).")
            }
            return (decoded, 0)
        }
        return try await withTaskCancellationHandler {
            try await handle.value
        } onCancel: {
            handle.cancel()
        }
    }

    /// Builds a copy-pasteable `curl` command representing `request`, redacting sensitive headers & query parameters.
    public func cURLDescription<R: BlazeRequest>(
        for request: R,
        includeBody: Bool = false
    ) throws -> String {
        let urlRequest = try buildURLRequest(request)
        return urlRequest.cURLDescription(
            redactingQueryKeys: configuration.redactedQueryParameters,
            includeBody: includeBody
        )
    }

    /// Async variant of `cURLDescription(for:includeBody:)` that offloads body serialization onto `BlazeRuntimeSupport.offloadCPU`.
    public func cURLDescriptionAsync<R: BlazeRequest>(
        for request: R,
        includeBody: Bool = false
    ) async throws -> String {
        let redactedKeys = configuration.redactedQueryParameters
        let urlRequest = try await BlazeRuntimeSupport.offloadCPU {
            try self.buildURLRequest(request)
        }
        return urlRequest.cURLDescription(
            redactingQueryKeys: redactedKeys,
            includeBody: includeBody
        )
    }

    /// Enqueues a `BlazeRequest` and returns a cancellable `BlazeRequestHandle` with progress stream.
    public func enqueue<R: BlazeRequest>(_ request: R) -> BlazeRequestHandle<R.Response> {
        let options = request.jsonDecodingOptions
        return enqueueTyped(request) { [weak self] data, statusCode in
            guard let self else { throw BlazeError.cancelled }
            return try self.decodePayload(
                R.Response.self,
                data: data,
                statusCode: statusCode,
                options: options
            )
        }
    }

    private func enqueueTyped<R: BlazeRequest, Value: Sendable>(
        _ request: R,
        decodeBody: @escaping @Sendable (Data, Int) throws -> (value: Value, parsingMs: Double)
    ) -> BlazeRequestHandle<Value> {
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

        let task = Task(priority: priority.taskPriority) { [weak self] () -> BlazeResponse<Value> in
            guard let self else { throw BlazeError.cancelled }
            defer {
                progressLock.value?.finish()
                self.requestRegistry.unregister(id: requestID)
            }

            if cancelToken.isCancelled {
                await self.recordCancelledMetricIfUnrecorded(for: request, requestID: requestID)
                throw BlazeError.cancelled
            }
            do {
                try Task.checkCancellation()
            } catch {
                await self.recordCancelledMetricIfUnrecorded(for: request, requestID: requestID)
                throw BlazeError.cancelled
            }

            let emitProgress: @Sendable (BlazeTransferProgress) -> Void = { progress in
                progressLock.value?.yield(progress)
            }

            do {
                if self.configuration.enableRequestCoalescing, request.method == .get, request.body == nil {
                    let prepared = try await self.prepareCoalescedRequest(for: request, requestID: requestID)
                    let sharedResponse = try await self.coalescer.run(
                        key: prepared.coalescingKey,
                        priority: priority.taskPriority,
                        onProgress: emitProgress
                    ) { coalescedProgress in
                        try await self.performRawRequest(
                            request,
                            requestID: requestID,
                            priority: priority,
                            preparedBaseRequest: prepared.baseURLRequest,
                            preparedAdaptedRequest: prepared.adaptedRequest,
                            shouldRecordMetric: { !cancelToken.isCancelled },
                            progressHandler: coalescedProgress,
                            decodeBody: decodeBody
                        )
                    }
                    if sharedResponse.requestID == requestID {
                        return sharedResponse
                    }
                    let followerMetric: BlazeAPIMetric?
                    if await self.metrics.isEnabled, let leaderMetric = sharedResponse.metric {
                        let cloned = BlazeAPIMetric(
                            requestID: requestID,
                            method: leaderMetric.method,
                            host: leaderMetric.host,
                            path: leaderMetric.path,
                            statusCode: leaderMetric.statusCode,
                            outcome: leaderMetric.outcome,
                            initTimeMs: leaderMetric.initTimeMs,
                            networkTimeMs: leaderMetric.networkTimeMs,
                            backoffWaitTimeMs: leaderMetric.backoffWaitTimeMs,
                            parsingTimeMs: leaderMetric.parsingTimeMs,
                            renderingTimeMs: nil,
                            isCacheHit: leaderMetric.isCacheHit,
                            retryCount: leaderMetric.retryCount,
                            transport: leaderMetric.transport,
                            timestamp: Date()
                        )
                        await self.metrics.record(cloned)
                        followerMetric = cloned
                    } else {
                        followerMetric = sharedResponse.metric
                    }
                    return BlazeResponse(
                        requestID: requestID,
                        value: sharedResponse.value,
                        statusCode: sharedResponse.statusCode,
                        headers: sharedResponse.headers,
                        url: sharedResponse.url,
                        metric: followerMetric
                    )
                }

                return try await self.performRawRequest(
                    request,
                    requestID: requestID,
                    priority: priority,
                    progressHandler: emitProgress,
                    decodeBody: decodeBody
                )
            } catch {
                let classified = BlazeError.classify(error)
                if classified == .cancelled {
                    await self.recordCancelledMetricIfUnrecorded(for: request, requestID: requestID)
                }
                throw classified
            }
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

    private func recordCancelledMetricIfUnrecorded<R: BlazeRequest>(for request: R, requestID: UUID) async {
        guard await metrics.isEnabled else { return }
        guard await metrics.metric(for: requestID) == nil else { return }
        let endpoint = (try? resolveURL(for: request)) ?? configuration.baseURL
        let metric = BlazeAPIMetric(
            requestID: requestID,
            method: request.method,
            host: endpoint.host ?? "",
            path: endpoint.path.isEmpty ? request.path : endpoint.path,
            statusCode: nil,
            outcome: .failure(.cancelled),
            initTimeMs: 0,
            networkTimeMs: 0,
            backoffWaitTimeMs: 0,
            parsingTimeMs: 0,
            retryCount: 0,
            transport: nil
        )
        await metrics.record(metric)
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
        let runtimeHTTP3Enabled = BlazeRuntimeSupport.resolvesHTTP3Capable(
            enableHTTP3: configuration.enableHTTP3,
            disableHTTP3OnSimulator: configuration.disableHTTP3OnSimulator,
            protocolClasses: configuration.protocolClasses
        )
        urlRequest.assumesHTTP3Capable = runtimeHTTP3Enabled && isHTTP3Allowed(forHost: targetURL.host)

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

    private func isHTTP3Allowed(forHost host: String?) -> Bool {
        guard let host = host?.lowercased(), !host.isEmpty else { return true }
        let now = ContinuousClock.now
        return http3CooldownUntilByHost.withLock { map in
            guard let expiry = map[host] else { return true }
            if now >= expiry {
                map.removeValue(forKey: host)
                return true
            }
            return false
        }
    }

    private func recordHTTP3FallbackCooldown(forHost host: String?) {
        let cooldown = configuration.http3FallbackCooldown
        guard cooldown > 0, let host = host?.lowercased(), !host.isEmpty else { return }
        let now = ContinuousClock.now
        let expiry = now + .seconds(cooldown)
        http3CooldownUntilByHost.withLock { map in
            if map.count >= 64 {
                map = map.filter { now < $0.value }
            }
            map[host] = expiry
        }
    }

    private static func shouldTriggerHTTP3Fallback(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .timedOut,
             .cannotFindHost,
             .cannotConnectToHost,
             .networkConnectionLost,
             .dnsLookupFailed,
             .secureConnectionFailed,
             .cannotLoadFromNetwork:
            return true
        default:
            return false
        }
    }

    private static func isRequestIdempotentForHTTP3Fallback(_ request: URLRequest) -> Bool {
        let methodString = (request.httpMethod ?? "GET").uppercased()
        if let method = BlazeHTTPMethod(rawValue: methodString), method.isIdempotent {
            return true
        }
        if let idempotencyKey = request.value(forHTTPHeaderField: "Idempotency-Key"), !idempotencyKey.isEmpty {
            return true
        }
        if let xIdempotencyKey = request.value(forHTTPHeaderField: "X-Idempotency-Key"), !xIdempotencyKey.isEmpty {
            return true
        }
        return false
    }

    internal func performWithHTTP3Fallback<T: Sendable>(
        _ adapted: URLRequest,
        operation: @escaping @Sendable (URLRequest) async throws -> T
    ) async throws -> T {
        do {
            return try await operation(adapted)
        } catch {
            guard adapted.assumesHTTP3Capable,
                  Self.isRequestIdempotentForHTTP3Fallback(adapted),
                  Self.shouldTriggerHTTP3Fallback(error) else {
                throw error
            }
            recordHTTP3FallbackCooldown(forHost: adapted.url?.host)
            var fallbackRequest = adapted
            fallbackRequest.assumesHTTP3Capable = false
            return try await operation(fallbackRequest)
        }
    }

    private func executeDataTaskWithHTTP3Fallback(
        _ adapted: URLRequest,
        priority: BlazeExecutionPriority,
        redirectPolicy: BlazeRedirectPolicy?,
        progressHandler: @escaping @Sendable (BlazeTransferProgress) -> Void
    ) async throws -> (data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?) {
        try await performWithHTTP3Fallback(adapted) { request in
            if let customTransport = self.customTransport {
                return try await customTransport.executeDataTask(
                    request,
                    priority: priority,
                    progressHandler: progressHandler
                )
            }
            return try await self.executeDataTask(
                request,
                priority: priority,
                redirectPolicy: redirectPolicy,
                progressHandler: progressHandler
            )
        }
    }

    private func resolveURL<R: BlazeRequest>(for request: R) throws -> URL {
        let resolvedBaseURL = try hostManager.resolveBaseURL(
            baseURLOverride: request.baseURLOverride,
            hostOverride: request.hostOverride
        )
        return try request.query.buildURL(baseURL: resolvedBaseURL, relativePath: request.path)
    }

    private func prepareCoalescedRequest<R: BlazeRequest>(
        for request: R,
        requestID: UUID
    ) async throws -> (coalescingKey: String, baseURLRequest: URLRequest, adaptedRequest: URLRequest?) {
        let baseURLRequest = try buildURLRequest(request, includeEncodedBody: false)
        let adaptedRequest: URLRequest?
        let baseKey: String
        if !executor.requestAdapters.isEmpty || !request.requestAdapters.isEmpty {
            let adapted = try await executor.adaptRequest(
                baseURLRequest,
                requestID: requestID,
                method: request.method,
                attempt: 0,
                additionalAdapters: request.requestAdapters
            )
            adaptedRequest = adapted
            let endpoint = BlazeRuntimeSupport.targetEndpoint(for: adapted, fallbackBaseURL: configuration.baseURL)
            let adaptedHeaders = BlazeHeaderExtractor.extract(from: adapted.allHTTPHeaderFields)
            baseKey = cacheKey(for: request, resolvedURL: endpoint.url, effectiveHeaders: adaptedHeaders)
        } else {
            adaptedRequest = nil
            let endpoint = BlazeRuntimeSupport.targetEndpoint(for: baseURLRequest, fallbackBaseURL: configuration.baseURL)
            let baseHeaders = BlazeHeaderExtractor.extract(from: baseURLRequest.allHTTPHeaderFields)
            baseKey = cacheKey(for: request, resolvedURL: endpoint.url, effectiveHeaders: baseHeaders)
        }

        let effectiveCachePolicy = request.cachePolicy ?? configuration.defaultCachePolicy
        let effectiveTimeout = request.timeoutInterval ?? configuration.requestTimeout
        let decodingToken = (request.jsonDecodingOptions ?? configuration.jsonDecodingOptions).cacheKeyToken
        let statusRange = request.acceptableStatusCodes ?? configuration.acceptableStatusCodes
        let contentTypes = (request.acceptableContentTypes ?? configuration.acceptableContentTypes)?
            .map { $0.lowercased() }
            .sorted()
            .joined(separator: ",") ?? "*"
        let redirect = String(describing: request.redirectPolicy ?? configuration.redirectPolicy)

        let coalescingKey = "\(baseKey)|cp:\(effectiveCachePolicy)|to:\(effectiveTimeout)|dec:\(decodingToken)|st:\(statusRange.lowerBound)...\(statusRange.upperBound)|ct:\(contentTypes)|rp:\(redirect)"
        return (coalescingKey, baseURLRequest, adaptedRequest)
    }

    internal func cacheKey<R: BlazeRequest>(
        for request: R,
        resolvedURL: URL,
        effectiveHeaders: BlazeHeaders? = nil
    ) -> String {
        let mergedHeaders = effectiveHeaders ?? configuration.commonHeaders.merging(request.headers)
        let ignored = configuration.cacheIgnoredHeaders
        let pairs = mergedHeaders.sortedPairs
        var headerPart = ""
        if !pairs.isEmpty {
            headerPart.reserveCapacity(pairs.count * 24)
            var isFirst = true
            for pair in pairs {
                let lowerName = pair.name.lowercased()
                guard !ignored.contains(lowerName) else { continue }
                if !isFirst {
                    headerPart.append(";")
                }
                isFirst = false
                headerPart.append(lowerName)
                headerPart.append("=")
                headerPart.append(pair.value)
            }
        }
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
        let options = request.jsonDecodingOptions
        return try await performRawRequest(
            request,
            requestID: requestID,
            priority: priority,
            progressHandler: progressHandler
        ) { data, statusCode in
            try self.decodePayload(
                R.Response.self,
                data: data,
                statusCode: statusCode,
                options: options
            )
        }
    }

    private func performRawRequest<R: BlazeRequest, Value: Sendable>(
        _ request: R,
        requestID: UUID,
        priority: BlazeExecutionPriority,
        preparedBaseRequest: URLRequest? = nil,
        preparedAdaptedRequest: URLRequest? = nil,
        shouldRecordMetric: @escaping @Sendable () -> Bool = { true },
        progressHandler: @escaping @Sendable (BlazeTransferProgress) -> Void,
        decodeBody: @escaping @Sendable (Data, Int) throws -> (value: Value, parsingMs: Double)
    ) async throws -> BlazeResponse<Value> {
        let initStart = ContinuousClock.now
        let effectiveCachePolicy = (request.method == .get && request.body == nil)
            ? (request.cachePolicy ?? configuration.defaultCachePolicy)
            : .networkOnly
        let requestRedirectPolicy = request.redirectPolicy

        let baseURLRequest: URLRequest
        let preAdaptedInitialRequest: URLRequest?
        let incomingHeaders: BlazeHeaders
        let resolvedCacheKey: String?
        do {
            if let preparedBaseRequest {
                baseURLRequest = preparedBaseRequest
            } else if let body = request.body {
                switch body {
                case .fileURL, .multipartParts:
                    baseURLRequest = try await BlazeRuntimeSupport.offloadIO { try self.buildURLRequest(request) }
                default:
                    baseURLRequest = try await BlazeRuntimeSupport.offloadCPU { try self.buildURLRequest(request) }
                }
            } else {
                baseURLRequest = try buildURLRequest(request)
            }
            if effectiveCachePolicy != .networkOnly {
                if let preparedAdaptedRequest {
                    preAdaptedInitialRequest = preparedAdaptedRequest
                    let endpoint = BlazeRuntimeSupport.targetEndpoint(for: preparedAdaptedRequest, fallbackBaseURL: configuration.baseURL)
                    let adaptedHeaders = BlazeHeaderExtractor.extract(from: preparedAdaptedRequest.allHTTPHeaderFields)
                    incomingHeaders = adaptedHeaders
                    resolvedCacheKey = cacheKey(for: request, resolvedURL: endpoint.url, effectiveHeaders: adaptedHeaders)
                } else if !executor.requestAdapters.isEmpty || !request.requestAdapters.isEmpty {
                    let adapted = try await executor.adaptRequest(
                        baseURLRequest,
                        requestID: requestID,
                        method: request.method,
                        attempt: 0,
                        additionalAdapters: request.requestAdapters
                    )
                    preAdaptedInitialRequest = adapted
                    let endpoint = BlazeRuntimeSupport.targetEndpoint(for: adapted, fallbackBaseURL: configuration.baseURL)
                    let adaptedHeaders = BlazeHeaderExtractor.extract(from: adapted.allHTTPHeaderFields)
                    incomingHeaders = adaptedHeaders
                    resolvedCacheKey = cacheKey(for: request, resolvedURL: endpoint.url, effectiveHeaders: adaptedHeaders)
                } else {
                    preAdaptedInitialRequest = nil
                    let endpoint = BlazeRuntimeSupport.targetEndpoint(for: baseURLRequest, fallbackBaseURL: configuration.baseURL)
                    let baseHeaders = BlazeHeaderExtractor.extract(from: baseURLRequest.allHTTPHeaderFields)
                    incomingHeaders = baseHeaders
                    resolvedCacheKey = cacheKey(for: request, resolvedURL: endpoint.url, effectiveHeaders: baseHeaders)
                }
            } else {
                preAdaptedInitialRequest = preparedAdaptedRequest
                incomingHeaders = BlazeHeaderExtractor.extract(from: (preparedAdaptedRequest ?? baseURLRequest).allHTTPHeaderFields)
                resolvedCacheKey = nil
            }
        } catch {
            let detailed = BlazeError.classifyDetailed(error)
            let classified = detailed.error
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
                underlyingErrorInfo: detailed.underlyingInfo,
                initMs: initMs,
                networkMs: 0,
                backoffWaitMs: 0,
                parsingMs: 0,
                retryCount: 0,
                transport: nil,
                host: fallbackEndpoint.host,
                path: request.path,
                method: request.method,
                additionalInterceptors: request.interceptors,
                shouldRecordMetric: shouldRecordMetric()
            )
            throw classified
        }

        let initMs = initStart.duration(to: .now).milliseconds

        // Fast-path non-blocking RAM -> Disk cache hit respecting HTTP Cache-Control / Expires / Age / Pragma / Vary
        if let resolvedCacheKey,
           case .returnCacheDataElseLoad(let maxAge) = effectiveCachePolicy,
           let cached = await responseCache.entryAsync(for: resolvedCacheKey),
           cached.matchesVaryHeaders(incomingHeaders) {
            let isFresh = Self.isCacheEntryFresh(cached, clientMaxAge: maxAge)
            let isWithinSWR = !isFresh && BlazeHTTPCacheEvaluator.isWithinStaleWhileRevalidateWindow(
                headers: cached.headers,
                cachedAt: cached.cachedAt,
                clientMaxAge: maxAge
            )
            if isFresh || isWithinSWR {
                do {
                    let decoded: (value: Value, parsingMs: Double)
                    if cached.data.count >= 4096 {
                        decoded = try await BlazeRuntimeSupport.offloadCPU {
                            try decodeBody(cached.data, cached.statusCode)
                        }
                    } else {
                        decoded = try decodeBody(cached.data, cached.statusCode)
                    }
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
                        if shouldRecordMetric() {
                            await metrics.record(cacheMetric)
                        }
                        recordedMetric = cacheMetric
                    } else {
                        recordedMetric = nil
                    }
                    if isWithinSWR {
                        scheduleStaleWhileRevalidateRefresh(
                            request: request,
                            baseURLRequest: baseURLRequest,
                            preAdaptedInitialRequest: preAdaptedInitialRequest,
                            incomingHeaders: incomingHeaders,
                            cacheKey: resolvedCacheKey,
                            cachePolicy: effectiveCachePolicy,
                            priority: priority,
                            redirectPolicy: requestRedirectPolicy,
                            decodeBody: decodeBody
                        )
                    }
                    return BlazeResponse(
                        requestID: requestID,
                        value: decoded.value,
                        statusCode: cached.statusCode,
                        headers: cached.headers,
                        url: cached.url,
                        metric: recordedMetric
                    )
                } catch {
                    // Corrupt or schema-mismatched cached payload: evict and fall through to live network fetch.
                    await responseCache.removeAsync(for: resolvedCacheKey)
                }
            }
        }

        return try await executePipelineTyped(
            request: request,
            baseURLRequest: baseURLRequest,
            preAdaptedInitialRequest: preAdaptedInitialRequest,
            incomingHeaders: incomingHeaders,
            requestID: requestID,
            initMs: initMs,
            cacheKey: resolvedCacheKey,
            cachePolicy: effectiveCachePolicy,
            shouldRecordMetric: shouldRecordMetric,
            transportCall: { adapted in
                try await self.executeDataTaskWithHTTP3Fallback(
                    adapted,
                    priority: priority,
                    redirectPolicy: requestRedirectPolicy,
                    progressHandler: progressHandler
                )
            },
            decodeBody: decodeBody
        )
    }

    private func scheduleStaleWhileRevalidateRefresh<R: BlazeRequest, Value: Sendable>(
        request: R,
        baseURLRequest: URLRequest,
        preAdaptedInitialRequest: URLRequest?,
        incomingHeaders: BlazeHeaders,
        cacheKey: String,
        cachePolicy: BlazeAPICachePolicy,
        priority: BlazeExecutionPriority,
        redirectPolicy: BlazeRedirectPolicy?,
        decodeBody: @escaping @Sendable (Data, Int) throws -> (value: Value, parsingMs: Double)
    ) {
        let inserted = staleRefreshKeys.withLock { $0.insert(cacheKey).inserted }
        guard inserted else { return }
        Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer {
                self.staleRefreshKeys.withLock { _ = $0.remove(cacheKey) }
            }
            _ = try? await self.executePipelineTyped(
                request: request,
                baseURLRequest: baseURLRequest,
                preAdaptedInitialRequest: preAdaptedInitialRequest,
                incomingHeaders: incomingHeaders,
                requestID: UUID(),
                initMs: 0,
                cacheKey: cacheKey,
                cachePolicy: cachePolicy,
                transportCall: { adapted in
                    try await self.executeDataTaskWithHTTP3Fallback(
                        adapted,
                        priority: priority,
                        redirectPolicy: redirectPolicy,
                        progressHandler: { _ in }
                    )
                },
                decodeBody: decodeBody
            )
        }
    }

    internal func executePipeline<R: BlazeRequest>(
        request: R,
        baseURLRequest: URLRequest,
        preAdaptedInitialRequest: URLRequest? = nil,
        requestID: UUID,
        initMs: Double,
        cacheKey: String?,
        cachePolicy: BlazeAPICachePolicy,
        allow304Override: Bool? = nil,
        transportCall: @escaping @Sendable (URLRequest) async throws -> (data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?)
    ) async throws -> BlazeResponse<R.Response> {
        let options = request.jsonDecodingOptions
        let incomingHeaders = BlazeHeaderExtractor.extract(from: (preAdaptedInitialRequest ?? baseURLRequest).allHTTPHeaderFields)
        return try await executePipelineTyped(
            request: request,
            baseURLRequest: baseURLRequest,
            preAdaptedInitialRequest: preAdaptedInitialRequest,
            incomingHeaders: incomingHeaders,
            requestID: requestID,
            initMs: initMs,
            cacheKey: cacheKey,
            cachePolicy: cachePolicy,
            allow304Override: allow304Override,
            transportCall: transportCall
        ) { data, statusCode in
            try self.decodePayload(
                R.Response.self,
                data: data,
                statusCode: statusCode,
                options: options
            )
        }
    }

    private func executePipelineTyped<R: BlazeRequest, Value: Sendable>(
        request: R,
        baseURLRequest: URLRequest,
        preAdaptedInitialRequest: URLRequest? = nil,
        incomingHeaders: BlazeHeaders,
        requestID: UUID,
        initMs: Double,
        cacheKey: String?,
        cachePolicy: BlazeAPICachePolicy,
        allow304Override: Bool? = nil,
        shouldRecordMetric: @escaping @Sendable () -> Bool = { true },
        transportCall: @escaping @Sendable (URLRequest) async throws -> (data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?),
        decodeBody: @escaping @Sendable (Data, Int) throws -> (value: Value, parsingMs: Double)
    ) async throws -> BlazeResponse<Value> {
        var outboundRequest = baseURLRequest
        var outboundPreAdapted = preAdaptedInitialRequest
        let cachedForRevalidation: BlazeCachedAPIResponse?
        if cachePolicy == .revalidateETag,
           let cacheKey,
           let entry = await responseCache.entryAsync(for: cacheKey),
           entry.matchesVaryHeaders(incomingHeaders) {
            cachedForRevalidation = entry
        } else {
            cachedForRevalidation = nil
        }

        if let cachedForRevalidation {
            if let etag = cachedForRevalidation.etag, !etag.isEmpty {
                outboundRequest.setValue(etag, forHTTPHeaderField: "If-None-Match")
                outboundPreAdapted?.setValue(etag, forHTTPHeaderField: "If-None-Match")
            } else if let lastModified = cachedForRevalidation.lastModified, !lastModified.isEmpty {
                outboundRequest.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
                outboundPreAdapted?.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
            }
        }

        let validStatusCodes = request.acceptableStatusCodes ?? configuration.acceptableStatusCodes
        let validContentTypes = request.acceptableContentTypes ?? configuration.acceptableContentTypes

        let result: BlazeResilientResult<(Data, URL?)>
        do {
            result = try await executor.execute(
                requestID: requestID,
                method: request.method,
                baseRequest: outboundRequest,
                preAdaptedInitialRequest: outboundPreAdapted,
                allowsRetry: request.allowsRetry,
                allow304: allow304Override ?? (cachedForRevalidation != nil),
                captureBackendErrorBody: configuration.captureBackendErrorBody,
                additionalAdapters: request.requestAdapters,
                additionalInterceptors: request.interceptors
            ) { adapted in
                let execution = try await transportCall(adapted)
                let responseHeaders = BlazeHeaderExtractor.extract(from: execution.response)
                if validStatusCodes.contains(execution.response.statusCode) {
                    return .success(
                        (execution.data, execution.response.url),
                        statusCode: execution.response.statusCode,
                        headers: responseHeaders,
                        metrics: execution.metrics,
                        finalURL: execution.response.url
                    )
                }
                return .httpStatus(
                    statusCode: execution.response.statusCode,
                    headers: responseHeaders,
                    bodyData: execution.data,
                    metrics: execution.metrics,
                    finalURL: execution.response.url
                )
            }
        } catch let failure as BlazeResilientFailure {
            await executor.recordFailure(
                context: failure.context,
                error: failure.error,
                underlyingErrorInfo: failure.underlyingErrorInfo,
                initMs: initMs,
                networkMs: failure.networkTimeMs,
                backoffWaitMs: failure.backoffWaitTimeMs,
                parsingMs: 0,
                retryCount: failure.retryCount,
                transport: failure.transport,
                host: failure.host,
                path: failure.path,
                method: request.method,
                additionalInterceptors: request.interceptors,
                shouldRecordMetric: shouldRecordMetric()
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
                let decoded: (value: Value, parsingMs: Double)
                do {
                    if cached.data.count >= 4096 {
                        decoded = try await BlazeRuntimeSupport.offloadCPU {
                            try decodeBody(cached.data, cached.statusCode)
                        }
                    } else {
                        decoded = try decodeBody(cached.data, cached.statusCode)
                    }
                } catch {
                    if let cacheKey {
                        await responseCache.removeAsync(for: cacheKey)
                    }
                    // Recover cleanly with a fresh non-conditional fetch when cached 304 payload cannot decode.
                    var unconditionedRequest = baseURLRequest
                    unconditionedRequest.setValue(nil, forHTTPHeaderField: "If-None-Match")
                    unconditionedRequest.setValue(nil, forHTTPHeaderField: "If-Modified-Since")
                    var unconditionedPreAdapted = preAdaptedInitialRequest
                    unconditionedPreAdapted?.setValue(nil, forHTTPHeaderField: "If-None-Match")
                    unconditionedPreAdapted?.setValue(nil, forHTTPHeaderField: "If-Modified-Since")
                    return try await executePipelineTyped(
                        request: request,
                        baseURLRequest: unconditionedRequest,
                        preAdaptedInitialRequest: unconditionedPreAdapted,
                        incomingHeaders: incomingHeaders,
                        requestID: requestID,
                        initMs: initMs,
                        cacheKey: cacheKey,
                        cachePolicy: cachePolicy,
                        allow304Override: false,
                        shouldRecordMetric: shouldRecordMetric,
                        transportCall: transportCall,
                        decodeBody: decodeBody
                    )
                }
                var mergedHeaders = cached.headers.merging(result.headers)
                if result.headers["Age"] == nil {
                    mergedHeaders.remove("Age")
                }
                if cacheKey != nil,
                   !Self.shouldSkipCacheStorage(headers: mergedHeaders, statusCode: cached.statusCode, policy: cachePolicy) {
                    let storeKey = self.cacheKey(
                        for: request,
                        resolvedURL: result.finalURL,
                        effectiveHeaders: result.finalHeaders
                    )
                    let varyHeaders = BlazeHTTPCacheEvaluator.captureVaryHeaders(
                        responseHeaders: mergedHeaders,
                        requestHeaders: result.finalHeaders
                    )
                    await responseCache.storeAsync(
                        BlazeCachedAPIResponse(
                            data: cached.data,
                            statusCode: cached.statusCode,
                            headers: mergedHeaders,
                            url: cached.url,
                            cachedAt: Date(),
                            etag: result.headers["ETag"] ?? cached.etag,
                            lastModified: result.headers["Last-Modified"] ?? cached.lastModified,
                            varyHeaders: varyHeaders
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
                    context: result.lastContext,
                    additionalInterceptors: request.interceptors,
                    shouldRecordMetric: shouldRecordMetric()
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
                if let validContentTypes, !validContentTypes.isEmpty {
                    let isAcceptable = Self.isContentTypeAcceptable(
                        result.headers["Content-Type"],
                        acceptable: validContentTypes,
                        statusCode: result.statusCode,
                        isEmptyBody: rawData.isEmpty
                    )
                    if !isAcceptable {
                        throw BlazeError.invalidResponse
                    }
                }
                if let maxBytes = configuration.maxResponseBodyBytes, rawData.count > maxBytes {
                    throw BlazeError.decodingFailed("Response body exceeded limit of \(maxBytes) bytes.")
                }
                let wasDecodedByTransport = Self.wasResponseDecodedByTransport(
                    result.rawMetrics,
                    deliveredByteCount: rawData.count
                )
                let decompressedData: Data
                let contentEncoding = result.headers["Content-Encoding"]
                if configuration.enableBrotliResponseDecompression {
                    let activeCompressor = compressor
                    let maxDecompressedBytes = configuration.maxResponseBodyBytes ?? BlazeBrotliCodec.defaultMaxDecompressedSize
                    if !wasDecodedByTransport, contentEncoding != nil, !rawData.isEmpty, rawData.count >= 1024 {
                        decompressedData = try await BlazeRuntimeSupport.offloadCPU {
                            try activeCompressor.decompressIfNeeded(
                                rawData,
                                contentEncoding: contentEncoding,
                                wasDecodedByTransport: wasDecodedByTransport,
                                maxDecompressedSize: maxDecompressedBytes
                            )
                        }
                    } else {
                        decompressedData = try activeCompressor.decompressIfNeeded(
                            rawData,
                            contentEncoding: contentEncoding,
                            wasDecodedByTransport: wasDecodedByTransport,
                            maxDecompressedSize: maxDecompressedBytes
                        )
                    }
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
                    let varyHeaders = BlazeHTTPCacheEvaluator.captureVaryHeaders(
                        responseHeaders: result.headers,
                        requestHeaders: result.finalHeaders
                    )
                    await responseCache.storeAsync(
                        BlazeCachedAPIResponse(
                            data: decompressedData,
                            statusCode: result.statusCode,
                            headers: result.headers,
                            url: responseURL,
                            cachedAt: Date(),
                            etag: result.headers["ETag"],
                            lastModified: result.headers["Last-Modified"],
                            varyHeaders: varyHeaders
                        ),
                        for: storeKey
                    )
                }

                let decoded: (value: Value, parsingMs: Double)
                if decompressedData.count >= 4096 {
                    let statusCode = result.statusCode
                    decoded = try await BlazeRuntimeSupport.offloadCPU {
                        try decodeBody(decompressedData, statusCode)
                    }
                } else {
                    decoded = try decodeBody(decompressedData, result.statusCode)
                }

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
                    context: result.lastContext,
                    additionalInterceptors: request.interceptors,
                    shouldRecordMetric: shouldRecordMetric()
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
            let detailed = BlazeError.classifyDetailed(error)
            let classified = detailed.error
            await executor.recordFailure(
                context: result.lastContext,
                error: classified,
                underlyingErrorInfo: detailed.underlyingInfo,
                initMs: initMs,
                networkMs: result.networkTimeMs,
                backoffWaitMs: result.backoffWaitTimeMs,
                parsingMs: 0,
                retryCount: result.retryCount,
                transport: result.transport,
                host: host,
                path: path,
                method: request.method,
                additionalInterceptors: request.interceptors,
                shouldRecordMetric: shouldRecordMetric()
            )
            throw classified
        }
    }

    internal static func isContentTypeAcceptable(
        _ rawHeader: String?,
        acceptable: Set<String>,
        statusCode: Int,
        isEmptyBody: Bool
    ) -> Bool {
        if (statusCode == 204 || statusCode == 205) && isEmptyBody {
            return true
        }
        guard let rawHeader else { return false }
        let normalizedAcceptable = Set(acceptable.map {
            $0.split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() ?? $0.lowercased()
        })
        if normalizedAcceptable.contains("*/*") {
            return true
        }
        let mimeType = rawHeader
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        guard !mimeType.isEmpty else { return false }
        if normalizedAcceptable.contains(mimeType) {
            return true
        }
        if let slashIndex = mimeType.firstIndex(of: "/") {
            let typeWildcard = "\(mimeType[..<slashIndex])/*"
            if normalizedAcceptable.contains(typeWildcard) {
                return true
            }
        }
        return false
    }

    private func decodePayload<T: Decodable>(
        _ type: T.Type,
        data: Data,
        statusCode: Int,
        options: BlazeJSONDecodingOptions?
    ) throws -> (value: T, parsingMs: Double) {
        if let empty = BlazeEmptyResponse() as? T,
           (data.isEmpty || statusCode == 204 || statusCode == 205) {
            return (empty, 0)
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

    internal static func shouldSkipCacheStorage(
        headers: BlazeHeaders,
        statusCode: Int = 200,
        policy: BlazeAPICachePolicy
    ) -> Bool {
        BlazeHTTPCacheEvaluator.shouldSkipStorage(
            headers: headers,
            statusCode: statusCode,
            allowConditionalRevalidation: policy == .revalidateETag
        )
    }

    internal static func isCacheEntryFresh(
        _ cached: BlazeCachedAPIResponse,
        clientMaxAge: TimeInterval?
    ) -> Bool {
        BlazeHTTPCacheEvaluator.isEntryFresh(
            headers: cached.headers,
            cachedAt: cached.cachedAt,
            clientMaxAge: clientMaxAge
        )
    }

    internal static func wasResponseDecodedByTransport(
        _ metrics: URLSessionTaskMetrics?,
        deliveredByteCount: Int
    ) -> Bool {
        guard let metrics else { return false }
        let lastTx = metrics.transactionMetrics.last { $0.resourceFetchType == .networkLoad }
            ?? metrics.transactionMetrics.last
        guard let tx = lastTx else { return false }
        guard tx.networkProtocolName != nil,
              tx.countOfResponseBodyBytesReceived > 0 else {
            return false
        }
        if tx.countOfResponseBodyBytesAfterDecoding == 0 && deliveredByteCount == 0 {
            return true
        }
        return tx.countOfResponseBodyBytesAfterDecoding > 0 &&
            tx.countOfResponseBodyBytesAfterDecoding != tx.countOfResponseBodyBytesReceived &&
            tx.countOfResponseBodyBytesAfterDecoding == Int64(deliveredByteCount)
    }
}
