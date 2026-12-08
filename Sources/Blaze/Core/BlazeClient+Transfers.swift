import Foundation

// MARK: - Streaming Uploads, Downloads & Server-Sent Events (SRP Split)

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

    /// Streams a large file / multipart upload directly from disk via `URLSession.uploadTask(with:fromFile:)`
    /// without loading large files into RAM, emitting incremental upload progress on `handle.progress`.
    public func upload<R: BlazeRequest>(_ request: R) -> BlazeRequestHandle<R.Response> {
        let requestID = UUID()
        let priority = request.executionPriority ?? configuration.defaultPriority
        let cancellationKey = request.cancellationKey

        let progressLock = BlazeLock<AsyncStream<BlazeTransferProgress>.Continuation?>(nil)
        let progressStream = AsyncStream<BlazeTransferProgress> { continuation in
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
            continuation.onTermination = { _ in
                progressLock.setValue(nil)
            }
        }

        let activeDownloadHolder = BlazeTaskHolder<URLSessionDownloadTask>()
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
            let adapted = try await self.executor.adaptRequest(
                urlRequest,
                requestID: requestID,
                method: request.method,
                attempt: 0
            )
            let delegate = self.trustDelegate

            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let dlTask: URLSessionDownloadTask
                    if let resumeData, Self.isValidResumeData(resumeData) {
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
                    activeDownloadHolder.register(dlTask)
                    dlTask.resume()
                }
            } onCancel: {
                activeDownloadHolder.cancel()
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
                guard let dlTask = activeDownloadHolder.currentTask else { return nil }
                return await dlTask.cancelByProducingResumeData()
            }
        )
    }

    /// Streams raw response chunks as they arrive over the socket.
    public func streamBytes<R: BlazeRequest>(_ request: R) -> AsyncThrowingStream<Data, Error> {
        let requestID = UUID()
        let priority = request.executionPriority ?? configuration.defaultPriority
        return AsyncThrowingStream { continuation in
            let cancelToken = BlazeCancelToken()
            let runner = Task.detached(priority: priority.taskPriority) { [self] in
                do {
                    try Task.checkCancellation()
                    if cancelToken.isCancelled {
                        continuation.finish(throwing: BlazeError.cancelled)
                        return
                    }
                    let baseReq = try self.buildURLRequest(request)
                    let adapted = try await self.executor.adaptRequest(
                        baseReq,
                        requestID: requestID,
                        method: request.method,
                        attempt: 0
                    )
                    try Task.checkCancellation()
                    if cancelToken.isCancelled {
                        continuation.finish(throwing: BlazeError.cancelled)
                        return
                    }
                    let dataTask = self.session.dataTask(with: adapted)
                    dataTask.priority = priority.urlSessionTaskPriority
                    self.trustDelegate.registerStream(
                        forTaskIdentifier: dataTask.taskIdentifier,
                        continuation: continuation
                    )
                    cancelToken.attach { [weak self, weak dataTask] in
                        if let taskID = dataTask?.taskIdentifier {
                            self?.trustDelegate.removeStream(forTaskIdentifier: taskID)
                        }
                        dataTask?.cancel()
                    }
                    if !cancelToken.isCancelled {
                        dataTask.resume()
                    }
                } catch {
                    continuation.finish(throwing: BlazeError.classify(error))
                }
            }
            continuation.onTermination = { _ in
                runner.cancel()
                cancelToken.cancel()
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

    // MARK: - Internal Upload & Session Tasks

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
            cacheKey: nil,
            cachePolicy: .networkOnly,
            transportCall: { adapted in
                try await self.executeUploadTask(adapted, fileURL: uploadFileURL, priority: priority, progressHandler: progressHandler)
            }
        )
    }

    internal func executeDataTask(
        _ urlRequest: URLRequest,
        priority: BlazeExecutionPriority,
        progressHandler: @escaping @Sendable (BlazeTransferProgress) -> Void
    ) async throws -> (data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?) {
        let taskHolder = BlazeTaskHolder<URLSessionDataTask>()
        let delegate = self.trustDelegate
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = self.session.dataTask(with: urlRequest) { data, response, error in
                    let taskID = taskHolder.currentTask?.taskIdentifier ?? -1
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
                taskHolder.register(task)
                task.resume()
            }
        } onCancel: {
            if let task = taskHolder.cancel() {
                _ = delegate.consumeMetrics(forTaskIdentifier: task.taskIdentifier)
            }
        }
    }

    private func executeUploadTask(
        _ urlRequest: URLRequest,
        fileURL: URL,
        priority: BlazeExecutionPriority,
        progressHandler: @escaping @Sendable (BlazeTransferProgress) -> Void
    ) async throws -> (data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?) {
        let taskHolder = BlazeTaskHolder<URLSessionUploadTask>()
        let delegate = self.trustDelegate
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = self.session.uploadTask(with: urlRequest, fromFile: fileURL) { data, response, error in
                    let taskID = taskHolder.currentTask?.taskIdentifier ?? -1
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
                taskHolder.register(task)
                task.resume()
            }
        } onCancel: {
            if let task = taskHolder.cancel() {
                _ = delegate.consumeMetrics(forTaskIdentifier: task.taskIdentifier)
            }
        }
    }
}
