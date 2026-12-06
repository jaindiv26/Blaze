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

/// URLSession delegate guaranteeing NO SSL pinning (standard OS TLS validation only),
/// while handling metrics collection, upload/download progress, redirect policies,
/// byte streaming (`dataTask`), file downloads (`downloadTask`), and background session events.
internal final class BlazeDefaultTrustDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, URLSessionDataDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
    struct StreamRegistration: Sendable {
        let continuation: AsyncThrowingStream<Data, Error>.Continuation
    }

    final class DownloadRegistration: @unchecked Sendable {
        let requestID: UUID
        let destinationURL: URL
        let progress: @Sendable (BlazeTransferProgress) -> Void
        let continuation: CheckedContinuation<BlazeDownloadResult, Error>
        var completed = false
        var downloadError: Error?

        init(
            requestID: UUID,
            destinationURL: URL,
            progress: @escaping @Sendable (BlazeTransferProgress) -> Void,
            continuation: CheckedContinuation<BlazeDownloadResult, Error>
        ) {
            self.requestID = requestID
            self.destinationURL = destinationURL
            self.progress = progress
            self.continuation = continuation
        }
    }

    private let redirectPolicy: BlazeRedirectPolicy
    private let metricsByTaskID = BlazeLock<[Int: URLSessionTaskMetrics]>([:])
    private let progressHandlersByTaskID = BlazeLock<[Int: @Sendable (BlazeTransferProgress) -> Void]>([:])
    private let streamByTaskID = BlazeLock<[Int: StreamRegistration]>([:])
    private let downloadByTaskID = BlazeLock<[Int: DownloadRegistration]>([:])
    private let backgroundHandlerLock = BlazeLock<(@Sendable () -> Void)?>(nil)

    init(redirectPolicy: BlazeRedirectPolicy = .followAll) {
        self.redirectPolicy = redirectPolicy
    }

    func setBackgroundCompletionHandler(_ handler: @escaping @Sendable () -> Void) {
        backgroundHandlerLock.setValue(handler)
    }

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

    func registerStream(
        forTaskIdentifier identifier: Int,
        continuation: AsyncThrowingStream<Data, Error>.Continuation
    ) {
        streamByTaskID.withLock { $0[identifier] = StreamRegistration(continuation: continuation) }
    }

    func removeStream(forTaskIdentifier identifier: Int) {
        _ = streamByTaskID.withLock { $0.removeValue(forKey: identifier) }
    }

    func registerDownload(
        forTaskIdentifier identifier: Int,
        registration: DownloadRegistration
    ) {
        downloadByTaskID.withLock { $0[identifier] = registration }
    }

    // MARK: TLS (No Pinning)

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

    // MARK: Redirects

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        switch redirectPolicy {
        case .followAll:
            completionHandler(request)
        case .deny:
            completionHandler(nil)
        case .followSameHostOnly:
            let origScheme = task.originalRequest?.url?.scheme?.lowercased()
            let origHost = task.originalRequest?.url?.host?.lowercased()
            let newScheme = request.url?.scheme?.lowercased()
            let newHost = request.url?.host?.lowercased()
            if origScheme == newScheme && origHost == newHost {
                completionHandler(request)
            } else {
                completionHandler(nil)
            }
        }
    }

    // MARK: Metrics & Upload Progress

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

    // MARK: Byte Streaming Delegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let reg = streamByTaskID.value[dataTask.taskIdentifier] else {
            completionHandler(.allow)
            return
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            streamByTaskID.withLock { _ = $0.removeValue(forKey: dataTask.taskIdentifier) }
            reg.continuation.finish(throwing: BlazeError.invalidResponse)
            completionHandler(.cancel)
            return
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            let headers = BlazeClient.extractHeaders(from: httpResponse)
            streamByTaskID.withLock { _ = $0.removeValue(forKey: dataTask.taskIdentifier) }
            reg.continuation.finish(
                throwing: BlazeError.backendFailure(statusCode: httpResponse.statusCode, headers: headers)
            )
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if let reg = streamByTaskID.value[dataTask.taskIdentifier] {
            reg.continuation.yield(data)
        }
    }

    // MARK: Download Delegate

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if let reg = downloadByTaskID.value[downloadTask.taskIdentifier] {
            reg.progress(
                BlazeTransferProgress(
                    bytesTransferred: totalBytesWritten,
                    totalBytesExpected: totalBytesExpectedToWrite
                )
            )
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let registration = downloadByTaskID.withLock { $0.removeValue(forKey: downloadTask.taskIdentifier) }
        guard let registration else { return }

        guard let httpResponse = downloadTask.response as? HTTPURLResponse else {
            registration.completed = true
            registration.continuation.resume(throwing: BlazeError.invalidResponse)
            return
        }

        let responseHeaders = BlazeClient.extractHeaders(from: httpResponse)
        guard (200..<300).contains(httpResponse.statusCode) else {
            let bodyData = try? Data(contentsOf: location)
            registration.completed = true
            registration.continuation.resume(
                throwing: BlazeError.backendFailure(
                    statusCode: httpResponse.statusCode,
                    headers: responseHeaders,
                    bodyData: bodyData
                )
            )
            return
        }

        do {
            let fm = FileManager.default
            let parent = registration.destinationURL.deletingLastPathComponent()
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            if fm.fileExists(atPath: registration.destinationURL.path) {
                try fm.removeItem(at: registration.destinationURL)
            }
            try fm.moveItem(at: location, to: registration.destinationURL)
            registration.completed = true
            registration.continuation.resume(
                returning: BlazeDownloadResult(
                    requestID: registration.requestID,
                    fileURL: registration.destinationURL,
                    statusCode: httpResponse.statusCode,
                    headers: responseHeaders,
                    sourceURL: httpResponse.url
                )
            )
        } catch {
            registration.completed = true
            registration.continuation.resume(throwing: BlazeError.classify(error))
        }
    }

    // MARK: Task Completion & Background Session

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let taskID = task.taskIdentifier

        if let streamReg = streamByTaskID.withLock({ $0.removeValue(forKey: taskID) }) {
            if let error {
                streamReg.continuation.finish(throwing: BlazeError.classify(error))
            } else {
                streamReg.continuation.finish()
            }
        }

        if let downloadReg = downloadByTaskID.withLock({ $0.removeValue(forKey: taskID) }), !downloadReg.completed {
            downloadReg.completed = true
            if let error {
                downloadReg.continuation.resume(throwing: BlazeError.classify(error))
            } else {
                downloadReg.continuation.resume(throwing: BlazeError.invalidResponse)
            }
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let handler = backgroundHandlerLock.withLock { current -> (@Sendable () -> Void)? in
            let copy = current
            current = nil
            return copy
        }
        if let handler {
            DispatchQueue.main.async {
                handler()
            }
        }
    }
}

/// Swift 6 structured-concurrency HTTP network client.
public final class BlazeClient: @unchecked Sendable {
    public static let didPurgeMemoryNotification = Notification.Name("BlazeClientDidPurgeMemoryNotification")

    public let configuration: BlazeConfiguration
    public let hostManager: BlazeHostManager
    public let userAgentProvider: BlazeUserAgentProvider
    public let metrics: BlazeMetricTracker
    public let debouncer: BlazeDebouncer
    public let circuitBreaker: BlazeCircuitBreaker?
    public let rateLimiter: BlazeRateLimiter?

    private let requestRegistry: BlazeRequestRegistry
    private let coalescer: BlazeInFlightCoalescer
    private let authCoordinator: BlazeAuthRefreshCoordinator
    private let responseCache: BlazeResponseCache
    private let diskCache: BlazeAPIDiskCache?
    private var memoryPressureMonitor: BlazeMemoryPressureMonitor?
    private let purgeCountLock = BlazeLock(0)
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
        self.circuitBreaker = configuration.circuitBreakerPolicy.map { BlazeCircuitBreaker(policy: $0) }
        self.rateLimiter = configuration.rateLimiterPolicy.map { BlazeRateLimiter(policy: $0) }
        self.requestRegistry = BlazeRequestRegistry()
        self.coalescer = BlazeInFlightCoalescer()
        self.authCoordinator = BlazeAuthRefreshCoordinator()
        self.responseCache = BlazeResponseCache(maxBytes: configuration.responseCacheMemoryLimitBytes)
        self.diskCache = (configuration.enablePersistentResponseCache && configuration.responseCacheDiskLimitBytes > 0)
            ? BlazeAPIDiskCache(namespace: configuration.responseCacheNamespace, maxBytes: configuration.responseCacheDiskLimitBytes)
            : nil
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

        let sessionConfig: URLSessionConfiguration
        if let bgID = configuration.backgroundSessionIdentifier, !bgID.isEmpty {
            let bgConfig = URLSessionConfiguration.background(withIdentifier: bgID)
            bgConfig.sharedContainerIdentifier = configuration.sharedContainerIdentifier
            sessionConfig = bgConfig
        } else {
            sessionConfig = URLSessionConfiguration.ephemeral
        }
        sessionConfig.timeoutIntervalForRequest = configuration.requestTimeout
        sessionConfig.timeoutIntervalForResource = configuration.resourceTimeout
        sessionConfig.waitsForConnectivity = false
        // Explicitly do NOT set httpAdditionalHeaders so session state can never bleed headers.
        sessionConfig.httpAdditionalHeaders = nil
        if let protocolClasses = configuration.protocolClasses {
            sessionConfig.protocolClasses = protocolClasses
        }

        let delegate = BlazeDefaultTrustDelegate(redirectPolicy: configuration.redirectPolicy)
        let delegateQueue = OperationQueue()
        delegateQueue.name = "com.blaze.api.urlsession"
        delegateQueue.qualityOfService = .utility
        delegateQueue.maxConcurrentOperationCount = 4

        self.trustDelegate = delegate
        self.session = URLSession(configuration: sessionConfig, delegate: delegate, delegateQueue: delegateQueue)

        self.memoryPressureMonitor = BlazeMemoryPressureMonitor(
            enabled: configuration.enableAutomaticMemoryWarningPurge
        ) { [weak self] reason in
            self?.purgeInMemoryAssets(reason: reason)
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
        responseCache.purgeAll()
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
        diskCache?.clearAll()
    }

    public var memoryPurgeCount: Int {
        purgeCountLock.value
    }

    public var cachedResponseCount: Int {
        responseCache.currentEntryCount
    }

    public var diskCachedResponseCount: Int {
        diskCache?.entryCount ?? 0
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
                let coalescingKey = try self.cacheKey(for: request)
                return try await self.coalescer.run(key: coalescingKey, priority: priority.taskPriority) {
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

    /// Streams a large file / multipart upload directly from disk via `URLSession.uploadTask(with:fromFile:)`
    /// without loading large files into RAM, emitting incremental upload progress on `handle.progress`.
    public func upload<R: BlazeRequest>(_ request: R) -> BlazeRequestHandle<R.Response> {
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
            return try await self.performUploadRequest(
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

    /// Downloads a response directly to `destinationURL` using `URLSessionDownloadTask` with streaming progress
    /// and resumable `resumeData` cancellation support.
    public func download<R: BlazeRequest>(
        _ request: R,
        to destinationURL: URL,
        resumeData: Data? = nil
    ) -> BlazeDownloadHandle {
        let requestID = UUID()
        let priority = request.executionPriority ?? configuration.defaultPriority
        let cancellationKey = request.cancellationKey

        let progressLock = BlazeLock<AsyncStream<BlazeTransferProgress>.Continuation?>(nil)
        let progressStream = AsyncStream<BlazeTransferProgress> { continuation in
            progressLock.setValue(continuation)
        }

        let activeDownloadTaskLock = BlazeLock<URLSessionDownloadTask?>(nil)
        let cancelToken = BlazeCancelToken()
        requestRegistry.register(id: requestID, key: cancellationKey) {
            cancelToken.cancel()
        }

        let task = Task.detached(priority: priority.taskPriority) { [self] () -> BlazeDownloadResult in
            defer {
                progressLock.value?.finish()
                self.requestRegistry.unregister(id: requestID)
            }
            try Task.checkCancellation()
            if cancelToken.isCancelled {
                throw BlazeError.cancelled
            }

            let urlRequest = try self.buildURLRequest(request, includeEncodedBody: false)
            let adapted = try await self.adaptRequest(
                urlRequest,
                requestID: requestID,
                method: request.method,
                attempt: 0
            )
            let delegate = self.trustDelegate

            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let dlTask: URLSessionDownloadTask
                    if let resumeData {
                        dlTask = self.session.downloadTask(withResumeData: resumeData)
                    } else {
                        dlTask = self.session.downloadTask(with: adapted)
                    }
                    dlTask.priority = priority.urlSessionTaskPriority
                    let reg = BlazeDefaultTrustDelegate.DownloadRegistration(
                        requestID: requestID,
                        destinationURL: destinationURL,
                        progress: { progress in
                            progressLock.value?.yield(progress)
                        },
                        continuation: continuation
                    )
                    delegate.registerDownload(forTaskIdentifier: dlTask.taskIdentifier, registration: reg)
                    activeDownloadTaskLock.setValue(dlTask)
                    dlTask.resume()
                }
            } onCancel: {
                activeDownloadTaskLock.value?.cancel()
            }
        }

        cancelToken.attach {
            task.cancel()
        }

        return BlazeDownloadHandle(
            requestID: requestID,
            cancellationKey: cancellationKey,
            progress: progressStream,
            task: task,
            onCancel: { [weak self] in
                cancelToken.cancel()
                self?.requestRegistry.unregister(id: requestID)
            },
            onCancelProducingResumeData: { [weak self] in
                self?.requestRegistry.unregister(id: requestID)
                guard let dlTask = activeDownloadTaskLock.value else { return nil }
                return await dlTask.cancelByProducingResumeData()
            }
        )
    }

    /// Streams raw response chunks as they arrive over the socket.
    public func streamBytes<R: BlazeRequest>(_ request: R) -> AsyncThrowingStream<Data, Error> {
        let requestID = UUID()
        let priority = request.executionPriority ?? configuration.defaultPriority
        return AsyncThrowingStream { continuation in
            let runner = Task.detached(priority: priority.taskPriority) { [self] in
                do {
                    let baseReq = try self.buildURLRequest(request)
                    let adapted = try await self.adaptRequest(
                        baseReq,
                        requestID: requestID,
                        method: request.method,
                        attempt: 0
                    )
                    let dataTask = self.session.dataTask(with: adapted)
                    dataTask.priority = priority.urlSessionTaskPriority
                    self.trustDelegate.registerStream(
                        forTaskIdentifier: dataTask.taskIdentifier,
                        continuation: continuation
                    )
                    continuation.onTermination = { [weak self, weak dataTask] _ in
                        if let taskID = dataTask?.taskIdentifier {
                            self?.trustDelegate.removeStream(forTaskIdentifier: taskID)
                        }
                        dataTask?.cancel()
                    }
                    dataTask.resume()
                } catch {
                    continuation.finish(throwing: BlazeError.classify(error))
                }
            }
            continuation.onTermination = { _ in
                runner.cancel()
            }
        }
    }

    /// Streams parsed Server-Sent Events (`text/event-stream`) from an endpoint.
    public func streamSSE<R: BlazeRequest>(_ request: R) -> AsyncThrowingStream<BlazeSSEEvent, Error> {
        let priority = request.executionPriority ?? configuration.defaultPriority
        return AsyncThrowingStream { continuation in
            let task = Task.detached(priority: priority.taskPriority) {
                var parser = BlazeSSEParser()
                do {
                    for try await chunk in self.streamBytes(request) {
                        for event in parser.feed(chunk) {
                            continuation.yield(event)
                        }
                    }
                    for event in parser.finish() {
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: BlazeError.classify(error))
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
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
    public func buildURLRequest<R: BlazeRequest>(_ request: R, includeEncodedBody: Bool = true) throws -> URLRequest {
        if !request.method.allowsRequestBody && request.body != nil {
            throw BlazeError.encodingFailed("HTTP \(request.method.rawValue) requests must not carry a request body.")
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

        if let idempotencyKey = request.idempotencyKey, !idempotencyKey.isEmpty {
            isolatedHeaders.set("Idempotency-Key", value: idempotencyKey)
        }

        // Request-specific headers take highest precedence without touching configuration.commonHeaders.
        isolatedHeaders = isolatedHeaders.merging(request.headers)

        if let body = request.body {
            let encoder = request.contentType.makeEncoder()
            if includeEncodedBody {
                let rawEncoded = try encoder.encode(body)
                let shouldCompress = request.compressBody ?? configuration.enableRequestBodyCompression
                if shouldCompress && !rawEncoded.isEmpty {
                    urlRequest.httpBody = try BlazeBrotliCodec.compress(rawEncoded)
                    if isolatedHeaders["Content-Encoding"] == nil {
                        isolatedHeaders.set("Content-Encoding", value: "br")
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

    // MARK: - Private Pipeline

    private func cacheKey<R: BlazeRequest>(for request: R) throws -> String {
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

    private func performUploadRequest<R: BlazeRequest>(
        _ request: R,
        requestID: UUID,
        priority: BlazeExecutionPriority,
        progressHandler: @escaping @Sendable (BlazeTransferProgress) -> Void
    ) async throws -> BlazeResponse<R.Response> {
        let initStart = ContinuousClock.now
        var baseURLRequest = try buildURLRequest(request, includeEncodedBody: false)

        let uploadFileURL: URL
        var tempFileToDelete: URL?

        switch request.body {
        case .fileURL(let url):
            uploadFileURL = url
        case .multipartParts, .formFields:
            let encoder = (request.contentType.makeEncoder() as? BlazeMultipartBodyEncoder)
                ?? BlazeMultipartBodyEncoder()
            baseURLRequest.setValue(encoder.contentTypeHeader, forHTTPHeaderField: "Content-Type")
            let generated = try encoder.encodeToTemporaryFile(request.body!)
            uploadFileURL = generated
            tempFileToDelete = generated
        case .some(let otherBody):
            let encoded = try request.contentType.makeEncoder().encode(otherBody)
            let generated = FileManager.default.temporaryDirectory
                .appendingPathComponent("blaze-upload-\(UUID().uuidString).bin")
            try encoded.write(to: generated, options: [.atomic])
            uploadFileURL = generated
            tempFileToDelete = generated
        case .none:
            throw BlazeError.encodingFailed("BlazeClient.upload(_:) requires a non-nil request body.")
        }

        defer {
            if let tempFileToDelete {
                try? FileManager.default.removeItem(at: tempFileToDelete)
            }
        }

        let initMs = initStart.duration(to: .now).milliseconds
        return try await executePipeline(
            request: request,
            baseURLRequest: baseURLRequest,
            requestID: requestID,
            initMs: initMs,
            priority: priority,
            cacheKey: nil,
            cachePolicy: .networkOnly,
            progressHandler: progressHandler,
            transportCall: { adapted in
                try await self.executeUploadTask(adapted, fileURL: uploadFileURL, priority: priority, progressHandler: progressHandler)
            }
        )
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
        let effectiveCachePolicy = (request.method == .get && request.body == nil)
            ? (request.cachePolicy ?? configuration.defaultCachePolicy)
            : .networkOnly
        let resolvedCacheKey = (effectiveCachePolicy != .networkOnly)
            ? (try? cacheKey(for: request))
            : nil

        // Fast-path RAM -> Disk cache hit (Disk uses .mappedIfSafe and survives OOM purges)
        if let resolvedCacheKey,
           case .returnCacheDataElseLoad(let maxAge) = effectiveCachePolicy,
           let cached = cachedResponse(for: resolvedCacheKey) {
            let isFresh = maxAge.map { Date().timeIntervalSince(cached.cachedAt) <= $0 } ?? true
            if isFresh {
                let decoded = try decodePayload(R.Response.self, data: cached.data, statusCode: cached.statusCode)
                return BlazeResponse(
                    requestID: requestID,
                    value: decoded.value,
                    statusCode: cached.statusCode,
                    headers: cached.headers,
                    url: cached.url,
                    metric: nil
                )
            }
        }

        return try await executePipeline(
            request: request,
            baseURLRequest: baseURLRequest,
            requestID: requestID,
            initMs: initMs,
            priority: priority,
            cacheKey: resolvedCacheKey,
            cachePolicy: effectiveCachePolicy,
            progressHandler: progressHandler,
            transportCall: { adapted in
                try await self.executeDataTask(adapted, priority: priority, progressHandler: progressHandler)
            }
        )
    }

    private func executePipeline<R: BlazeRequest>(
        request: R,
        baseURLRequest: URLRequest,
        requestID: UUID,
        initMs: Double,
        priority: BlazeExecutionPriority,
        cacheKey: String?,
        cachePolicy: BlazeAPICachePolicy,
        progressHandler: @escaping @Sendable (BlazeTransferProgress) -> Void,
        transportCall: (URLRequest) async throws -> (data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?)
    ) async throws -> BlazeResponse<R.Response> {
        let networkStart = ContinuousClock.now
        var backendRetryCount = 0
        var networkRetryCount = 0
        var authRefreshCount = 0
        var totalRetries = 0
        var latestAttempt = 0
        var lastTransport: BlazeTransportMetrics?

        while true {
            try Task.checkCancellation()

            var outboundRequest = baseURLRequest
            let cachedForRevalidation = (cachePolicy == .revalidateETag) ? cacheKey.flatMap { cachedResponse(for: $0) } : nil
            if let cachedForRevalidation {
                if let etag = cachedForRevalidation.etag, !etag.isEmpty {
                    outboundRequest.setValue(etag, forHTTPHeaderField: "If-None-Match")
                } else if let lastModified = cachedForRevalidation.lastModified, !lastModified.isEmpty {
                    outboundRequest.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
                }
            }

            let adaptedRequest = try await adaptRequest(
                outboundRequest,
                requestID: requestID,
                method: request.method,
                attempt: latestAttempt
            )
            let resolvedHeaders = Self.extractHeaders(from: adaptedRequest.allHTTPHeaderFields)
            let targetURL = adaptedRequest.url ?? configuration.baseURL
            let host = targetURL.host ?? ""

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
                if let breaker = circuitBreaker, !host.isEmpty {
                    try await breaker.checkAvailability(for: host)
                }
                if let limiter = rateLimiter, !host.isEmpty {
                    try await limiter.acquire(host: host)
                }

                let execution: (data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?)
                do {
                    execution = try await transportCall(adaptedRequest)
                    if let limiter = rateLimiter, !host.isEmpty {
                        await limiter.release(host: host)
                    }
                } catch {
                    if let limiter = rateLimiter, !host.isEmpty {
                        await limiter.release(host: host)
                    }
                    throw error
                }

                let rawData = execution.data
                let httpResponse = execution.response
                let taskMetrics = execution.metrics
                let transport = taskMetrics.map { BlazeTransportMetrics.from($0) }
                lastTransport = transport

                let responseHeaders = Self.extractHeaders(from: httpResponse)

                // Handle 304 Not Modified revalidation against in-memory API cache
                if httpResponse.statusCode == 304, let cached = cachedForRevalidation {
                    if let breaker = circuitBreaker, !host.isEmpty {
                        await breaker.recordSuccess(for: host)
                    }
                    let networkMs = networkStart.duration(to: .now).milliseconds
                    let decoded = try decodePayload(R.Response.self, data: cached.data, statusCode: cached.statusCode)
                    let mergedHeaders = cached.headers.merging(responseHeaders)
                    storeCachedResponse(
                        BlazeCachedAPIResponse(
                            data: cached.data,
                            statusCode: cached.statusCode,
                            headers: mergedHeaders,
                            url: cached.url,
                            cachedAt: Date(),
                            etag: responseHeaders["ETag"] ?? cached.etag,
                            lastModified: responseHeaders["Last-Modified"] ?? cached.lastModified
                        ),
                        for: cacheKey!
                    )
                    let metric = await recordSuccessMetric(
                        requestID: requestID,
                        method: request.method,
                        host: host,
                        path: targetURL.path,
                        statusCode: 304,
                        initMs: initMs,
                        networkMs: networkMs,
                        parsingMs: decoded.parsingMs,
                        retryCount: totalRetries,
                        transport: transport,
                        context: context
                    )
                    return BlazeResponse(
                        requestID: requestID,
                        value: decoded.value,
                        statusCode: cached.statusCode,
                        headers: mergedHeaders,
                        url: httpResponse.url ?? cached.url,
                        metric: metric
                    )
                }

                if (200..<300).contains(httpResponse.statusCode) {
                    if let breaker = circuitBreaker, !host.isEmpty {
                        await breaker.recordSuccess(for: host)
                    }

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

                    if let cacheKey, cachePolicy != .networkOnly {
                        storeCachedResponse(
                            BlazeCachedAPIResponse(
                                data: decompressedData,
                                statusCode: httpResponse.statusCode,
                                headers: responseHeaders,
                                url: httpResponse.url,
                                cachedAt: Date(),
                                etag: responseHeaders["ETag"],
                                lastModified: responseHeaders["Last-Modified"]
                            ),
                            for: cacheKey
                        )
                    }

                    let networkMs = networkStart.duration(to: .now).milliseconds
                    let decoded = try decodePayload(
                        R.Response.self,
                        data: decompressedData,
                        statusCode: httpResponse.statusCode
                    )

                    let metric = await recordSuccessMetric(
                        requestID: requestID,
                        method: request.method,
                        host: host,
                        path: targetURL.path,
                        statusCode: httpResponse.statusCode,
                        initMs: initMs,
                        networkMs: networkMs,
                        parsingMs: decoded.parsingMs,
                        retryCount: totalRetries,
                        transport: transport,
                        context: context
                    )

                    return BlazeResponse(
                        requestID: requestID,
                        value: decoded.value,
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

                if let breaker = circuitBreaker, !host.isEmpty {
                    await breaker.recordFailure(for: host, statusCode: httpResponse.statusCode)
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

                let errorBody = configuration.captureBackendErrorBody ? rawData : nil
                throw BlazeError.backendFailure(
                    statusCode: httpResponse.statusCode,
                    headers: responseHeaders,
                    bodyData: errorBody
                )
            } catch {
                let classified = BlazeError.classify(error)

                if case .networkFailure(let urlError) = classified {
                    if let breaker = circuitBreaker, !host.isEmpty, urlError.code != .cancelled {
                        await breaker.recordFailure(for: host, statusCode: nil)
                    }
                    if request.allowsRetry,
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
                    host: host,
                    path: targetURL.path,
                    method: request.method
                )
                throw classified
            }
        }
    }

    private func cachedResponse(for key: String) -> BlazeCachedAPIResponse? {
        if let inMemory = responseCache.entry(for: key) {
            return inMemory
        }
        if let onDisk = diskCache?.entry(for: key) {
            responseCache.store(onDisk, for: key)
            return onDisk
        }
        return nil
    }

    private func storeCachedResponse(_ entry: BlazeCachedAPIResponse, for key: String) {
        responseCache.store(entry, for: key)
        diskCache?.store(entry, for: key)
    }

    private func decodePayload<T: Decodable>(
        _ type: T.Type,
        data: Data,
        statusCode: Int
    ) throws -> (value: T, parsingMs: Double) {
        if type == BlazeEmptyResponse.self && (data.isEmpty || statusCode == 204 || statusCode == 205) {
            return (BlazeEmptyResponse() as! T, 0)
        }
        let parseStart = ContinuousClock.now
        let value = try jsonParser.decode(type, from: data)
        let parsingMs = parseStart.duration(to: .now).milliseconds
        return (value, parsingMs)
    }

    private func recordSuccessMetric(
        requestID: UUID,
        method: BlazeHTTPMethod,
        host: String,
        path: String,
        statusCode: Int,
        initMs: Double,
        networkMs: Double,
        parsingMs: Double,
        retryCount: Int,
        transport: BlazeTransportMetrics?,
        context: BlazeInterceptorRequestContext
    ) async -> BlazeAPIMetric? {
        let metric: BlazeAPIMetric?
        if configuration.enableMetricsTracking {
            let recorded = BlazeAPIMetric(
                requestID: requestID,
                method: method,
                host: host,
                path: path,
                statusCode: statusCode,
                outcome: .success,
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

        let logEntry = BlazeNetworkLogEntry(
            context: context,
            status: .success,
            httpStatusCode: statusCode,
            errorType: nil,
            metric: metric
        )
        for interceptor in interceptors {
            await interceptor.didComplete(entry: logEntry)
        }
        return metric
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

    private func executeUploadTask(
        _ urlRequest: URLRequest,
        fileURL: URL,
        priority: BlazeExecutionPriority,
        progressHandler: @escaping @Sendable (BlazeTransferProgress) -> Void
    ) async throws -> (data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?) {
        let taskHolder = BlazeLock<URLSessionUploadTask?>(nil)
        let delegate = self.trustDelegate
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = self.session.uploadTask(with: urlRequest, fromFile: fileURL) { data, response, error in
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

    internal static func extractHeaders(from response: HTTPURLResponse) -> BlazeHeaders {
        extractHeaders(from: response.allHeaderFields as? [String: String])
    }

    internal static func extractHeaders(from fields: [String: String]?) -> BlazeHeaders {
        var headers = BlazeHeaders()
        guard let fields else { return headers }
        for (key, value) in fields {
            headers.set(key, value: value)
        }
        return headers
    }
}
