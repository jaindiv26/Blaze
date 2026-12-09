import Foundation

// MARK: - Streaming Uploads, Downloads, NDJSON & Server-Sent Events (SRP Split)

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

    /// Removes orphaned `blaze-upload-*` temporary files older than `age` seconds.
    @discardableResult
    public func cleanupStaleTemporaryUploadFiles(olderThan age: TimeInterval = 3600) -> Int {
        cleanupStaleTemporaryUploadFiles(olderThan: age, in: FileManager.default.temporaryDirectory)
    }

    @discardableResult
    internal func cleanupStaleTemporaryUploadFiles(olderThan age: TimeInterval = 3600, in directory: URL) -> Int {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else {
            return 0
        }
        let cutoff = Date().addingTimeInterval(-max(0, age))
        var removed = 0
        for item in items where item.lastPathComponent.hasPrefix("blaze-upload-") {
            if let modified = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
               modified <= cutoff,
               (try? fm.removeItem(at: item)) != nil {
                removed += 1
            }
        }
        return removed
    }

    /// Streams a large file / multipart upload directly from disk via `URLSession.uploadTask(with:fromFile:)`
    /// without loading large files into RAM, emitting incremental upload progress on `handle.progress`.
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

        let task = Task.detached(priority: priority.taskPriority) { [self] () -> BlazeDownloadResult in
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
            let delegate = self.trustDelegate
            let emitProgress: @Sendable (BlazeTransferProgress) -> Void = { progress in
                progressLock.value?.yield(progress)
            }

            do {
                let result = try await self.executor.execute(
                    requestID: requestID,
                    method: request.method,
                    baseRequest: urlRequest,
                    allowsRetry: request.allowsRetry,
                    allow304: false,
                    captureBackendErrorBody: self.configuration.captureBackendErrorBody
                ) { adapted in
                    let attempt = attemptLock.withLock { count -> Int in
                        let current = count
                        count += 1
                        return current
                    }
                    let attemptResume = (attempt == 0) ? resumeData : nil
                    do {
                        let dlResult = try await Self.executeDownloadTaskAttempt(
                            adapted,
                            requestID: requestID,
                            destinationURL: destinationURL,
                            resumeData: attemptResume,
                            isBackgroundSession: self.isBackgroundSession,
                            priority: priority,
                            session: self.session,
                            delegate: delegate,
                            taskHolder: activeDownloadHolder,
                            progressHandler: emitProgress
                        )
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
                    transport: result.transport,
                    context: result.lastContext
                )
                return downloadResult
            } catch let failure as BlazeResilientFailure {
                await self.executor.recordFailure(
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

    private static func executeDownloadTaskAttempt(
        _ adapted: URLRequest,
        requestID: UUID,
        destinationURL: URL,
        resumeData: Data?,
        isBackgroundSession: Bool,
        priority: BlazeExecutionPriority,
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
                let reg = BlazeDefaultTrustDelegate.DownloadRegistration(
                    requestID: requestID,
                    destinationURL: destinationURL,
                    progress: progressHandler,
                    continuation: continuation
                )
                delegate.registerDownload(forTaskIdentifier: dlTask.taskIdentifier, registration: reg)
                taskHolder.register(dlTask)
                dlTask.resume()
            }
        } onCancel: {
            taskHolder.cancel()
        }
    }

    /// Streams raw response chunks as they arrive over the socket.
    public func streamBytes<R: BlazeRequest>(_ request: R) -> AsyncThrowingStream<Data, Error> {
        streamBytesInternal(
            request,
            defaultAcceptHeader: "application/json",
            requiredContentTypePrefix: nil,
            extraHeaders: [:]
        )
    }

    /// Streams newline-delimited JSON (`application/x-ndjson` / JSON Lines) records as they arrive,
    /// decoding each non-empty line into `Element` using the client's configured JSON decoder.
    public func streamNDJSON<R: BlazeRequest, Element: Decodable & Sendable>(
        _ request: R,
        as type: Element.Type = Element.self,
        options: BlazeJSONDecodingOptions? = nil
    ) -> AsyncThrowingStream<Element, Error> {
        let priority = request.executionPriority ?? configuration.defaultPriority
        let decoder: any BlazeJSONDecoding
        if let options, let parser = jsonDecoder as? BlazeJSONParser {
            decoder = parser.with(options: options)
        } else {
            decoder = jsonDecoder
        }
        return AsyncThrowingStream { continuation in
            let task = Task.detached(priority: priority.taskPriority) { [self] in
                var buffer = Data()
                let newlineByte = UInt8(ascii: "\n")
                let carriageReturnByte = UInt8(ascii: "\r")

                func decodeLine(_ rawSlice: Data) throws -> Element? {
                    var line = rawSlice
                    if line.last == carriageReturnByte {
                        line.removeLast()
                    }
                    guard line.contains(where: { $0 != 0x20 && $0 != 0x09 }) else {
                        return nil
                    }
                    return try decoder.decode(type, from: line)
                }

                do {
                    for try await chunk in self.streamBytesInternal(
                        request,
                        defaultAcceptHeader: "application/x-ndjson, application/json",
                        requiredContentTypePrefix: nil,
                        extraHeaders: [:]
                    ) {
                        buffer.append(chunk)
                        while let nlIndex = buffer.firstIndex(of: newlineByte) {
                            let slice = Data(buffer[..<nlIndex])
                            buffer.removeSubrange(...nlIndex)
                            if let element = try decodeLine(slice) {
                                continuation.yield(element)
                            }
                        }
                    }
                    if let trailing = try decodeLine(buffer) {
                        continuation.yield(trailing)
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

    internal func streamBytesInternal<R: BlazeRequest>(
        _ request: R,
        defaultAcceptHeader: String,
        requiredContentTypePrefix: String?,
        extraHeaders: [String: String]
    ) -> AsyncThrowingStream<Data, Error> {
        let requestID = UUID()
        let priority = request.executionPriority ?? configuration.defaultPriority
        return AsyncThrowingStream { continuation in
            guard !self.isBackgroundSession else {
                continuation.finish(
                    throwing: BlazeError.encodingFailed("Byte streaming is unsupported on background URLSessions.")
                )
                return
            }

            let cancelToken = BlazeCancelToken()
            let runner = Task.detached(priority: priority.taskPriority) { [self] in
                do {
                    if cancelToken.isCancelled {
                        continuation.finish(throwing: BlazeError.cancelled)
                        return
                    }
                    try Task.checkCancellation()
                    var baseReq = try self.buildURLRequest(
                        request,
                        includeEncodedBody: true,
                        defaultAcceptHeader: defaultAcceptHeader
                    )
                    for (header, value) in extraHeaders where baseReq.value(forHTTPHeaderField: header) == nil {
                        baseReq.setValue(value, forHTTPHeaderField: header)
                    }
                    let adapted = try await self.executor.adaptRequest(
                        baseReq,
                        requestID: requestID,
                        method: request.method,
                        attempt: 0
                    )
                    if cancelToken.isCancelled {
                        continuation.finish(throwing: BlazeError.cancelled)
                        return
                    }
                    try Task.checkCancellation()
                    let dataTask = self.session.dataTask(with: adapted)
                    dataTask.priority = priority.urlSessionTaskPriority
                    self.trustDelegate.registerStream(
                        forTaskIdentifier: dataTask.taskIdentifier,
                        requiredContentTypePrefix: requiredContentTypePrefix,
                        continuation: continuation
                    )
                    cancelToken.attach { [weak self, weak dataTask] in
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
                cancelToken.cancel()
                runner.cancel()
            }
        }
    }

    /// Streams parsed Server-Sent Events (`text/event-stream`) from an endpoint,
    /// optionally auto-reconnecting with `Last-Event-ID` and server-provided `retry` intervals.
    public func streamSSE<R: BlazeRequest>(
        _ request: R,
        autoReconnect: Bool = false,
        maxReconnectAttempts: Int = 5
    ) -> AsyncThrowingStream<BlazeSSEEvent, Error> {
        let priority = request.executionPriority ?? configuration.defaultPriority
        let allowedAttempts = max(0, maxReconnectAttempts)
        return AsyncThrowingStream { continuation in
            let task = Task.detached(priority: priority.taskPriority) {
                var lastEventID: String?
                var retryMs = 500
                var attempt = 0

                while !Task.isCancelled {
                    var parser = BlazeSSEParser()
                    var extraHeaders: [String: String] = [:]
                    if let lastEventID, !lastEventID.isEmpty {
                        extraHeaders["Last-Event-ID"] = lastEventID
                    }
                    do {
                        for try await chunk in self.streamBytesInternal(
                            request,
                            defaultAcceptHeader: "text/event-stream",
                            requiredContentTypePrefix: "text/event-stream",
                            extraHeaders: extraHeaders
                        ) {
                            for event in parser.feed(chunk) {
                                if let id = event.id {
                                    lastEventID = id
                                }
                                if let serverRetry = event.retryMs {
                                    retryMs = serverRetry
                                }
                                continuation.yield(event)
                            }
                        }
                        for event in parser.finish() {
                            if let id = event.id {
                                lastEventID = id
                            }
                            if let serverRetry = event.retryMs {
                                retryMs = serverRetry
                            }
                            continuation.yield(event)
                        }

                        if !autoReconnect || attempt >= allowedAttempts {
                            continuation.finish()
                            return
                        }
                    } catch {
                        let classified = BlazeError.classify(error)
                        let shouldRetryError: Bool
                        switch classified {
                        case .cancelled, .invalidResponse, .encodingFailed, .invalidURL:
                            shouldRetryError = false
                        default:
                            shouldRetryError = autoReconnect && attempt < allowedAttempts
                        }
                        if !shouldRetryError {
                            continuation.finish(throwing: classified)
                            return
                        }
                    }

                    attempt += 1
                    if !Task.isCancelled, retryMs > 0 {
                        do {
                            try await Task.sleep(for: .milliseconds(retryMs))
                        } catch {
                            continuation.finish(throwing: BlazeError.cancelled)
                            return
                        }
                    }
                }
                continuation.finish(throwing: BlazeError.cancelled)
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
        let shouldCompress = request.compressBody ?? configuration.enableBrotliRequestBodyCompression

        let uploadFileURL: URL
        var tempFileToDelete: URL?

        switch request.body {
        case .fileURL(let url):
            if shouldCompress {
                let raw = try Data(contentsOf: url)
                let compressed = try BlazeBrotliCodec.compress(raw)
                let generated = FileManager.default.temporaryDirectory
                    .appendingPathComponent("blaze-upload-\(UUID().uuidString).br")
                try compressed.write(to: generated, options: [.atomic])
                baseURLRequest.setValue("br", forHTTPHeaderField: "Content-Encoding")
                uploadFileURL = generated
                tempFileToDelete = generated
            } else {
                uploadFileURL = url
            }
        case .multipartParts, .formFields:
            let encoder = (request.contentType.makeEncoder() as? BlazeMultipartBodyEncoder)
                ?? BlazeMultipartBodyEncoder()
            baseURLRequest.setValue(encoder.contentTypeHeader, forHTTPHeaderField: "Content-Type")
            let rawFileURL = try encoder.encodeToTemporaryFile(request.body!)
            if shouldCompress {
                defer { try? FileManager.default.removeItem(at: rawFileURL) }
                let compressed = try BlazeBrotliCodec.compress(try Data(contentsOf: rawFileURL))
                let compressedFileURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("blaze-upload-\(UUID().uuidString).multipart.br")
                try compressed.write(to: compressedFileURL, options: [.atomic])
                baseURLRequest.setValue("br", forHTTPHeaderField: "Content-Encoding")
                uploadFileURL = compressedFileURL
                tempFileToDelete = compressedFileURL
            } else {
                uploadFileURL = rawFileURL
                tempFileToDelete = rawFileURL
            }
        case .some(let otherBody):
            let rawEncoded = try request.contentType.makeEncoder().encode(otherBody)
            let finalData: Data
            if shouldCompress && !rawEncoded.isEmpty {
                finalData = try BlazeBrotliCodec.compress(rawEncoded)
                baseURLRequest.setValue("br", forHTTPHeaderField: "Content-Encoding")
            } else {
                finalData = rawEncoded
            }
            let generated = FileManager.default.temporaryDirectory
                .appendingPathComponent("blaze-upload-\(UUID().uuidString).bin")
            try finalData.write(to: generated, options: [.atomic])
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
        guard !isBackgroundSession else {
            throw BlazeError.encodingFailed("Data tasks with completion handlers are unsupported on background URLSessions.")
        }
        let taskHolder = BlazeTaskHolder<URLSessionDataTask>()
        let taskIDLock = BlazeLock<Int>(-1)
        let delegate = self.trustDelegate
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = self.session.dataTask(with: urlRequest) { data, response, error in
                    let collectedMetrics = delegate.consumeMetrics(forTaskIdentifier: taskIDLock.value)

                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard let httpResponse = response as? HTTPURLResponse else {
                        continuation.resume(throwing: BlazeError.invalidResponse)
                        return
                    }
                    continuation.resume(returning: (BlazeRuntimeSupport.unwrapData(data), httpResponse, collectedMetrics))
                }
                taskIDLock.setValue(task.taskIdentifier)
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
                let task = self.session.uploadTask(with: urlRequest, fromFile: fileURL)
                task.priority = priority.urlSessionTaskPriority
                let reg = BlazeDefaultTrustDelegate.UploadRegistration(continuation: continuation)
                delegate.registerProgressHandler(forTaskIdentifier: task.taskIdentifier, handler: progressHandler)
                delegate.registerUpload(forTaskIdentifier: task.taskIdentifier, registration: reg)
                taskHolder.register(task)
                task.resume()
            }
        } onCancel: {
            if let task = taskHolder.cancel() {
                let reg = delegate.removeUpload(forTaskIdentifier: task.taskIdentifier)
                _ = delegate.consumeMetrics(forTaskIdentifier: task.taskIdentifier)
                reg?.resume(with: .failure(BlazeError.cancelled))
            }
        }
    }
}
