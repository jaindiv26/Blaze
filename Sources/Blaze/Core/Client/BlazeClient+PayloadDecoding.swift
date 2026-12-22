import Foundation

// Value-based seam for testing transport decoding without constructing deprecated
// URLSession metrics fixtures. Production metrics satisfy the same read-only contract.
internal protocol BlazeTransportDecodingObservation {
    var networkProtocolName: String? { get }
    var countOfResponseBodyBytesReceived: Int64 { get }
    var countOfResponseBodyBytesAfterDecoding: Int64 { get }
    var resourceFetchType: URLSessionTaskMetrics.ResourceFetchType { get }
}

extension URLSessionTaskTransactionMetrics: BlazeTransportDecodingObservation {}

internal extension BlazeClient {
    func performWithHTTP3Fallback<T: Sendable>(
        _ adapted: URLRequest,
        operation: @escaping @Sendable (URLRequest) async throws -> T
    ) async throws -> T {
        try await http3CooldownStore.performWithFallback(adapted, operation: operation)
    }

    func executeDataTaskWithHTTP3Fallback(
        _ adapted: URLRequest,
        requestID: UUID? = nil,
        priority: BlazeExecutionPriority,
        redirectPolicy: BlazeRedirectPolicy?,
        diskUploadFileURL: URL? = nil,
        uploadProgressHandler: @escaping @Sendable (BlazeTransferProgress) -> Void,
        downloadProgressHandler: @escaping @Sendable (BlazeTransferProgress) -> Void
    ) async throws -> (data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?) {
        try await performWithHTTP3Fallback(adapted) { request in
            if let customTransport = self.customTransport {
                return try await customTransport.executeDataTask(
                    request,
                    priority: priority,
                    progressHandler: downloadProgressHandler
                )
            }
            if let diskUploadFileURL {
                return try await self.executeUploadTask(
                    request,
                    requestID: requestID,
                    fileURL: diskUploadFileURL,
                    priority: priority,
                    redirectPolicy: redirectPolicy,
                    progressHandler: downloadProgressHandler,
                    uploadProgressHandler: uploadProgressHandler,
                    downloadProgressHandler: downloadProgressHandler
                )
            }
            return try await self.executeDataTask(
                request,
                requestID: requestID,
                priority: priority,
                redirectPolicy: redirectPolicy,
                progressHandler: downloadProgressHandler,
                uploadProgressHandler: uploadProgressHandler,
                downloadProgressHandler: downloadProgressHandler
            )
        }
    }

    func performRawRequest<R: BlazeRequest, Value: Sendable>(
        _ request: R,
        requestID: UUID,
        priority: BlazeExecutionPriority,
        preparedBaseRequest: URLRequest? = nil,
        preparedAdaptedRequest: URLRequest? = nil,
        shouldRecordMetric: @escaping @Sendable () -> Bool = { true },
        uploadProgressHandler: @escaping @Sendable (BlazeTransferProgress) -> Void = { _ in },
        downloadProgressHandler: @escaping @Sendable (BlazeTransferProgress) -> Void,
        decodeBody: @escaping @Sendable (Data, Int) throws -> (value: Value, parsingMs: Double)
    ) async throws -> BlazeResponse<Value> {
        let initStart = ContinuousClock.now
        let effectiveCachePolicy = (request.method == .get && request.body == nil)
            ? (request.cachePolicy ?? configuration.defaultCachePolicy)
            : .networkOnly
        let requestRedirectPolicy = request.redirectPolicy
        let canSpillToDisk = (customTransport == nil && !isBackgroundSession)

        let baseURLRequest: URLRequest
        let diskUploadFileURL: URL?
        let tempFileToDelete: URL?
        let preAdaptedInitialRequest: URLRequest?
        let incomingHeaders: BlazeHeaders
        let resolvedCacheKey: String?

        do {
            if let preparedBaseRequest {
                baseURLRequest = preparedBaseRequest
                diskUploadFileURL = nil
                tempFileToDelete = nil
            } else {
                let preparedPayload = try await prepareRequestForExecution(request, canSpillToDisk: canSpillToDisk)
                baseURLRequest = preparedPayload.baseURLRequest
                diskUploadFileURL = preparedPayload.diskUploadFileURL
                tempFileToDelete = preparedPayload.tempFileToDelete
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

        defer {
            Self.unregisterAndDeleteTempUpload(tempFileToDelete)
        }

        let initMs = initStart.duration(to: .now).milliseconds

        // Fast-path non-blocking RAM -> Disk cache hit respecting HTTP Cache-Control / Expires / Age / Pragma / Vary / SWR
        if let resolvedCacheKey,
           let cacheHitResponse = await lookupFreshOrSWRCache(
               request: request,
               cacheKey: resolvedCacheKey,
               cachePolicy: effectiveCachePolicy,
               baseURLRequest: baseURLRequest,
               preAdaptedInitialRequest: preAdaptedInitialRequest,
               incomingHeaders: incomingHeaders,
               requestID: requestID,
               initMs: initMs,
               priority: priority,
               redirectPolicy: requestRedirectPolicy,
               shouldRecordMetric: shouldRecordMetric,
               decodeBody: decodeBody
           ) {
            return cacheHitResponse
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
                    requestID: requestID,
                    priority: priority,
                    redirectPolicy: requestRedirectPolicy,
                    diskUploadFileURL: diskUploadFileURL,
                    uploadProgressHandler: uploadProgressHandler,
                    downloadProgressHandler: downloadProgressHandler
                )
            },
            decodeBody: decodeBody
        )
    }

    func executePipeline<R: BlazeRequest>(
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

    func executePipelineTyped<R: BlazeRequest, Value: Sendable>(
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
        let effectiveValidator = request.responseValidator ?? configuration.responseValidator
        let maxResponseBodyBytes = configuration.maxResponseBodyBytes
        let decompressEnabled = configuration.enableBrotliResponseDecompression
        let activeCompressor = compressor

        let result: BlazeResilientResult<(data: Data, url: URL?, alreadyDecompressed: Bool)>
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
                guard validStatusCodes.contains(execution.response.statusCode) else {
                    return .httpStatus(
                        statusCode: execution.response.statusCode,
                        headers: responseHeaders,
                        bodyData: execution.data,
                        metrics: execution.metrics,
                        finalURL: execution.response.url
                    )
                }

                guard let validator = effectiveValidator else {
                    return .success(
                        (execution.data, execution.response.url, false),
                        statusCode: execution.response.statusCode,
                        headers: responseHeaders,
                        metrics: execution.metrics,
                        finalURL: execution.response.url
                    )
                }

                if let validContentTypes, !validContentTypes.isEmpty {
                    let isAcceptable = Self.isContentTypeAcceptable(
                        responseHeaders["Content-Type"],
                        acceptable: validContentTypes,
                        statusCode: execution.response.statusCode,
                        isEmptyBody: execution.data.isEmpty
                    )
                    if !isAcceptable {
                        throw BlazeError.invalidResponse
                    }
                }
                if let maxBytes = maxResponseBodyBytes, execution.data.count > maxBytes {
                    throw BlazeError.decodingFailed("Response body exceeded limit of \(maxBytes) bytes.")
                }

                let decompressed = try await Self.decompressResponseBody(
                    rawData: execution.data,
                    contentEncoding: responseHeaders["Content-Encoding"],
                    rawMetrics: execution.metrics,
                    decompressEnabled: decompressEnabled,
                    maxResponseBodyBytes: maxResponseBodyBytes,
                    compressor: activeCompressor
                )

                do {
                    try await validator(execution.response, decompressed)
                } catch BlazeError.backendFailure(let statusCode, let headers, let bodyData) {
                    return .httpStatus(
                        statusCode: statusCode,
                        headers: headers,
                        bodyData: bodyData,
                        metrics: execution.metrics,
                        finalURL: execution.response.url
                    )
                }

                return .success(
                    (decompressed, execution.response.url, true),
                    statusCode: execution.response.statusCode,
                    headers: responseHeaders,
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
                attemptMetrics: failure.attemptMetrics,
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
                await storeCachedResponseIfAllowed(
                    request: request,
                    originalRequestURL: endpoint.url,
                    cacheKey: cacheKey,
                    cachePolicy: cachePolicy,
                    statusCode: cached.statusCode,
                    responseHeaders: mergedHeaders,
                    requestHeaders: result.finalHeaders,
                    responseURL: cached.url,
                    data: cached.data,
                    etag: result.headers["ETag"] ?? cached.etag,
                    lastModified: result.headers["Last-Modified"] ?? cached.lastModified
                )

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
                    attemptMetrics: result.attemptMetrics,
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
                    metric: metric,
                    rawData: request.captureResponseBody ? cached.data : nil
                )

            case .success(let (rawData, responseURL, alreadyDecompressed)):
                let decompressedData: Data
                if alreadyDecompressed {
                    decompressedData = rawData
                } else {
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
                    if let maxBytes = maxResponseBodyBytes, rawData.count > maxBytes {
                        throw BlazeError.decodingFailed("Response body exceeded limit of \(maxBytes) bytes.")
                    }
                    decompressedData = try await Self.decompressResponseBody(
                        rawData: rawData,
                        contentEncoding: result.headers["Content-Encoding"],
                        rawMetrics: result.rawMetrics,
                        decompressEnabled: decompressEnabled,
                        maxResponseBodyBytes: maxResponseBodyBytes,
                        compressor: activeCompressor
                    )
                }

                await storeCachedResponseIfAllowed(
                    request: request,
                    originalRequestURL: endpoint.url,
                    cacheKey: cacheKey,
                    cachePolicy: cachePolicy,
                    statusCode: result.statusCode,
                    responseHeaders: result.headers,
                    requestHeaders: result.finalHeaders,
                    responseURL: responseURL,
                    data: decompressedData,
                    etag: result.headers["ETag"],
                    lastModified: result.headers["Last-Modified"]
                )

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
                    attemptMetrics: result.attemptMetrics,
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
                    metric: metric,
                    rawData: request.captureResponseBody ? decompressedData : nil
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
                attemptMetrics: result.attemptMetrics,
                host: host,
                path: path,
                method: request.method,
                additionalInterceptors: request.interceptors,
                shouldRecordMetric: shouldRecordMetric()
            )
            throw classified
        }
    }

    private static func decompressResponseBody(
        rawData: Data,
        contentEncoding: String?,
        rawMetrics: URLSessionTaskMetrics?,
        decompressEnabled: Bool,
        maxResponseBodyBytes: Int?,
        compressor: any BlazePayloadCompressing
    ) async throws -> Data {
        guard decompressEnabled else { return rawData }
        let wasDecodedByTransport = Self.wasResponseDecodedByTransport(
            rawMetrics,
            deliveredByteCount: rawData.count
        )
        let maxDecompressedBytes = maxResponseBodyBytes ?? BlazeBrotliCodec.defaultMaxDecompressedSize
        let decompressed: Data
        if !wasDecodedByTransport, contentEncoding != nil, !rawData.isEmpty, rawData.count >= 1024 {
            decompressed = try await BlazeRuntimeSupport.offloadCPU {
                try compressor.decompressIfNeeded(
                    rawData,
                    contentEncoding: contentEncoding,
                    wasDecodedByTransport: wasDecodedByTransport,
                    maxDecompressedSize: maxDecompressedBytes
                )
            }
        } else {
            decompressed = try compressor.decompressIfNeeded(
                rawData,
                contentEncoding: contentEncoding,
                wasDecodedByTransport: wasDecodedByTransport,
                maxDecompressedSize: maxDecompressedBytes
            )
        }
        if let maxBytes = maxResponseBodyBytes, decompressed.count > maxBytes {
            throw BlazeError.decodingFailed("Decompressed response body exceeded limit of \(maxBytes) bytes.")
        }
        return decompressed
    }

    func decodePayload<T: Decodable>(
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
        if let options, let configurable = jsonDecoder as? any BlazeJSONOptionsConfigurable {
            activeDecoder = configurable.configured(with: options)
        } else {
            activeDecoder = jsonDecoder
        }
        let value = try activeDecoder.decode(type, from: data)
        let parsingMs = parseStart.duration(to: .now).milliseconds
        return (value, parsingMs)
    }

    static func isContentTypeAcceptable(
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

    static func wasResponseDecodedByTransport(
        _ metrics: URLSessionTaskMetrics?,
        deliveredByteCount: Int
    ) -> Bool {
        guard let metrics else { return false }
        return wasResponseDecodedByTransport(transactions: metrics.transactionMetrics, deliveredByteCount: deliveredByteCount)
    }

    static func wasResponseDecodedByTransport<T: BlazeTransportDecodingObservation>(
        transactions: [T], deliveredByteCount: Int
    ) -> Bool {
        let lastTx = transactions.last { $0.resourceFetchType == .networkLoad }
            ?? transactions.last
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
