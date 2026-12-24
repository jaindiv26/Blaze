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

    internal let instanceID = UUID()
    internal let isBackgroundSession: Bool
    internal let requestRegistry: BlazeRequestRegistry
    internal let coalescer: BlazeInFlightCoalescer
    internal let responseCache: any BlazeAPIResponseCaching
    internal let staleRefreshKeys = BlazeLock<Set<String>>([])
    private var memoryPressureMonitor: BlazeMemoryPressureMonitor?
    private let purgeCountLock = BlazeLock(0)
    internal let jsonDecoder: any BlazeJSONDecoding
    internal let compressor: any BlazePayloadCompressing
    internal let customTransport: (any BlazeNetworkTransport)?
    internal let session: URLSession
    internal let trustDelegate: BlazeDefaultTrustDelegate
    internal let executor: BlazeResilientExecutor
    internal let http3CooldownStore: BlazeHTTP3CooldownStore
    internal let eventMonitor: (any BlazeEventMonitor)?

    internal static let activeTempUploadPaths = BlazeLock<Set<String>>([])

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
        startNetworkMonitor: Bool = false,
        retryAfterCoordinator: BlazeRetryAfterCoordinator? = nil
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

        let monitors = configuration.eventMonitors
        let resolvedEventMonitor: (any BlazeEventMonitor)?
        if monitors.isEmpty {
            resolvedEventMonitor = nil
        } else if monitors.count == 1 {
            resolvedEventMonitor = monitors[0]
        } else {
            resolvedEventMonitor = BlazeCompositeEventMonitor(monitors: monitors)
        }
        self.eventMonitor = resolvedEventMonitor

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
            eventMonitor: resolvedEventMonitor,
            offlineFastFail: configuration.offlineFastFail,
            redactedQueryParameters: configuration.redactedQueryParameters,
            metricsTracker: resolvedMetrics,
            retryAfterCoordinator: retryAfterCoordinator
        )

        self.http3CooldownStore = BlazeHTTP3CooldownStore(cooldownDuration: configuration.http3FallbackCooldown)

        let bgID = configuration.backgroundSessionIdentifier.flatMap { $0.isEmpty ? nil : $0 }
        self.isBackgroundSession = (bgID != nil)

        let customModifier = configuration.urlSessionConfigurationModifier
        let sessionConfig = BlazeURLSessionFactory.makeConfiguration(
            backgroundIdentifier: bgID,
            sharedContainerIdentifier: configuration.sharedContainerIdentifier,
            requestTimeout: configuration.requestTimeout,
            resourceTimeout: configuration.resourceTimeout,
            waitsForConnectivity: configuration.waitsForConnectivity,
            allowsConstrainedNetworkAccess: configuration.allowsConstrainedNetworkAccess,
            allowsUltraConstrainedNetworkAccess: configuration.allowsUltraConstrainedNetworkAccess,
            allowsExpensiveNetworkAccess: configuration.allowsExpensiveNetworkAccess,
            allowsCellularAccess: configuration.allowsCellularAccess,
            httpMaximumConnectionsPerHost: configuration.httpMaximumConnectionsPerHost,
            protocolClasses: configuration.protocolClasses,
            modifier: { cfg in
                cfg.httpShouldSetCookies = false
                cfg.httpCookieStorage = nil
                // Explicitly do NOT set httpAdditionalHeaders so session state can never bleed headers.
                cfg.httpAdditionalHeaders = nil
                customModifier?(cfg)
            }
        )

        let delegate = BlazeDefaultTrustDelegate(
            redirectPolicy: configuration.redirectPolicy,
            redirectHandler: configuration.redirectHandler,
            additionalSensitiveRedirectHeaders: configuration.additionalSensitiveRedirectHeaders,
            authenticationChallengeHandler: configuration.authenticationChallengeHandler,
            onBackgroundDownloadCompleted: configuration.onBackgroundDownloadCompleted,
            captureBackendErrorBody: configuration.captureBackendErrorBody,
            eventMonitor: resolvedEventMonitor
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

    /// Non-blocking count of persistent disk cache entries without starving calling threads.
    public func diskCachedResponseCountAsync() async -> Int {
        await responseCache.diskEntryCountAsync()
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

    /// Executes a `BlazeRequest` (including `BlazeEndpoint` routers) on a background executor
    /// respecting `executionPriority` and returns `BlazeResponse`.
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

    /// Enqueues a `BlazeRequest` and returns a cancellable `BlazeRequestHandle` with separated
    /// `uploadProgress`, `downloadProgress`, and combined `progress` streams.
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

        let uploadProgressLock = BlazeLock<AsyncStream<BlazeTransferProgress>.Continuation?>(nil)
        let uploadProgressStream = AsyncStream<BlazeTransferProgress>(bufferingPolicy: .bufferingNewest(64)) { continuation in
            uploadProgressLock.setValue(continuation)
            continuation.onTermination = { _ in
                uploadProgressLock.setValue(nil)
            }
        }

        let downloadProgressLock = BlazeLock<AsyncStream<BlazeTransferProgress>.Continuation?>(nil)
        let downloadProgressStream = AsyncStream<BlazeTransferProgress>(bufferingPolicy: .bufferingNewest(64)) { continuation in
            downloadProgressLock.setValue(continuation)
            continuation.onTermination = { _ in
                downloadProgressLock.setValue(nil)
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
                uploadProgressLock.value?.finish()
                downloadProgressLock.value?.finish()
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

            let emitUploadProgress: @Sendable (BlazeTransferProgress) -> Void = { progress in
                uploadProgressLock.value?.yield(progress)
                progressLock.value?.yield(progress)
            }
            let emitDownloadProgress: @Sendable (BlazeTransferProgress) -> Void = { progress in
                downloadProgressLock.value?.yield(progress)
                progressLock.value?.yield(progress)
            }

            do {
                if self.configuration.enableRequestCoalescing, request.method == .get, request.body == nil {
                    return try await self.executeCoalescedRequest(
                        request,
                        requestID: requestID,
                        priority: priority,
                        cancelToken: cancelToken,
                        uploadProgressHandler: emitUploadProgress,
                        downloadProgressHandler: emitDownloadProgress,
                        decodeBody: decodeBody
                    )
                }

                return try await self.performRawRequest(
                    request,
                    requestID: requestID,
                    priority: priority,
                    shouldRecordMetric: { !cancelToken.isCancelled },
                    uploadProgressHandler: emitUploadProgress,
                    downloadProgressHandler: emitDownloadProgress,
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
            uploadProgress: uploadProgressStream,
            downloadProgress: downloadProgressStream,
            onCancel: { [weak self] in
                cancelToken.cancel()
                self?.requestRegistry.unregister(id: requestID)
            }
        )
    }

    internal func recordCancelledMetricIfUnrecorded<R: BlazeRequest>(for request: R, requestID: UUID) async {
        let isMetricsEnabled: Bool
        if let fast = metrics as? any BlazeMetricsFastReadable {
            isMetricsEnabled = fast.isMetricsEnabledFast
        } else {
            isMetricsEnabled = await metrics.isEnabled
        }
        guard isMetricsEnabled else { return }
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

    /// Debounces rapid API requests sharing the same `key` (or request `cancellationKey`/URL).
    /// Only the final request after `duration` of inactivity hits the network; superseded calls throw `BlazeError.cancelled`.
    public func sendDebounced<R: BlazeRequest>(
        _ request: R,
        key: String? = nil,
        duration: Duration? = nil,
        cancelInFlight: Bool = true
    ) async throws -> BlazeResponse<R.Response> {
        let resolvedKey: String
        if let key {
            resolvedKey = key
        } else if let cancellationKey = request.cancellationKey {
            resolvedKey = cancellationKey
        } else if let absoluteURL = request.absoluteURL {
            resolvedKey = "\(request.method.rawValue):absoluteURL:\(absoluteURL.absoluteString)"
        } else {
            resolvedKey = "\(request.method.rawValue):\(request.path)"
        }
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
}
