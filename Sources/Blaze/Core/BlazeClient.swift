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

/// URLSession delegate guaranteeing no SSL pinning (delegates directly to standard OS TLS validation).
internal final class BlazeDefaultTrustDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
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
}

/// Swift 6 structured-concurrency HTTP network client.
///
/// Features:
/// - Toggleable capabilities via `BlazeConfiguration`
/// - Strictly isolated per-request headers (no header bleed across requests)
/// - Builder-pattern sorted query construction with empty key/value stripping
/// - Native Brotli response decompression (`Accept-Encoding: br`)
/// - High-speed ZippyJSON decoding (toggleable)
/// - Exponential backoff retries for backend failures + auto-retry for transient network errors
/// - Dynamic host switching, global extensible User-Agent, HTTP/3 with zero SSL pinning
/// - Sanitized interceptor logging & lifecycle metrics (init, network, parsing, rendering)
public final class BlazeClient: @unchecked Sendable {
    public let configuration: BlazeConfiguration
    public let hostManager: BlazeHostManager
    public let userAgentProvider: BlazeUserAgentProvider
    public let metrics: BlazeMetricTracker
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

    // MARK: - Execution

    /// Executes a `BlazeRequest` on a background executor respecting `executionPriority` and returns `BlazeResponse`.
    public func send<R: BlazeRequest>(_ request: R) async throws -> BlazeResponse<R.Response> {
        let priority = request.executionPriority ?? configuration.defaultPriority
        return try await Task.detached(priority: priority.taskPriority) { [self] in
            try await self.performRequest(request, priority: priority)
        }.value
    }

    /// Convenience helper returning just the decoded model value.
    public func request<R: BlazeRequest>(_ request: R) async throws -> R.Response {
        try await send(request).value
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

    private func performRequest<R: BlazeRequest>(
        _ request: R,
        priority: BlazeExecutionPriority
    ) async throws -> BlazeResponse<R.Response> {
        let requestID = UUID()
        let initStart = ContinuousClock.now

        let urlRequest: URLRequest
        do {
            urlRequest = try buildURLRequest(request)
        } catch {
            let classified = BlazeError.classify(error)
            let initMs = initStart.duration(to: .now).milliseconds
            let fallbackURL = configuration.baseURL
            let context = BlazeInterceptorRequestContext(
                requestID: requestID,
                method: request.method,
                url: fallbackURL,
                headers: request.headers,
                attempt: 0
            )
            await finalizeFailure(
                context: context,
                error: classified,
                initMs: initMs,
                networkMs: 0,
                parsingMs: 0,
                retryCount: 0,
                host: fallbackURL.host ?? "",
                path: request.path,
                method: request.method
            )
            throw classified
        }

        let resolvedHeaders = BlazeHeaders(urlRequest.allHTTPHeaderFields ?? [:])
        let targetURL = urlRequest.url ?? configuration.baseURL
        let initMs = initStart.duration(to: .now).milliseconds

        let networkStart = ContinuousClock.now
        var backendRetryCount = 0
        var networkRetryCount = 0
        var totalRetries = 0
        var latestAttempt = 0

        while true {
            try Task.checkCancellation()

            let context = BlazeInterceptorRequestContext(
                requestID: requestID,
                method: request.method,
                url: targetURL,
                headers: resolvedHeaders,
                attempt: latestAttempt
            )
            for interceptor in interceptors {
                await interceptor.willSend(context: context)
            }

            do {
                let (rawData, httpResponse) = try await executeDataTask(urlRequest, priority: priority)
                let responseHeaders = Self.extractHeaders(from: httpResponse)

                if (200..<300).contains(httpResponse.statusCode) {
                    let decompressedData: Data
                    if configuration.enableBrotliCompression {
                        decompressedData = try BlazeBrotliCodec.decompressIfNeeded(
                            rawData,
                            contentEncoding: responseHeaders["Content-Encoding"]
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
                            retryCount: totalRetries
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
                    let waitSeconds = configuration.networkRetryPolicy.delay
                    networkRetryCount += 1
                    totalRetries += 1
                    latestAttempt += 1
                    if waitSeconds > 0 {
                        try await Task.sleep(for: .seconds(waitSeconds))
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
                retryCount: retryCount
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
        priority: BlazeExecutionPriority
    ) async throws -> (Data, HTTPURLResponse) {
        let taskHolder = BlazeLock<URLSessionDataTask?>(nil)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = self.session.dataTask(with: urlRequest) { data, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard let httpResponse = response as? HTTPURLResponse else {
                        continuation.resume(throwing: BlazeError.invalidResponse)
                        return
                    }
                    continuation.resume(returning: (data ?? Data(), httpResponse))
                }
                task.priority = priority.urlSessionTaskPriority
                taskHolder.setValue(task)
                task.resume()
            }
        } onCancel: {
            taskHolder.value?.cancel()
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
