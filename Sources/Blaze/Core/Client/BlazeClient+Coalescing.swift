import Foundation

internal extension BlazeClient {
    func executeCoalescedRequest<R: BlazeRequest, Value: Sendable>(
        _ request: R,
        requestID: UUID,
        priority: BlazeExecutionPriority,
        cancelToken: BlazeCancelToken,
        uploadProgressHandler: @escaping @Sendable (BlazeTransferProgress) -> Void,
        downloadProgressHandler: @escaping @Sendable (BlazeTransferProgress) -> Void,
        decodeBody: @escaping @Sendable (Data, Int) throws -> (value: Value, parsingMs: Double)
    ) async throws -> BlazeResponse<Value> {
        let prepared = try await prepareCoalescedRequest(for: request, requestID: requestID)
        let sharedResponse = try await coalescer.run(
            key: prepared.coalescingKey,
            priority: priority.taskPriority,
            onProgress: downloadProgressHandler
        ) { coalescedProgress in
            try await self.performRawRequest(
                request,
                requestID: requestID,
                priority: priority,
                preparedBaseRequest: prepared.baseURLRequest,
                preparedAdaptedRequest: prepared.adaptedRequest,
                shouldRecordMetric: { !cancelToken.isCancelled },
                uploadProgressHandler: uploadProgressHandler,
                downloadProgressHandler: coalescedProgress,
                decodeBody: decodeBody
            )
        }

        if sharedResponse.requestID == requestID {
            return sharedResponse
        }

        let followerMetric: BlazeAPIMetric?
        let isMetricsEnabled: Bool
        if let fast = metrics as? any BlazeMetricsFastReadable {
            isMetricsEnabled = fast.isMetricsEnabledFast
        } else {
            isMetricsEnabled = await metrics.isEnabled
        }

        if isMetricsEnabled, let leaderMetric = sharedResponse.metric {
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
                attemptMetrics: leaderMetric.attemptMetrics,
                timestamp: Date()
            )
            await metrics.record(cloned)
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
            metric: followerMetric,
            rawData: sharedResponse.rawData
        )
    }

    func prepareCoalescedRequest<R: BlazeRequest>(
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

        let coalescingKey = "\(baseKey)|cp:\(effectiveCachePolicy)|to:\(effectiveTimeout)|dec:\(decodingToken)|st:\(statusRange.lowerBound)...\(statusRange.upperBound)|ct:\(contentTypes)|rp:\(redirect)|raw:\(request.captureResponseBody)"
        return (coalescingKey, baseURLRequest, adaptedRequest)
    }
}
