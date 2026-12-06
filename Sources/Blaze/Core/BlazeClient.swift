import Foundation

/// Thread-safe runtime host/base URL manager allowing dynamic host switching.
public final class BlazeHostManager: @unchecked Sendable {
    private let baseURLLock: BlazeLock<URL>

    public init(baseURL: URL) {
        self.baseURLLock = BlazeLock(baseURL)
    }

    public var currentBaseURL: URL {
        baseURLLock.value
    }

    public var currentHost: String? {
        baseURLLock.value.host
    }

    /// Replaces the entire base URL used for subsequent requests.
    public func updateBaseURL(_ newBaseURL: URL) {
        baseURLLock.setValue(newBaseURL)
    }

    /// Updates only the host (and optional port/scheme) of the active base URL.
    public func updateHost(_ newHost: String, scheme: String? = nil, port: Int? = nil) throws {
        let trimmed = newHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw BlazeError.invalidURL(newHost)
        }
        try baseURLLock.withLock { url in
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                throw BlazeError.invalidURL(url.absoluteString)
            }
            components.host = trimmed
            if let scheme {
                components.scheme = scheme
            }
            if let port {
                components.port = port
            }
            guard let updated = components.url else {
                throw BlazeError.invalidURL(trimmed)
            }
            url = updated
        }
    }

    /// Resolves the effective base URL for a request considering runtime switches and per-request overrides.
    public func resolveBaseURL(
        baseURLOverride: URL?,
        hostOverride: String?
    ) throws -> URL {
        let base = baseURLOverride ?? baseURLLock.value
        guard let hostOverride,
              !hostOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return base
        }
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw BlazeError.invalidURL(base.absoluteString)
        }
        components.host = hostOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let resolved = components.url else {
            throw BlazeError.invalidURL(hostOverride)
        }
        return resolved
    }
}

/// URLSession delegate guaranteeing NO SSL pinning (delegates directly to standard OS TLS validation)
/// while collecting per-task `URLSessionTaskMetrics` and upload progress cleanly under Swift 6.
internal final class BlazeDefaultTrustDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private let metricsByTaskID = BlazeLock<[Int: URLSessionTaskMetrics]>([:])
    private let progressHandlersByTaskID = BlazeLock<[Int: @Sendable (BlazeTransferProgress) -> Void]>([:])

    func registerProgressHandler(
        forTaskIdentifier identifier: Int,
        handler: @escaping @Sendable (BlazeTransferProgress) -> Void
    ) {
        progressHandlersByTaskID.withLock { $0[identifier] = handler }
    }

    func consumeMetrics(forTaskIdentifier identifier: Int) -> URLSessionTaskMetrics? {
        progressHandlersByTaskID.withLock { _ = $0.removeValue(forKey: identifier) }
        return metricsByTaskID.withLock { $0.removeValue(forKey: identifier) }
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        metricsByTaskID.withLock { $0[task.taskIdentifier] = metrics }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        let handler = progressHandlersByTaskID.value[task.taskIdentifier]
        handler?(BlazeTransferProgress(
            bytesTransferred: totalBytesSent,
            totalBytesExpected: totalBytesExpectedToSend
        ))
    }
}

/// Swift 6 structured-concurrency HTTP network client.
///
/// Features:
/// - Toggleable capabilities via `BlazeConfiguration`
/// - Strictly isolated per-request headers (no header bleed across requests)
/// - Builder-pattern sorted query construction with empty key/value stripping
/// - Safe Brotli response decompression (`URLSessionTaskMetrics`-aware to avoid double-decompression)
/// - High-speed ZippyJSON decoding (toggleable)
/// - Exponential backoff retries + network auto-retry + optional `NWPathMonitor` offline wait
/// - Explicit request cancellation (`BlazeRequestHandle`, ID, key, or cancel-all)
/// - Built-in API request debouncing (`sendDebounced`)
/// - Request adaptation (`BlazeRequestAdapter`), single-flight `401` refresh, and `GET` coalescing
/// - Dynamic host switching, global extensible User-Agent, HTTP/3 with zero SSL pinning
/// - Sanitized interceptor logging (redacted query params, zero bodies) & full lifecycle + transport metrics
public final class BlazeClient: @unchecked Sendable {
    public let configuration: BlazeConfiguration
    public let hostManager: BlazeHostManager
    public let userAgentProvider: BlazeUserAgentProvider
    public let metrics: BlazeMetricTracker
    public let debouncer: BlazeDebouncer
    private let requestRegistry: BlazeRequestRegistry
    private let coalescer: BlazeInFlightCoalescer
    private let authCoordinator: BlazeAuthRefreshCoordinator
    private let jsonParser: BlazeJSONParser
    private let interceptors: [any BlazeInterceptor]
    private let session: URLSession
    private let trustDelegate: BlazeDefaultTrustDelegate

    public init(
        configuration: BlazeConfiguration,
        userAgentProvider: BlazeUserAgentProvider? = nil,
        startNetworkMonitor: Bool = true
    ) {
        self.configuration = configuration
        self.hostManager = BlazeHostManager(baseURL: configuration.baseURL)
        self.userAgentProvider = userAgentProvider ?? BlazeUserAgentProvider(
            configuration: configuration.userAgentConfiguration,
            startMonitoring: startNetworkMonitor
        )
        self.metrics = BlazeMetricTracker(
            isEnabled: configuration.enableMetricsTracking,
            sinks: configuration.metricSinks
        )
        self.debouncer = BlazeDebouncer()
        self.requestRegistry = BlazeRequestRegistry()
        self.coalescer = BlazeInFlightCoalescer()
        self.authCoordinator = BlazeAuthRefreshCoordinator()
        self.jsonParser = BlazeJSONParser(
            useZippyJSON: configuration.enableZippyJSON,
            options: configuration.jsonDecodingOptions
        )

        var resolvedInterceptors: [any BlazeInterceptor] = []
        if configuration.enableInterceptorLogging {
            resolvedInterceptors.append(
                BlazeNetworkLogger(isEnabled: true, outputs: configuration.logOutputs)
            )
        }
        resolvedInterceptors.append(contentsOf: configuration.interceptors)
        self.interceptors = resolvedInterceptors

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = configuration.requestTimeout
        sessionConfig.timeoutIntervalForResource = configuration.resourceTimeout
        sessionConfig.waitsForConnectivity = false
        // Explicitly do NOT set httpAdditionalHeaders so session state can never bleed headers.
        sessionConfig.httpAdditionalHeaders = nil
        if let protocolClasses = configuration.protocolClasses {
            sessionConfig.protocolClasses = protocolClasses
        }

        let delegate = BlazeDefaultTrustDelegate()
        let delegateQueue = OperationQueue()
        delegateQueue.name = "com.blaze.api.urlsession"
        delegateQueue.qualityOfService = .utility
        delegateQueue.maxConcurrentOperationCount = 1

        self.trustDelegate = delegate
        self.session = URLSession(configuration: sessionConfig, delegate: delegate, delegateQueue: delegateQueue)
    }

    deinit {
        session.invalidateAndCancel()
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
        let progressStream = AsyncStream<BlazeTransferProgress> { continuation in
            progressLock.setValue(continuation)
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

            try Task.checkCancellation()
            if cancelToken.isCancelled {
                throw BlazeError.cancelled
            }

            let emitProgress: @Sendable (BlazeTransferProgress) -> Void = { progress in
                progressLock.value?.yield(progress)
            }

            if self.configuration.enableRequestCoalescing, request.method == .get, request.body == nil {
                let coalescingKey = try self.coalescingKey(for: request)
                return try await self.coalescer.run(key: coalescingKey) {
                    try await self.performRequest(
                        request,
                        requestID: requestID,
                        priority: priority,
                        progressHandler: emitProgress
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

    /// Measures rendering work for `requestID` and attaches `renderingTimeMs` to the stored metric.
    @discardableResult
    public func measureRender<T>(requestID: UUID, work: () throws -> T) async rethrows -> T {
        let start = ContinuousClock.now
        let value = try work()
        let ms = start.duration(to: .now).milliseconds
        _ = await metrics.recordRenderingTime(requestID: requestID, durationMs: ms)
        return value
    }

    /// Builds an isolated `URLRequest` for inspection or execution (headers are strictly scoped to this request).
    public func buildURLRequest<R: BlazeRequest>(_ request: R) throws -> URLRequest {
        if request.method == .get && request.body != nil {
            throw BlazeError.encodingFailed("HTTP GET requests must not carry a request body.")
        }

        let resolvedBaseURL = try hostManager.resolveBaseURL(
            baseURLOverride: request.baseURLOverride,
            hostOverride: request.hostOverride
        )
        let targetURL = try request.query.buildURL(baseURL: resolvedBaseURL, relativePath: request.path)

        var urlRequest = URLRequest(
            url: targetURL,
            cachePolicy: .useProtocolCachePolicy,
            timeoutInterval: request.timeoutInterval ?? configuration.requestTimeout
        )
        urlRequest.httpMethod = request.method.rawValue
        urlRequest.assumesHTTP3Capable = configuration.enableHTTP3

        // Strict per-request header isolation: merge defaults -> common -> request headers into a fresh value-type copy.
        var isolatedHeaders = configuration.commonHeaders
        if configuration.enableBrotliCompression, isolatedHeaders["Accept-Encoding"] == nil {
            isolatedHeaders.set("Accept-Encoding", value: "br, gzip, deflate")
        }
        if configuration.enableGlobalUserAgent, isolatedHeaders["User-Agent"] == nil {
            isolatedHeaders.set("User-Agent", value: userAgentProvider.userAgentString())
        }
        if isolatedHeaders["Accept"] == nil {
            isolatedHeaders.set("Accept", value: "application/json")
        }

        // Request-specific headers take highest precedence without touching configuration.commonHeaders.
        isolatedHeaders = isolatedHeaders.merging(request.headers)

        if let body = request.body {
            let encoder = request.contentType.makeEncoder()
            let encodedData = try encoder.encode(body)
            urlRequest.httpBody = encodedData
            if request.headers["Content-Type"] == nil {
                isolatedHeaders.set("Content-Type", value: encoder.contentTypeHeader)
            }
        }

        for pair in isolatedHeaders.sortedPairs {
            urlRequest.setValue(pair.value, forHTTPHeaderField: pair.name)
        }

        return urlRequest
    }

    // MARK: - Private Pipeline

    private func coalescingKey<R: BlazeRequest>(for request: R) throws -> String {
        let baseURL = try hostManager.resolveBaseURL(
            baseURLOverride: request.baseURLOverride,
            hostOverride: request.hostOverride
        )
        let url = try request.query.buildURL(baseURL: baseURL, relativePath: request.path)
        let headerPart = request.headers.sortedPairs
            .map { "\($0.name.lowercased())=\($0.value)" }
            .joined(separator: ";")
        return "\(request.method.rawValue)|\(url.absoluteString)|\(headerPart)"
    }

    private func adaptRequest(
        _ baseRequest: URLRequest,
        requestID: UUID,
        method: BlazeHTTPMethod,
        attempt: Int
    ) async throws -> URLRequest {
        var adapted = baseRequest
        let context = BlazeAdapterContext(requestID: requestID, method: method, attempt: attempt)
        for adapter in configuration.requestAdapters {
            adapted = try await adapter.adapt(adapted, context: context)
        }
        return adapted
    }

    private func performRequest<R: BlazeRequest>(
        _ request: R,
        requestID: UUID,
        priority: BlazeExecutionPriority,
        progressHandler: @escaping @Sendable (BlazeTransferProgress) -> Void
    ) async throws -> BlazeResponse<R.Response> {
        let initStart = ContinuousClock.now

        let baseURLRequest: URLRequest
        do {
            baseURLRequest = try buildURLRequest(request)
        } catch {
            let classified = BlazeError.classify(error)
            let initMs = initStart.duration(to: .now).milliseconds
            let fallbackURL = configuration.baseURL
            let context = BlazeInterceptorRequestContext(
                requestID: requestID,
                method: request.method,
                url: fallbackURL,
                headers: request.headers,
                attempt: 0,
                redactedQueryKeys: configuration.redactedQueryParameters
            )
            await finalizeFailure(
                context: context,
                error: classified,
                initMs: initMs,
                networkMs: 0,
                parsingMs: 0,
                retryCount: 0,
                transport: nil,
                host: fallbackURL.host ?? "",
                path: request.path,
                method: request.method
            )
            throw classified
        }

        let initMs = initStart.duration(to: .now).milliseconds
        let networkStart = ContinuousClock.now
        var backendRetryCount = 0
        var networkRetryCount = 0
        var authRefreshCount = 0
        var totalRetries = 0
        var latestAttempt = 0
        var lastTransport: BlazeTransportMetrics?

        while true {
            try Task.checkCancellation()

            let adaptedRequest = try await adaptRequest(
                baseURLRequest,
                requestID: requestID,
                method: request.method,
                attempt: latestAttempt
            )
            let resolvedHeaders = BlazeHeaders(adaptedRequest.allHTTPHeaderFields ?? [:])
            let targetURL = adaptedRequest.url ?? configuration.baseURL
            let context = BlazeInterceptorRequestContext(
                requestID: requestID,
                method: request.method,
                url: targetURL,
                headers: resolvedHeaders,
                attempt: latestAttempt,
                redactedQueryKeys: configuration.redactedQueryParameters
            )

            for interceptor in interceptors {
                await interceptor.willSend(context: context)
            }

            do {
                let execution = try await executeDataTask(
                    adaptedRequest,
                    priority: priority,
                    progressHandler: progressHandler
                )
                let rawData = execution.data
                let httpResponse = execution.response
                let taskMetrics = execution.metrics
                let transport = taskMetrics.map { BlazeTransportMetrics.from($0) }
                lastTransport = transport

                let responseHeaders = Self.extractHeaders(from: httpResponse)

                if (200..<300).contains(httpResponse.statusCode) {
                    let wasDecodedByTransport = Self.wasResponseDecodedByTransport(
                        taskMetrics,
                        deliveredByteCount: rawData.count
                    )
                    let decompressedData: Data
                    if configuration.enableBrotliCompression {
                        decompressedData = try BlazeBrotliCodec.decompressIfNeeded(
                            rawData,
                            contentEncoding: responseHeaders["Content-Encoding"],
                            wasDecodedByTransport: wasDecodedByTransport
                        )
                    } else {
                        decompressedData = rawData
                    }

                    let networkMs = networkStart.duration(to: .now).milliseconds
                    let parseStart = ContinuousClock.now
                    let decodedValue: R.Response = try jsonParser.decode(R.Response.self, from: decompressedData)
                    let parsingMs = parseStart.duration(to: .now).milliseconds

                    let metric: BlazeAPIMetric?
                    if configuration.enableMetricsTracking {
                        let recorded = BlazeAPIMetric(
                            requestID: requestID,
                            method: request.method,
                            host: targetURL.host ?? "",
                            path: targetURL.path,
                            statusCode: httpResponse.statusCode,
                            outcome: .success,
                            initTimeMs: initMs,
                            networkTimeMs: networkMs,
                            parsingTimeMs: parsingMs,
                            renderingTimeMs: nil,
                            retryCount: totalRetries,
                            transport: transport
                        )
                        await metrics.record(recorded)
                        metric = recorded
                    } else {
                        metric = nil
                    }

                    let logEntry = BlazeNetworkLogEntry(
                        context: context,
                        status: .success,
                        httpStatusCode: httpResponse.statusCode,
                        errorType: nil,
                        metric: metric
                    )
                    for interceptor in interceptors {
                        await interceptor.didComplete(entry: logEntry)
                    }

                    return BlazeResponse(
                        requestID: requestID,
                        value: decodedValue,
                        statusCode: httpResponse.statusCode,
                        headers: responseHeaders,
                        url: httpResponse.url,
                        metric: metric
                    )
                }

                // Single-flight credential refresh check (e.g. 401 Unauthorized)
                if let authHandler = configuration.authRefreshHandler,
                   authHandler.shouldAttemptRefresh(
                       statusCode: httpResponse.statusCode,
                       headers: responseHeaders,
                       attempt: authRefreshCount
                   ) {
                    authRefreshCount += 1
                    totalRetries += 1
                    latestAttempt += 1
                    try await authCoordinator.refreshIfNeeded(using: authHandler)
                    continue
                }

                // Non-2xx Backend Failure -> check exponential backoff retry
                if request.allowsRetry,
                   configuration.enableExponentialBackoffRetry,
                   configuration.exponentialBackoffPolicy.shouldRetry(
                       statusCode: httpResponse.statusCode,
                       currentAttempt: backendRetryCount
                   ) {
                    let waitSeconds = configuration.exponentialBackoffPolicy.delay(
                        forRetryAttempt: backendRetryCount,
                        retryAfterHeader: responseHeaders["Retry-After"]
                    )
                    backendRetryCount += 1
                    totalRetries += 1
                    latestAttempt += 1
                    if waitSeconds > 0 {
                        try await Task.sleep(for: .seconds(waitSeconds))
                    }
                    continue
                }

                throw BlazeError.backendFailure(statusCode: httpResponse.statusCode, headers: responseHeaders)
            } catch {
                let classified = BlazeError.classify(error)

                if case .networkFailure(let urlError) = classified,
                   request.allowsRetry,
                   configuration.enableNetworkAutoRetry,
                   configuration.networkRetryPolicy.shouldRetry(
                       error: urlError,
                       currentAttempt: networkRetryCount
                   ) {
                    networkRetryCount += 1
                    totalRetries += 1
                    latestAttempt += 1

                    if urlError.code == .notConnectedToInternet,
                       configuration.networkRetryPolicy.waitForConnectivityBeforeRetry {
                        try await BlazeConnectivityWaiter.waitUntilReachable(
                            timeout: configuration.networkRetryPolicy.connectivityWaitTimeout
                        )
                    } else if configuration.networkRetryPolicy.delay > 0 {
                        try await Task.sleep(for: .seconds(configuration.networkRetryPolicy.delay))
                    }
                    continue
                }

                let networkMs = networkStart.duration(to: .now).milliseconds
                await finalizeFailure(
                    context: context,
                    error: classified,
                    initMs: initMs,
                    networkMs: networkMs,
                    parsingMs: 0,
                    retryCount: totalRetries,
                    transport: lastTransport,
                    host: targetURL.host ?? "",
                    path: targetURL.path,
                    method: request.method
                )
                throw classified
            }
        }
    }

    private func finalizeFailure(
        context: BlazeInterceptorRequestContext,
        error: BlazeError,
        initMs: Double,
        networkMs: Double,
        parsingMs: Double,
        retryCount: Int,
        transport: BlazeTransportMetrics?,
        host: String,
        path: String,
        method: BlazeHTTPMethod
    ) async {
        let metric: BlazeAPIMetric?
        if configuration.enableMetricsTracking {
            let recorded = BlazeAPIMetric(
                requestID: context.requestID,
                method: method,
                host: host,
                path: path,
                statusCode: error.statusCode,
                outcome: .failure(error.errorType),
                initTimeMs: initMs,
                networkTimeMs: networkMs,
                parsingTimeMs: parsingMs,
                renderingTimeMs: nil,
                retryCount: retryCount,
                transport: transport
            )
            await metrics.record(recorded)
            metric = recorded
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

    private func executeDataTask(
        _ urlRequest: URLRequest,
        priority: BlazeExecutionPriority,
        progressHandler: @escaping @Sendable (BlazeTransferProgress) -> Void
    ) async throws -> (data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?) {
        let taskHolder = BlazeLock<URLSessionDataTask?>(nil)
        let delegate = self.trustDelegate
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = self.session.dataTask(with: urlRequest) { data, response, error in
                    let taskID = taskHolder.value?.taskIdentifier ?? -1
                    let collectedMetrics = taskID >= 0 ? delegate.consumeMetrics(forTaskIdentifier: taskID) : nil

                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard let httpResponse = response as? HTTPURLResponse else {
                        continuation.resume(throwing: BlazeError.invalidResponse)
                        return
                    }
                    continuation.resume(returning: (data ?? Data(), httpResponse, collectedMetrics))
                }
                task.priority = priority.urlSessionTaskPriority
                delegate.registerProgressHandler(forTaskIdentifier: task.taskIdentifier, handler: progressHandler)
                taskHolder.setValue(task)
                task.resume()
            }
        } onCancel: {
            if let task = taskHolder.value {
                _ = delegate.consumeMetrics(forTaskIdentifier: task.taskIdentifier)
                task.cancel()
            }
        }
    }

    /// Detects when `CFNetwork` / `URLSession` already decompressed the HTTP body over the wire
    /// (real HTTP sockets report `networkProtocolName` + `countOfResponseBodyBytesReceived` / `AfterDecoding`).
    private static func wasResponseDecodedByTransport(
        _ metrics: URLSessionTaskMetrics?,
        deliveredByteCount: Int
    ) -> Bool {
        guard let metrics else { return false }
        return metrics.transactionMetrics.contains { tx in
            tx.networkProtocolName != nil &&
            tx.countOfResponseBodyBytesReceived > 0 &&
            tx.countOfResponseBodyBytesAfterDecoding == Int64(deliveredByteCount)
        }
    }

    private static func extractHeaders(from response: HTTPURLResponse) -> BlazeHeaders {
        var headers = BlazeHeaders()
        for (rawKey, rawValue) in response.allHeaderFields {
            if let key = rawKey as? String, let value = rawValue as? String {
                headers.set(key, value: value)
            }
        }
        return headers
    }
}
