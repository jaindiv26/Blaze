import Foundation

// MARK: - Raw Byte Streaming, NDJSON & Server-Sent Events (SSE)

extension BlazeClient {
    /// Streams raw response chunks as they arrive over the socket.
    /// The optional callback receives the unsanitized HTTP response before body chunks,
    /// including empty and rejected responses. It runs on the session delegate queue;
    /// keep it brief and do not log sensitive headers. It can run once per retry attempt.
    /// maximumBytes limits both received and decompressed successful-body bytes; the client cap remains an upper bound.
    /// Rejected responses retain the separate bounded backend-error capture policy.
    public func streamBytes<R: BlazeRequest>(
        _ request: R,
        maximumBytes: Int? = nil,
        onResponse: (@Sendable (HTTPURLResponse) -> Void)? = nil
    ) -> AsyncThrowingStream<Data, Error> {
        streamBytesInternal(
            request,
            defaultAcceptHeader: "application/json",
            requiredContentTypePrefix: nil,
            extraHeaders: [:],
            maximumBytes: maximumBytes,
            onResponse: onResponse
        )
    }

    /// Streams newline-delimited JSON (`application/x-ndjson` / JSON Lines) records as they arrive,
    /// decoding each non-empty line into `Element` using the client's configured JSON decoder
    /// (offloading large line batches off Swift Concurrency's cooperative thread pool).
    public func streamNDJSON<R: BlazeRequest, Element: Decodable & Sendable>(
        _ request: R,
        as type: Element.Type = Element.self,
        options: BlazeJSONDecodingOptions? = nil
    ) -> AsyncThrowingStream<Element, Error> {
        let priority = request.executionPriority ?? configuration.defaultPriority
        let decoder: any BlazeJSONDecoding
        if let options, let configurable = jsonDecoder as? any BlazeJSONOptionsConfigurable {
            decoder = configurable.configured(with: options)
        } else {
            decoder = jsonDecoder
        }
        let maxLineBufferBytes = configuration.maxResponseBodyBytes ?? BlazeBrotliCodec.defaultMaxDecompressedSize
        return AsyncThrowingStream { continuation in
            let task = Task(priority: priority.taskPriority) { [weak self] in
                guard let self else {
                    continuation.finish(throwing: BlazeError.cancelled)
                    return
                }
                var buffer = Data()
                var readOffset = buffer.startIndex
                let newlineByte = UInt8(ascii: "\n")
                let carriageReturnByte = UInt8(ascii: "\r")

                @Sendable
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
                        if readOffset == buffer.endIndex && !buffer.isEmpty {
                            buffer.removeAll(keepingCapacity: true)
                            readOffset = buffer.startIndex
                        }
                        let pendingUnreadBytes = buffer.endIndex - readOffset
                        if pendingUnreadBytes + chunk.count > maxLineBufferBytes {
                            throw BlazeError.decodingFailed("NDJSON stream line exceeded limit of \(maxLineBufferBytes) bytes.")
                        }
                        buffer.append(chunk)

                        var readyLines: [Data] = []
                        var totalLineBytes = 0
                        while let nlIndex = buffer[readOffset...].firstIndex(of: newlineByte) {
                            let slice = Data(buffer[readOffset..<nlIndex])
                            readOffset = buffer.index(after: nlIndex)
                            totalLineBytes += slice.count
                            readyLines.append(slice)
                        }

                        if !readyLines.isEmpty {
                            if totalLineBytes >= 4096 || readyLines.count >= 16 {
                                let linesSnapshot = readyLines
                                let decodedBatch = try await BlazeRuntimeSupport.offloadCPU {
                                    try linesSnapshot.compactMap { try decodeLine($0) }
                                }
                                for element in decodedBatch {
                                    continuation.yield(element)
                                }
                            } else {
                                for line in readyLines {
                                    if let element = try decodeLine(line) {
                                        continuation.yield(element)
                                    }
                                }
                            }
                        }

                        if readOffset == buffer.endIndex {
                            buffer.removeAll(keepingCapacity: true)
                            readOffset = buffer.startIndex
                        } else if readOffset >= 4096 && readOffset * 2 >= buffer.count {
                            buffer = Data(buffer[readOffset...])
                            readOffset = buffer.startIndex
                        }
                    }

                    if readOffset < buffer.endIndex {
                        let trailingData = Data(buffer[readOffset...])
                        let trailing: Element?
                        if trailingData.count >= 4096 {
                            trailing = try await BlazeRuntimeSupport.offloadCPU {
                                try decodeLine(trailingData)
                            }
                        } else {
                            trailing = try decodeLine(trailingData)
                        }
                        if let trailing {
                            continuation.yield(trailing)
                        }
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
        extraHeaders: [String: String],
        maximumBytes: Int? = nil,
        onResponse: (@Sendable (HTTPURLResponse) -> Void)? = nil
    ) -> AsyncThrowingStream<Data, Error> {
        let requestID = UUID()
        let priority = request.executionPriority ?? configuration.defaultPriority
        return AsyncThrowingStream { continuation in
            guard maximumBytes.map({ $0 >= 0 }) ?? true else {
                continuation.finish(throwing: BlazeError.encodingFailed("maximumBytes must be nonnegative."))
                return
            }
            guard !self.isBackgroundSession else {
                continuation.finish(
                    throwing: BlazeError.encodingFailed("Byte streaming is unsupported on background URLSessions.")
                )
                return
            }

            let cancelToken = BlazeCancelToken()
            let runner = Task(priority: priority.taskPriority) { [weak self] in
                guard let self else {
                    continuation.finish(throwing: BlazeError.cancelled)
                    return
                }
                defer {
                    self.requestRegistry.unregister(id: requestID)
                }
                let initStart = ContinuousClock.now
                let shouldDecompressStream = request.streamDecompressionEnabled ?? self.configuration.enableBrotliResponseDecompression
                let effectiveMaximumBytes = [maximumBytes, self.configuration.maxResponseBodyBytes].compactMap { $0 }.min()
                let maxDecompressedBytes = effectiveMaximumBytes ?? BlazeBrotliCodec.defaultMaxDecompressedSize
                let acceptableStatusCodes = request.acceptableStatusCodes ?? self.configuration.acceptableStatusCodes
                let acceptableContentTypes = request.acceptableContentTypes ?? self.configuration.acceptableContentTypes
                let captureErrorBody = self.configuration.captureBackendErrorBody
                let requestRedirectPolicy = request.redirectPolicy
                let retryAfterCoordinator = self.executor.retryAfterCoordinator

                let baseReq: URLRequest
                do {
                    if cancelToken.isCancelled {
                        continuation.finish(throwing: BlazeError.cancelled)
                        return
                    }
                    try Task.checkCancellation()
                    var built = try self.buildURLRequest(
                        request,
                        includeEncodedBody: true,
                        defaultAcceptHeader: defaultAcceptHeader
                    )
                    for (header, value) in extraHeaders where built.value(forHTTPHeaderField: header) == nil {
                        built.setValue(value, forHTTPHeaderField: header)
                    }
                    baseReq = built
                } catch {
                    let detailed = BlazeError.classifyDetailed(error)
                    let classified = detailed.error
                    let endpoint = BlazeRuntimeSupport.targetEndpoint(for: nil, fallbackBaseURL: self.configuration.baseURL)
                    let fallbackCtx = BlazeInterceptorRequestContext(
                        requestID: requestID,
                        method: request.method,
                        url: endpoint.url,
                        headers: request.headers,
                        attempt: 0,
                        redactedQueryKeys: self.configuration.redactedQueryParameters
                    )
                    await self.executor.recordFailure(
                        context: fallbackCtx,
                        error: classified,
                        underlyingErrorInfo: detailed.underlyingInfo,
                        initMs: initStart.duration(to: .now).milliseconds,
                        networkMs: 0,
                        backoffWaitMs: 0,
                        parsingMs: 0,
                        retryCount: 0,
                        transport: nil,
                        host: endpoint.host,
                        path: request.path,
                        method: request.method,
                        additionalInterceptors: request.interceptors
                    )
                    continuation.finish(throwing: classified)
                    return
                }

                let initMs = initStart.duration(to: .now).milliseconds

                do {
                    try await self.executor.executeStream(
                        requestID: requestID,
                        method: request.method,
                        baseRequest: baseReq,
                        allowsRetry: request.allowsRetry,
                        initMs: initMs,
                        additionalAdapters: request.requestAdapters,
                        additionalInterceptors: request.interceptors
                    ) { [self] adapted, ctx, effectiveInterceptors, markYielded in
                        if cancelToken.isCancelled {
                            throw BlazeError.cancelled
                        }
                        try Task.checkCancellation()

                        let responseLock = BlazeLock<HTTPURLResponse?>(nil)
                        let streamTransportLock = BlazeLock<BlazeTransportMetrics?>(nil)
                        let responseHookTaskLock = BlazeLock<Task<Void, Never>?>(nil)

                        let rawStream = AsyncThrowingStream<Data, Error> { innerContinuation in
                            let dataTask = self.session.dataTask(with: adapted)
                            dataTask.priority = priority.urlSessionTaskPriority
                            if let requestRedirectPolicy {
                                self.trustDelegate.registerRedirectPolicy(
                                    forTaskIdentifier: dataTask.taskIdentifier,
                                    policy: requestRedirectPolicy
                                )
                            }
                            self.trustDelegate.registerStream(
                                forTaskIdentifier: dataTask.taskIdentifier,
                                requestID: requestID,
                                requiredContentTypePrefix: requiredContentTypePrefix,
                                acceptableStatusCodes: acceptableStatusCodes,
                                acceptableContentTypes: acceptableContentTypes,
                                captureBackendErrorBody: captureErrorBody,
                                maxBodyBytes: effectiveMaximumBytes,
                                onResponse: { httpResponse in
                                    responseHookTaskLock.withLock { storedHook in
                                        responseLock.setValue(httpResponse)
                                        if !effectiveInterceptors.isEmpty || retryAfterCoordinator != nil {
                                            let responseHeaders = BlazeHeaderExtractor.extract(from: httpResponse)
                                            let responseContext = BlazeInterceptorResponseContext(
                                                requestContext: ctx,
                                                statusCode: httpResponse.statusCode,
                                                headers: responseHeaders
                                            )
                                            let hookTask = Task {
                                                if httpResponse.statusCode == 429 {
                                                    await retryAfterCoordinator?.record(
                                                        responseHeaders["Retry-After"], for: httpResponse.url ?? adapted.url
                                                    )
                                                }
                                                for interceptor in effectiveInterceptors {
                                                    await interceptor.didReceiveResponse(context: responseContext)
                                                }
                                            }
                                            storedHook = hookTask
                                        }
                                    }
                                    onResponse?(httpResponse)
                                },
                                onMetrics: { transportMetrics in
                                    streamTransportLock.setValue(transportMetrics)
                                },
                                continuation: innerContinuation
                            )
                            cancelToken.attach { [weak self, weak dataTask] in
                                if let taskID = dataTask?.taskIdentifier {
                                    if let activeTask = dataTask {
                                        self?.trustDelegate.notifyDidCancelTask(activeTask, requestID: requestID)
                                    }
                                    self?.trustDelegate.removeStream(forTaskIdentifier: taskID)
                                }
                                dataTask?.cancel()
                                innerContinuation.finish(throwing: CancellationError())
                            }
                            self.trustDelegate.notifyDidResumeTask(dataTask, requestID: requestID)
                            dataTask.resume()
                        }

                        var streamDecompressor: BlazeStreamingDecompressor?
                        var resolvedEncoding = false
                        var activeEncodingAlgorithm: BlazeCompressionAlgorithm?
                        var pendingMagicBuffer = Data()
                        var hasEmittedOutput = false
                        var totalOutputBytes = 0

                        do {
                            for try await chunk in rawStream {
                                let payloadToProcess: Data
                                if !resolvedEncoding {
                                    let detectedContentEncoding = responseLock.value?.value(forHTTPHeaderField: "Content-Encoding")
                                    if shouldDecompressStream, let encoding = detectedContentEncoding {
                                        let tokens = BlazeBrotliCodec.encodingTokens(from: encoding)
                                        if tokens.contains("br") || tokens.contains("brotli") {
                                            resolvedEncoding = true
                                            activeEncodingAlgorithm = .brotli
                                            streamDecompressor = try BlazeStreamingDecompressor(
                                                algorithm: .brotli,
                                                maxDecompressedSize: maxDecompressedBytes
                                            )
                                            payloadToProcess = chunk
                                        } else if tokens.contains("gzip") || tokens.contains("x-gzip") {
                                            pendingMagicBuffer.append(chunk)
                                            guard pendingMagicBuffer.count >= 2 else {
                                                continue
                                            }
                                            resolvedEncoding = true
                                            payloadToProcess = pendingMagicBuffer
                                            pendingMagicBuffer.removeAll(keepingCapacity: false)
                                            if payloadToProcess.starts(with: [0x1F, 0x8B]) {
                                                activeEncodingAlgorithm = .gzip
                                                streamDecompressor = try BlazeStreamingDecompressor(
                                                    algorithm: .gzip,
                                                    maxDecompressedSize: maxDecompressedBytes
                                                )
                                            }
                                        } else if tokens.contains("deflate") {
                                            pendingMagicBuffer.append(chunk)
                                            guard pendingMagicBuffer.count >= 2 else {
                                                continue
                                            }
                                            resolvedEncoding = true
                                            payloadToProcess = pendingMagicBuffer
                                            pendingMagicBuffer.removeAll(keepingCapacity: false)
                                            let b0 = payloadToProcess[payloadToProcess.startIndex]
                                            let b1 = payloadToProcess[payloadToProcess.startIndex + 1]
                                            if (b0 & 0x0F) == 8 && (Int(b0) * 256 + Int(b1)) % 31 == 0 {
                                                activeEncodingAlgorithm = .deflate
                                                streamDecompressor = try BlazeStreamingDecompressor(
                                                    algorithm: .deflate,
                                                    maxDecompressedSize: maxDecompressedBytes
                                                )
                                            }
                                        } else {
                                            resolvedEncoding = true
                                            payloadToProcess = chunk
                                        }
                                    } else {
                                        resolvedEncoding = true
                                        payloadToProcess = chunk
                                    }
                                } else {
                                    payloadToProcess = chunk
                                }

                                var outputChunk: Data
                                if let decompressor = streamDecompressor {
                                    do {
                                        if payloadToProcess.count >= 4096 {
                                            let box = UncheckedDecompressorBox(decompressor)
                                            outputChunk = try await BlazeRuntimeSupport.offloadCPU {
                                                try box.decompressor.feed(payloadToProcess)
                                            }
                                        } else {
                                            outputChunk = try decompressor.feed(payloadToProcess)
                                        }
                                    } catch {
                                        // CFNetwork can deliver already-decoded UTF-8/JSON/SSE text while preserving
                                        // `Content-Encoding: br` or `deflate` in `HTTPURLResponse`.
                                        if !hasEmittedOutput,
                                           (activeEncodingAlgorithm == .brotli || activeEncodingAlgorithm == .deflate),
                                           BlazeBrotliCodec.looksLikeAlreadyDecodedUTF8Payload(payloadToProcess) {
                                            if case .compressionFailed(let msg) = error as? BlazeError,
                                               msg.contains("exceeded limit") {
                                                throw error
                                            }
                                            streamDecompressor = nil
                                            outputChunk = payloadToProcess
                                        } else {
                                            throw error
                                        }
                                    }
                                } else {
                                    outputChunk = payloadToProcess
                                }

                                if !outputChunk.isEmpty {
                                    hasEmittedOutput = true
                                    if let maxBytes = effectiveMaximumBytes {
                                        let (nextCount, overflow) = totalOutputBytes.addingReportingOverflow(outputChunk.count)
                                        if overflow || nextCount > maxBytes {
                                            throw BlazeError.decodingFailed("Response body exceeded limit of \(maxBytes) bytes.")
                                        }
                                        totalOutputBytes = nextCount
                                    }
                                    markYielded()
                                    continuation.yield(outputChunk)
                                }
                            }

                            if !pendingMagicBuffer.isEmpty {
                                throw BlazeError.compressionFailed("Truncated compressed stream (incomplete header).")
                            }

                            if let decompressor = streamDecompressor {
                                let finalChunk: Data
                                do {
                                    finalChunk = try decompressor.finalize()
                                } catch {
                                    if decompressor.exceededSizeLimit || hasEmittedOutput ||
                                        (activeEncodingAlgorithm != .brotli && activeEncodingAlgorithm != .deflate) {
                                        throw error
                                    }
                                    finalChunk = Data()
                                }
                                if !finalChunk.isEmpty {
                                    if let maxBytes = effectiveMaximumBytes {
                                        let (nextCount, overflow) = totalOutputBytes.addingReportingOverflow(finalChunk.count)
                                        guard !overflow, nextCount <= maxBytes else {
                                            throw BlazeError.decodingFailed("Response body exceeded limit of \(maxBytes) bytes.")
                                        }
                                        totalOutputBytes = nextCount
                                    }
                                    markYielded()
                                    continuation.yield(finalChunk)
                                }
                            }

                        } catch {
                            await responseHookTaskLock.value?.value
                            throw error
                        }
                        await responseHookTaskLock.value?.value
                        guard let response = responseLock.value else { throw BlazeError.invalidResponse }
                        return (response.statusCode, streamTransportLock.value)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: BlazeError.classify(error))
                }
            }

            self.requestRegistry.register(id: requestID, key: request.cancellationKey) {
                cancelToken.cancel()
                runner.cancel()
            }
            continuation.onTermination = { [weak self] _ in
                cancelToken.cancel()
                runner.cancel()
                self?.requestRegistry.unregister(id: requestID)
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
            let task = Task(priority: priority.taskPriority) { [weak self] in
                guard let self else {
                    continuation.finish(throwing: BlazeError.cancelled)
                    return
                }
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
                            for event in try parser.feed(chunk) {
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
                        case .cancelled, .invalidResponse, .encodingFailed, .invalidURL, .decodingFailed:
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
}

private final class UncheckedDecompressorBox: @unchecked Sendable {
    let decompressor: BlazeStreamingDecompressor

    init(_ decompressor: BlazeStreamingDecompressor) {
        self.decompressor = decompressor
    }
}
