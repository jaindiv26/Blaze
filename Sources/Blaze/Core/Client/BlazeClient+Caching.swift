import Foundation

internal extension BlazeClient {
    func cacheKey<R: BlazeRequest>(
        for request: R,
        resolvedURL: URL,
        effectiveHeaders: BlazeHeaders? = nil
    ) -> String {
        let mergedHeaders = effectiveHeaders ?? configuration.commonHeaders.merging(request.headers)
        let ignored = configuration.cacheIgnoredHeaders
        let pairs = mergedHeaders.sortedPairs
        var headerPart = ""
        if !pairs.isEmpty {
            headerPart.reserveCapacity(pairs.count * 24)
            var isFirst = true
            for pair in pairs {
                let lowerName = pair.name.lowercased()
                guard !ignored.contains(lowerName) else { continue }
                if !isFirst {
                    headerPart.append(";")
                }
                isFirst = false
                headerPart.append(lowerName)
                headerPart.append("=")
                headerPart.append(pair.value)
            }
        }
        let responseTypeName = String(reflecting: R.Response.self)
        let scope = request.cacheScope ?? ""
        return "\(request.method.rawValue)|\(resolvedURL.absoluteString)|\(responseTypeName)|\(scope)|\(headerPart)"
    }

    func lookupFreshOrSWRCache<R: BlazeRequest, Value: Sendable>(
        request: R,
        cacheKey: String,
        cachePolicy: BlazeAPICachePolicy,
        baseURLRequest: URLRequest,
        preAdaptedInitialRequest: URLRequest?,
        incomingHeaders: BlazeHeaders,
        requestID: UUID,
        initMs: Double,
        priority: BlazeExecutionPriority,
        redirectPolicy: BlazeRedirectPolicy?,
        shouldRecordMetric: @escaping @Sendable () -> Bool,
        decodeBody: @escaping @Sendable (Data, Int) throws -> (value: Value, parsingMs: Double)
    ) async -> BlazeResponse<Value>? {
        guard case .returnCacheDataElseLoad(let maxAge) = cachePolicy,
              let cached = await responseCache.entryAsync(for: cacheKey),
              cached.matchesVaryHeaders(incomingHeaders) else {
            return nil
        }

        let isFresh = Self.isCacheEntryFresh(cached, clientMaxAge: maxAge)
        let isWithinSWR = !isFresh && BlazeHTTPCacheEvaluator.isWithinStaleWhileRevalidateWindow(
            headers: cached.headers,
            cachedAt: cached.cachedAt,
            clientMaxAge: maxAge
        )
        guard isFresh || isWithinSWR else { return nil }

        do {
            let decoded: (value: Value, parsingMs: Double)
            if cached.data.count >= 4096 {
                decoded = try await BlazeRuntimeSupport.offloadCPU {
                    try decodeBody(cached.data, cached.statusCode)
                }
            } else {
                decoded = try decodeBody(cached.data, cached.statusCode)
            }

            let recordedMetric: BlazeAPIMetric?
            let isMetricsEnabled: Bool
            if let fast = metrics as? any BlazeMetricsFastReadable {
                isMetricsEnabled = fast.isMetricsEnabledFast
            } else {
                isMetricsEnabled = await metrics.isEnabled
            }
            if isMetricsEnabled {
                let endpoint = BlazeRuntimeSupport.targetEndpoint(for: baseURLRequest, fallbackBaseURL: configuration.baseURL)
                let cacheMetric = BlazeAPIMetric(
                    requestID: requestID,
                    method: request.method,
                    host: endpoint.host,
                    path: endpoint.path,
                    statusCode: cached.statusCode,
                    outcome: .success,
                    initTimeMs: initMs,
                    networkTimeMs: 0,
                    backoffWaitTimeMs: 0,
                    parsingTimeMs: decoded.parsingMs,
                    isCacheHit: true,
                    retryCount: 0,
                    transport: nil
                )
                if shouldRecordMetric() {
                    await metrics.record(cacheMetric)
                }
                recordedMetric = cacheMetric
            } else {
                recordedMetric = nil
            }

            if isWithinSWR {
                scheduleStaleWhileRevalidateRefresh(
                    request: request,
                    baseURLRequest: baseURLRequest,
                    preAdaptedInitialRequest: preAdaptedInitialRequest,
                    incomingHeaders: incomingHeaders,
                    cacheKey: cacheKey,
                    cachePolicy: cachePolicy,
                    priority: priority,
                    redirectPolicy: redirectPolicy,
                    decodeBody: decodeBody
                )
            }

            return BlazeResponse(
                requestID: requestID,
                value: decoded.value,
                statusCode: cached.statusCode,
                headers: cached.headers,
                url: cached.url,
                metric: recordedMetric,
                rawData: request.captureResponseBody ? cached.data : nil
            )
        } catch {
            // Corrupt or schema-mismatched cached payload: evict and fall through to live network fetch.
            await responseCache.removeAsync(for: cacheKey)
            return nil
        }
    }

    func storeCachedResponseIfAllowed<R: BlazeRequest>(
        request: R,
        originalRequestURL: URL,
        cacheKey: String?,
        cachePolicy: BlazeAPICachePolicy,
        statusCode: Int,
        responseHeaders: BlazeHeaders,
        requestHeaders: BlazeHeaders,
        responseURL: URL?,
        data: Data,
        etag: String?,
        lastModified: String?
    ) async {
        guard cacheKey != nil,
              cachePolicy != .networkOnly,
              !Self.shouldSkipCacheStorage(headers: responseHeaders, statusCode: statusCode, policy: cachePolicy) else {
            return
        }
        // Key by pre-redirect request URL so future lookups on redirected endpoints hit the cache consistently,
        // while preserving `responseHeaders`, `Vary`, and the final redirected `url` inside the cached entry.
        let storeKey = self.cacheKey(
            for: request,
            resolvedURL: originalRequestURL,
            effectiveHeaders: requestHeaders
        )
        let varyHeaders = BlazeHTTPCacheEvaluator.captureVaryHeaders(
            responseHeaders: responseHeaders,
            requestHeaders: requestHeaders
        )
        await responseCache.storeAsync(
            BlazeCachedAPIResponse(
                data: data,
                statusCode: statusCode,
                headers: responseHeaders,
                url: responseURL,
                cachedAt: Date(),
                etag: etag,
                lastModified: lastModified,
                varyHeaders: varyHeaders
            ),
            for: storeKey
        )
    }

    func scheduleStaleWhileRevalidateRefresh<R: BlazeRequest, Value: Sendable>(
        request: R,
        baseURLRequest: URLRequest,
        preAdaptedInitialRequest: URLRequest?,
        incomingHeaders: BlazeHeaders,
        cacheKey: String,
        cachePolicy: BlazeAPICachePolicy,
        priority: BlazeExecutionPriority,
        redirectPolicy: BlazeRedirectPolicy?,
        decodeBody: @escaping @Sendable (Data, Int) throws -> (value: Value, parsingMs: Double)
    ) {
        let inserted = staleRefreshKeys.withLock { $0.insert(cacheKey).inserted }
        guard inserted else { return }
        Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer {
                self.staleRefreshKeys.withLock { _ = $0.remove(cacheKey) }
            }
            _ = try? await self.executePipelineTyped(
                request: request,
                baseURLRequest: baseURLRequest,
                preAdaptedInitialRequest: preAdaptedInitialRequest,
                incomingHeaders: incomingHeaders,
                requestID: UUID(),
                initMs: 0,
                cacheKey: cacheKey,
                cachePolicy: cachePolicy,
                transportCall: { adapted in
                    try await self.executeDataTaskWithHTTP3Fallback(
                        adapted,
                        priority: priority,
                        redirectPolicy: redirectPolicy,
                        uploadProgressHandler: { _ in },
                        downloadProgressHandler: { _ in }
                    )
                },
                decodeBody: decodeBody
            )
        }
    }

    static func shouldSkipCacheStorage(
        headers: BlazeHeaders,
        statusCode: Int = 200,
        policy: BlazeAPICachePolicy
    ) -> Bool {
        BlazeHTTPCacheEvaluator.shouldSkipStorage(
            headers: headers,
            statusCode: statusCode,
            allowConditionalRevalidation: policy == .revalidateETag
        )
    }

    static func isCacheEntryFresh(
        _ cached: BlazeCachedAPIResponse,
        clientMaxAge: TimeInterval?
    ) -> Bool {
        BlazeHTTPCacheEvaluator.isEntryFresh(
            headers: cached.headers,
            cachedAt: cached.cachedAt,
            clientMaxAge: clientMaxAge
        )
    }
}
