import Foundation

// MARK: - Streaming Disk Uploads, Downloads & Temporary Cleanup

extension BlazeClient {
    /// Validates that `resumeData` is a property-list dictionary containing CFNetwork download resume keys,
    /// avoiding `NSInvalidArgumentException` crashes inside `URLSession.downloadTask(withResumeData:)`.
    private static func isValidResumeData(_ resumeData: Data) -> Bool {
        guard !resumeData.isEmpty,
              let plist = try? PropertyListSerialization.propertyList(from: resumeData, options: [], format: nil),
              let dict = plist as? [String: Any] else {
            return false
        }
        if let urlString = dict["NSURLSessionDownloadURL"] as? String, !urlString.isEmpty {
            return true
        }
        if dict["NSURLSessionResumeCurrentRequest"] is Data || dict["NSURLSessionResumeOriginalRequest"] is Data {
            return true
        }
        return false
    }

    /// Re-adapts archived request headers inside CFNetwork `resumeData` (e.g., refreshed `Authorization`
    /// tokens on retry) without disturbing internal `Range` / `If-Range` resumption state.
    internal static func readaptedResumeData(_ resumeData: Data, using adaptedRequest: URLRequest) -> Data {
        guard let adaptedHeaders = adaptedRequest.allHTTPHeaderFields, !adaptedHeaders.isEmpty,
              let plist = try? PropertyListSerialization.propertyList(from: resumeData, options: [], format: nil),
              var dict = plist as? [String: Any] else {
            return resumeData
        }

        var modified = false
        for key in ["NSURLSessionResumeCurrentRequest", "NSURLSessionResumeOriginalRequest"] {
            guard let archivedReqData = dict[key] as? Data,
                  let decodedReq = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSURLRequest.self, from: archivedReqData),
                  let mutableReq = decodedReq.mutableCopy() as? NSMutableURLRequest else {
                continue
            }
            for (header, value) in adaptedHeaders {
                mutableReq.setValue(value, forHTTPHeaderField: header)
            }
            if let rearchived = try? NSKeyedArchiver.archivedData(withRootObject: mutableReq, requiringSecureCoding: true) {
                dict[key] = rearchived
                modified = true
            }
        }

        guard modified,
              let updatedData = try? PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0) else {
            return resumeData
        }
        return updatedData
    }

    /// Removes orphaned `blaze-upload-*` temporary files older than `age` seconds.
    @discardableResult
    public func cleanupStaleTemporaryUploadFiles(olderThan age: TimeInterval = 3600) -> Int {
        Self.cleanupStaleTemporaryUploadFiles(olderThan: age, in: FileManager.default.temporaryDirectory)
    }

    /// Asynchronously removes orphaned `blaze-upload-*` temporary files older than `age` seconds off the caller thread.
    @discardableResult
    public func cleanupStaleTemporaryUploadFilesAsync(olderThan age: TimeInterval = 3600) async -> Int {
        let dir = FileManager.default.temporaryDirectory
        return await Task(priority: .utility) {
            Self.cleanupStaleTemporaryUploadFiles(olderThan: age, in: dir)
        }.value
    }

    @discardableResult
    internal func cleanupStaleTemporaryUploadFiles(olderThan age: TimeInterval = 3600, in directory: URL) -> Int {
        Self.cleanupStaleTemporaryUploadFiles(olderThan: age, in: directory)
    }

    @discardableResult
    internal static func cleanupStaleTemporaryUploadFiles(olderThan age: TimeInterval = 3600, in directory: URL) -> Int {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else {
            return 0
        }
        let activePaths = activeTempUploadPaths.value
        let cutoff = Date().addingTimeInterval(-max(0, age))
        var removed = 0
        for item in items where item.lastPathComponent.hasPrefix("blaze-upload-") {
            guard !activePaths.contains(item.path) else { continue }
            if let modified = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
               modified <= cutoff,
               (try? fm.removeItem(at: item)) != nil {
                removed += 1
            }
        }
        return removed
    }

    /// Streams a large file / multipart upload directly from disk via `URLSession.uploadTask(with:fromFile:)`
    /// without loading large files into RAM, emitting incremental upload/download progress on `handle`.
    public func upload<R: BlazeRequest>(_ request: R) -> BlazeRequestHandle<R.Response> {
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

        let task = Task(priority: priority.taskPriority) { [weak self] () -> BlazeResponse<R.Response> in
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

            let emitUpload: @Sendable (BlazeTransferProgress) -> Void = { progress in
                uploadProgressLock.value?.yield(progress)
                progressLock.value?.yield(progress)
            }
            let emitDownload: @Sendable (BlazeTransferProgress) -> Void = { progress in
                downloadProgressLock.value?.yield(progress)
                progressLock.value?.yield(progress)
            }

            return try await self.performUploadRequest(
                request,
                requestID: requestID,
                priority: priority,
                uploadProgressHandler: emitUpload,
                downloadProgressHandler: emitDownload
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
            uploadProgress: uploadProgressStream,
            downloadProgress: downloadProgressStream,
            onCancel: { [weak self] in
                cancelToken.cancel()
                self?.requestRegistry.unregister(id: requestID)
            }
        )
    }

    /// Downloads a response directly to `destinationURL` using `URLSessionDownloadTask` through `BlazeResilientExecutor`
    /// (enforcing interceptors, circuit breaker, rate limiting, retries, `401` refresh, and metrics)
    /// with streaming progress and resumable `resumeData` cancellation support.
    public func download<R: BlazeRequest>(
        _ request: R,
        to destinationURL: URL,
        resumeData: Data? = nil
    ) -> BlazeDownloadHandle {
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

        let activeDownloadHolder = BlazeTaskHolder<URLSessionDownloadTask>()
        let cancelToken = BlazeCancelToken()
        requestRegistry.register(id: requestID, key: cancellationKey) {
            cancelToken.cancel()
        }

        let task = Task(priority: priority.taskPriority) { [weak self] () -> BlazeDownloadResult in
            guard let self else { throw BlazeError.cancelled }
            defer {
                progressLock.value?.finish()
                self.requestRegistry.unregister(id: requestID)
            }
            if cancelToken.isCancelled {
                throw BlazeError.cancelled
            }
            try Task.checkCancellation()

            let initStart = ContinuousClock.now
            let urlRequest = try self.buildURLRequest(request, includeEncodedBody: false)
            let initMs = initStart.duration(to: .now).milliseconds
            let endpoint = BlazeRuntimeSupport.targetEndpoint(for: urlRequest, fallbackBaseURL: self.configuration.baseURL)
            let attemptLock = BlazeLock(0)
            let latestResumeDataLock = BlazeLock<Data?>(resumeData)
            let delegate = self.trustDelegate
            let acceptableStatusCodes = request.acceptableStatusCodes ?? self.configuration.acceptableStatusCodes
            let emitProgress: @Sendable (BlazeTransferProgress) -> Void = { progress in
                progressLock.value?.yield(progress)
            }

            do {
                let requestRedirectPolicy = request.redirectPolicy
                let result = try await self.executor.execute(
                    requestID: requestID,
                    method: request.method,
                    baseRequest: urlRequest,
                    allowsRetry: request.allowsRetry,
                    allow304: false,
                    captureBackendErrorBody: self.configuration.captureBackendErrorBody,
                    additionalAdapters: request.requestAdapters,
                    additionalInterceptors: request.interceptors
                ) { adapted in
                    let attemptNumber = attemptLock.withLock { count -> Int in
                        let current = count
                        count += 1
                        return current
                    }
                    let attemptResume = latestResumeDataLock.withLock { current -> Data? in
                        let taken = current
                        current = nil
                        return taken
                    }
                    let resolvedResume: Data?
                    if let attemptResume {
                        resolvedResume = attemptNumber > 0
                            ? Self.readaptedResumeData(attemptResume, using: adapted)
                            : attemptResume
                    } else {
                        resolvedResume = nil
                    }

                    do {
                        let dlResult: BlazeDownloadResult
                        if resolvedResume == nil {
                            dlResult = try await self.performWithHTTP3Fallback(adapted) { req in
                                try await Self.executeDownloadTaskAttempt(
                                    req,
                                    requestID: requestID,
                                    destinationURL: destinationURL,
                                    resumeData: nil,
                                    acceptableStatusCodes: acceptableStatusCodes,
                                    isBackgroundSession: self.isBackgroundSession,
                                    priority: priority,
                                    redirectPolicy: requestRedirectPolicy,
                                    session: self.session,
                                    delegate: delegate,
                                    taskHolder: activeDownloadHolder,
                                    progressHandler: emitProgress
                                )
                            }
                        } else {
                            dlResult = try await Self.executeDownloadTaskAttempt(
                                adapted,
                                requestID: requestID,
                                destinationURL: destinationURL,
                                resumeData: resolvedResume,
                                acceptableStatusCodes: acceptableStatusCodes,
                                isBackgroundSession: self.isBackgroundSession,
                                priority: priority,
                                redirectPolicy: requestRedirectPolicy,
                                session: self.session,
                                delegate: delegate,
                                taskHolder: activeDownloadHolder,
                                progressHandler: emitProgress
                            )
                        }
                        return .success(
                            dlResult,
                            statusCode: dlResult.statusCode,
                            headers: dlResult.headers,
                            metrics: nil
                        )
                    } catch BlazeError.backendFailure(let statusCode, let responseHeaders, let bodyData) {
                        return .httpStatus(
                            statusCode: statusCode,
                            headers: responseHeaders,
                            bodyData: bodyData,
                            metrics: nil
                        )
                    } catch {
                        if let urlError = error as? URLError,
                           let partialResumeData = urlError.downloadTaskResumeData,
                           Self.isValidResumeData(partialResumeData) {
                            latestResumeDataLock.setValue(partialResumeData)
                        }
                        throw error
                    }
                }

                let downloadResult = try result.unwrappedSuccess()
                _ = await self.executor.recordSuccess(
                    requestID: requestID,
                    method: request.method,
                    host: endpoint.host,
                    path: endpoint.path,
                    statusCode: downloadResult.statusCode,
                    initMs: initMs,
                    networkMs: result.networkTimeMs,
                    backoffWaitMs: result.backoffWaitTimeMs,
                    parsingMs: 0,
                    retryCount: result.retryCount,
                    transport: downloadResult.transport ?? result.transport,
                    attemptMetrics: result.attemptMetrics,
                    context: result.lastContext,
                    additionalInterceptors: request.interceptors
                )
                return downloadResult
            } catch let failure as BlazeResilientFailure {
                await self.executor.recordFailure(
                    context: failure.context,
                    error: failure.error,
                    underlyingErrorInfo: failure.underlyingErrorInfo,
                    initMs: initMs,
                    networkMs: failure.networkTimeMs,
                    backoffWaitMs: failure.backoffWaitTimeMs,
                    parsingMs: 0,
                    retryCount: failure.retryCount,
                    transport: failure.transport,
                    attemptMetrics: failure.attemptMetrics,
                    host: failure.host,
                    path: failure.path,
                    method: request.method,
                    additionalInterceptors: request.interceptors
                )
                throw failure.error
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
                guard let dlTask = activeDownloadHolder.currentTask else {
                    cancelToken.cancel()
                    return nil
                }
                let resumeData = await dlTask.cancelByProducingResumeData()
                cancelToken.cancel()
                return resumeData
            }
        )
    }

    private static func executeDownloadTaskAttempt(
        _ adapted: URLRequest,
        requestID: UUID,
        destinationURL: URL,
        resumeData: Data?,
        acceptableStatusCodes: ClosedRange<Int>,
        isBackgroundSession: Bool,
        priority: BlazeExecutionPriority,
        redirectPolicy: BlazeRedirectPolicy? = nil,
        session: URLSession,
        delegate: BlazeDefaultTrustDelegate,
        taskHolder: BlazeTaskHolder<URLSessionDownloadTask>,
        progressHandler: @escaping @Sendable (BlazeTransferProgress) -> Void
    ) async throws -> BlazeDownloadResult {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let dlTask: URLSessionDownloadTask
                if let resumeData, Self.isValidResumeData(resumeData) {
                    dlTask = session.downloadTask(withResumeData: resumeData)
                } else {
                    dlTask = session.downloadTask(with: adapted)
                }
                dlTask.priority = priority.urlSessionTaskPriority
                if isBackgroundSession {
                    dlTask.taskDescription = destinationURL.absoluteString
                }
                if let redirectPolicy {
                    delegate.registerRedirectPolicy(forTaskIdentifier: dlTask.taskIdentifier, policy: redirectPolicy)
                }
                let reg = BlazeDefaultTrustDelegate.DownloadRegistration(
                    requestID: requestID,
                    destinationURL: destinationURL,
                    acceptableStatusCodes: acceptableStatusCodes,
                    progress: progressHandler,
                    continuation: continuation
                )
                delegate.registerDownload(forTaskIdentifier: dlTask.taskIdentifier, registration: reg)
                taskHolder.register(dlTask)
                delegate.notifyDidResumeTask(dlTask, requestID: requestID)
                dlTask.resume()
            }
        } onCancel: {
            if let dlTask = taskHolder.cancel() {
                delegate.notifyDidCancelTask(dlTask, requestID: requestID)
                _ = delegate.consumeMetrics(forTaskIdentifier: dlTask.taskIdentifier)
                if let reg = delegate.removeDownload(forTaskIdentifier: dlTask.taskIdentifier) {
                    reg.cancelAndResume()
                }
            }
        }
    }

    private func performUploadRequest<R: BlazeRequest>(
        _ request: R,
        requestID: UUID,
        priority: BlazeExecutionPriority,
        uploadProgressHandler: @escaping @Sendable (BlazeTransferProgress) -> Void,
        downloadProgressHandler: @escaping @Sendable (BlazeTransferProgress) -> Void
    ) async throws -> BlazeResponse<R.Response> {
        let initStart = ContinuousClock.now
        var baseURLRequest = try buildURLRequest(request, includeEncodedBody: false)
        guard request.body != nil else {
            throw BlazeError.encodingFailed("BlazeClient.upload(_:) requires a non-nil request body.")
        }

        let prepared = try await createSpilledUploadFile(for: request, into: &baseURLRequest)
        let uploadFileURL = prepared.uploadFileURL
        let tempFileToDelete = prepared.tempFileToDelete

        defer {
            Self.unregisterAndDeleteTempUpload(tempFileToDelete)
        }

        let initMs = initStart.duration(to: .now).milliseconds
        let requestRedirectPolicy = request.redirectPolicy
        return try await executePipeline(
            request: request,
            baseURLRequest: baseURLRequest,
            requestID: requestID,
            initMs: initMs,
            cacheKey: nil,
            cachePolicy: .networkOnly,
            transportCall: { adapted in
                try await self.performWithHTTP3Fallback(adapted) { req in
                    try await self.executeUploadTask(
                        req,
                        requestID: requestID,
                        fileURL: uploadFileURL,
                        priority: priority,
                        redirectPolicy: requestRedirectPolicy,
                        progressHandler: downloadProgressHandler,
                        uploadProgressHandler: uploadProgressHandler,
                        downloadProgressHandler: downloadProgressHandler
                    )
                }
            }
        )
    }

    internal func executeDataTask(
        _ urlRequest: URLRequest,
        requestID: UUID? = nil,
        priority: BlazeExecutionPriority,
        redirectPolicy: BlazeRedirectPolicy? = nil,
        progressHandler: @escaping @Sendable (BlazeTransferProgress) -> Void,
        uploadProgressHandler: (@Sendable (BlazeTransferProgress) -> Void)? = nil,
        downloadProgressHandler: (@Sendable (BlazeTransferProgress) -> Void)? = nil
    ) async throws -> (data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?) {
        guard !isBackgroundSession else {
            throw BlazeError.encodingFailed("Data tasks with completion handlers are unsupported on background URLSessions.")
        }
        let taskHolder = BlazeTaskHolder<URLSessionDataTask>()
        let delegate = self.trustDelegate
        let maxBodyBytes = configuration.maxResponseBodyBytes
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = self.session.dataTask(with: urlRequest)
                task.priority = priority.urlSessionTaskPriority
                if let redirectPolicy {
                    delegate.registerRedirectPolicy(forTaskIdentifier: task.taskIdentifier, policy: redirectPolicy)
                }
                let reg = BlazeDefaultTrustDelegate.UploadRegistration(
                    maxBodyBytes: maxBodyBytes,
                    continuation: continuation
                )
                if uploadProgressHandler != nil || downloadProgressHandler != nil {
                    if let uploadProgressHandler {
                        delegate.registerUploadProgressHandler(forTaskIdentifier: task.taskIdentifier, handler: uploadProgressHandler)
                    }
                    if let downloadProgressHandler {
                        delegate.registerDownloadProgressHandler(forTaskIdentifier: task.taskIdentifier, handler: downloadProgressHandler)
                    }
                } else {
                    delegate.registerProgressHandler(forTaskIdentifier: task.taskIdentifier, handler: progressHandler)
                }
                delegate.registerDataTask(
                    forTaskIdentifier: task.taskIdentifier,
                    requestID: requestID,
                    registration: reg
                )
                taskHolder.register(task)
                delegate.notifyDidResumeTask(task, requestID: requestID)
                task.resume()
            }
        } onCancel: {
            if let task = taskHolder.cancel() {
                delegate.notifyDidCancelTask(task, requestID: requestID)
                let reg = delegate.removeDataTask(forTaskIdentifier: task.taskIdentifier)
                _ = delegate.consumeMetrics(forTaskIdentifier: task.taskIdentifier)
                reg?.resume(with: .failure(BlazeError.cancelled))
            }
        }
    }

    internal func executeUploadTask(
        _ urlRequest: URLRequest,
        requestID: UUID? = nil,
        fileURL: URL,
        priority: BlazeExecutionPriority,
        redirectPolicy: BlazeRedirectPolicy? = nil,
        progressHandler: @escaping @Sendable (BlazeTransferProgress) -> Void,
        uploadProgressHandler: (@Sendable (BlazeTransferProgress) -> Void)? = nil,
        downloadProgressHandler: (@Sendable (BlazeTransferProgress) -> Void)? = nil
    ) async throws -> (data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?) {
        let taskHolder = BlazeTaskHolder<URLSessionUploadTask>()
        let delegate = self.trustDelegate
        let maxBodyBytes = configuration.maxResponseBodyBytes
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = self.session.uploadTask(with: urlRequest, fromFile: fileURL)
                task.priority = priority.urlSessionTaskPriority
                if let redirectPolicy {
                    delegate.registerRedirectPolicy(forTaskIdentifier: task.taskIdentifier, policy: redirectPolicy)
                }
                let reg = BlazeDefaultTrustDelegate.UploadRegistration(
                    maxBodyBytes: maxBodyBytes,
                    continuation: continuation
                )
                if uploadProgressHandler != nil || downloadProgressHandler != nil {
                    if let uploadProgressHandler {
                        delegate.registerUploadProgressHandler(forTaskIdentifier: task.taskIdentifier, handler: uploadProgressHandler)
                    }
                    if let downloadProgressHandler {
                        delegate.registerDownloadProgressHandler(forTaskIdentifier: task.taskIdentifier, handler: downloadProgressHandler)
                    }
                } else {
                    delegate.registerProgressHandler(forTaskIdentifier: task.taskIdentifier, handler: progressHandler)
                }
                delegate.registerUpload(
                    forTaskIdentifier: task.taskIdentifier,
                    requestID: requestID,
                    registration: reg
                )
                taskHolder.register(task)
                delegate.notifyDidResumeTask(task, requestID: requestID)
                task.resume()
            }
        } onCancel: {
            if let task = taskHolder.cancel() {
                delegate.notifyDidCancelTask(task, requestID: requestID)
                let reg = delegate.removeUpload(forTaskIdentifier: task.taskIdentifier)
                _ = delegate.consumeMetrics(forTaskIdentifier: task.taskIdentifier)
                reg?.resume(with: .failure(BlazeError.cancelled))
            }
        }
    }
}
