import AVFoundation
import Foundation
import UniformTypeIdentifiers

internal enum BlazeAVAssetResourceLoaderAssociationKey {
    nonisolated(unsafe) static var key: UInt8 = 0
}

internal final class BlazeAVAssetResourceLoaderDelegate: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private struct LoadingRequestBox: @unchecked Sendable {
        let value: AVAssetResourceLoadingRequest
    }

    let loaderQueue = DispatchQueue(label: "com.blaze.cdn.avresourceloader", qos: .userInitiated)
    private let executor: BlazeResilientExecutor
    private let session: URLSession
    private let trustDelegate: BlazeDefaultTrustDelegate
    private let http3CooldownStore: BlazeHTTP3CooldownStore
    private let defaultPriority: BlazeExecutionPriority
    private let enableHTTP3: Bool
    private let disableHTTP3OnSimulator: Bool
    private let protocolClasses: [AnyClass]?
    private let baseHeaders: BlazeHeaders
    private let extraHeaders: BlazeHeaders
    private let userAgentProvider: BlazeUserAgentProvider?
    private let acceptableStatusCodes: ClosedRange<Int>
    private let activeTasksLock = BlazeLock<[ObjectIdentifier: Task<Void, Never>]>([:])

    init(
        executor: BlazeResilientExecutor,
        session: URLSession,
        trustDelegate: BlazeDefaultTrustDelegate,
        http3CooldownStore: BlazeHTTP3CooldownStore,
        defaultPriority: BlazeExecutionPriority,
        enableHTTP3: Bool,
        disableHTTP3OnSimulator: Bool,
        protocolClasses: [AnyClass]?,
        baseHeaders: BlazeHeaders,
        extraHeaders: BlazeHeaders,
        userAgentProvider: BlazeUserAgentProvider?,
        acceptableStatusCodes: ClosedRange<Int> = 200...299
    ) {
        self.executor = executor
        self.session = session
        self.trustDelegate = trustDelegate
        self.http3CooldownStore = http3CooldownStore
        self.defaultPriority = defaultPriority
        self.enableHTTP3 = enableHTTP3
        self.disableHTTP3OnSimulator = disableHTTP3OnSimulator
        self.protocolClasses = protocolClasses
        self.baseHeaders = baseHeaders
        self.extraHeaders = extraHeaders
        self.userAgentProvider = userAgentProvider
        self.acceptableStatusCodes = acceptableStatusCodes
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard let customURL = loadingRequest.request.url,
              let originalURL = Self.restoreOriginalURL(from: customURL) else {
            return false
        }

        var urlRequest = URLRequest(url: originalURL)
        urlRequest.httpMethod = BlazeHTTPMethod.get.rawValue
        let h3Allowed = http3CooldownStore.isHTTP3Allowed(forHost: originalURL.host)
        let wantsHTTP3 = h3Allowed && BlazeRuntimeSupport.resolvesHTTP3Capable(
            enableHTTP3: enableHTTP3,
            disableHTTP3OnSimulator: disableHTTP3OnSimulator,
            protocolClasses: protocolClasses
        )
        urlRequest.assumesHTTP3Capable = wantsHTTP3

        var mergedHeaders = baseHeaders
        if let userAgentProvider, mergedHeaders["User-Agent"] == nil {
            mergedHeaders.set("User-Agent", value: userAgentProvider.userAgentString())
        }
        if mergedHeaders["Accept"] == nil, extraHeaders["Accept"] == nil {
            mergedHeaders.set("Accept", value: "video/mp4")
        }
        mergedHeaders = mergedHeaders.merging(extraHeaders)
        mergedHeaders.apply(to: &urlRequest)

        if let avHeaders = loadingRequest.request.allHTTPHeaderFields {
            for (name, value) in avHeaders where name.lowercased() == "range" {
                urlRequest.setValue(value, forHTTPHeaderField: name)
            }
        }
        if urlRequest.value(forHTTPHeaderField: "Range") == nil {
            if let dataRequest = loadingRequest.dataRequest {
                let start = dataRequest.currentOffset > 0 ? dataRequest.currentOffset : dataRequest.requestedOffset
                if dataRequest.requestsAllDataToEndOfResource {
                    if start > 0 {
                        urlRequest.setValue("bytes=\(start)-", forHTTPHeaderField: "Range")
                    }
                } else if dataRequest.requestedLength > 0 {
                    let end = start + Int64(dataRequest.requestedLength) - 1
                    urlRequest.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
                }
            } else if loadingRequest.contentInformationRequest != nil {
                urlRequest.setValue("bytes=0-1", forHTTPHeaderField: "Range")
            }
        }

        let box = LoadingRequestBox(value: loadingRequest)
        let key = ObjectIdentifier(loadingRequest)
        let requestSnapshot = urlRequest
        let priority = defaultPriority
        let allowedStatuses = acceptableStatusCodes

        let task = Task(priority: priority.taskPriority) { [weak self] in
            guard let self else {
                box.value.finishLoading(with: BlazeError.cancelled)
                return
            }
            defer {
                self.activeTasksLock.withLock { _ = $0.removeValue(forKey: key) }
            }
            let requestID = UUID()
            do {
                try await self.executor.executeStream(
                    requestID: requestID,
                    method: .get,
                    baseRequest: requestSnapshot,
                    allowsRetry: true,
                    initMs: 0
                ) { adapted, ctx, effectiveInterceptors, markYielded in
                    let attemptYielded = BlazeLock(false)
                    @Sendable
                    func runSingleStream(_ wireRequest: URLRequest) async throws -> (statusCode: Int, transport: BlazeTransportMetrics?) {
                        let taskHolder = BlazeTaskHolder<URLSessionDataTask>()
                        let responseLock = BlazeLock<HTTPURLResponse?>(nil)
                        let metricsLock = BlazeLock<BlazeTransportMetrics?>(nil)
                        let responseHookLock = BlazeLock<Task<Void, Never>?>(nil)
                        let infoPopulatedLock = BlazeLock(false)
                        let delegate = self.trustDelegate
                        let cdnSession = self.session

                        let stream = AsyncThrowingStream<Data, Error> { innerContinuation in
                            let dataTask = cdnSession.dataTask(with: wireRequest)
                            dataTask.priority = priority.urlSessionTaskPriority
                            delegate.registerStream(
                                forTaskIdentifier: dataTask.taskIdentifier,
                                requestID: requestID,
                                requiredContentTypePrefix: nil,
                                acceptableStatusCodes: allowedStatuses,
                                captureBackendErrorBody: false,
                                onResponse: { httpResponse in
                                    responseLock.setValue(httpResponse)
                                    if !effectiveInterceptors.isEmpty {
                                        let responseHeaders = BlazeHeaderExtractor.extract(from: httpResponse)
                                        let responseContext = BlazeInterceptorResponseContext(
                                            requestContext: ctx,
                                            statusCode: httpResponse.statusCode,
                                            headers: responseHeaders
                                        )
                                        let hookTask = Task {
                                            for interceptor in effectiveInterceptors {
                                                await interceptor.didReceiveResponse(context: responseContext)
                                            }
                                        }
                                        responseHookLock.setValue(hookTask)
                                    }
                                    if allowedStatuses.contains(httpResponse.statusCode),
                                       let infoRequest = box.value.contentInformationRequest {
                                        let knownLength = Self.parseContentLength(response: httpResponse, fallbackByteCount: 0)
                                        if knownLength > 0,
                                           !infoPopulatedLock.withLock({ let was = $0; $0 = true; return was }) {
                                            let acceptRanges = httpResponse.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased()
                                            infoRequest.isByteRangeAccessSupported = (httpResponse.statusCode == 206) || (acceptRanges?.contains("bytes") == true)
                                            infoRequest.contentLength = knownLength
                                            let mimeType = httpResponse.mimeType ?? "video/mp4"
                                            infoRequest.contentType = UTType(mimeType: mimeType)?.identifier ?? "public.mpeg-4"
                                        }
                                    }
                                },
                                onMetrics: { transportMetrics in
                                    metricsLock.setValue(transportMetrics)
                                },
                                continuation: innerContinuation
                            )
                            taskHolder.register(dataTask)
                            delegate.notifyDidResumeTask(dataTask, requestID: requestID)
                            dataTask.resume()
                        }

                        return try await withTaskCancellationHandler {
                            var streamedBytes: Int64 = 0
                            for try await chunk in stream {
                                if !chunk.isEmpty {
                                    attemptYielded.setValue(true)
                                    markYielded()
                                    streamedBytes += Int64(chunk.count)
                                    box.value.dataRequest?.respond(with: chunk)
                                }
                            }
                            await responseHookLock.value?.value
                            if let infoRequest = box.value.contentInformationRequest,
                               let httpResponse = responseLock.value,
                               !infoPopulatedLock.withLock({ let was = $0; $0 = true; return was }) {
                                let acceptRanges = httpResponse.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased()
                                infoRequest.isByteRangeAccessSupported = (httpResponse.statusCode == 206) || (acceptRanges?.contains("bytes") == true)
                                infoRequest.contentLength = Self.parseContentLength(response: httpResponse, fallbackByteCount: streamedBytes)
                                let mimeType = httpResponse.mimeType ?? "video/mp4"
                                infoRequest.contentType = UTType(mimeType: mimeType)?.identifier ?? "public.mpeg-4"
                            }
                            return (responseLock.value?.statusCode ?? 200, metricsLock.value)
                        } onCancel: {
                            if let dataTask = taskHolder.cancel() {
                                delegate.notifyDidCancelTask(dataTask, requestID: requestID)
                                let reg = delegate.removeStream(forTaskIdentifier: dataTask.taskIdentifier)
                                _ = delegate.consumeMetrics(forTaskIdentifier: dataTask.taskIdentifier)
                                reg?.continuation.finish(throwing: BlazeError.cancelled)
                            }
                        }
                    }

                    do {
                        return try await runSingleStream(adapted)
                    } catch {
                        guard !attemptYielded.value,
                              adapted.assumesHTTP3Capable,
                              BlazeHTTP3CooldownStore.isRequestIdempotentForFallback(adapted),
                              BlazeHTTP3CooldownStore.shouldTriggerFallback(error) else {
                            throw error
                        }
                        self.http3CooldownStore.recordFallbackCooldown(forHost: adapted.url?.host)
                        var fallbackRequest = adapted
                        fallbackRequest.assumesHTTP3Capable = false
                        return try await runSingleStream(fallbackRequest)
                    }
                }
                box.value.finishLoading()
            } catch {
                box.value.finishLoading(with: BlazeError.classify(error))
            }
        }
        activeTasksLock.withLock { $0[key] = task }
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        let key = ObjectIdentifier(loadingRequest)
        let task = activeTasksLock.withLock { $0.removeValue(forKey: key) }
        task?.cancel()
    }

    private static func restoreOriginalURL(from url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased() else {
            return nil
        }
        switch scheme {
        case "blaze-https":
            components.scheme = "https"
        case "blaze-http":
            components.scheme = "http"
        default:
            return nil
        }
        return components.url
    }

    private static func parseContentLength(response: HTTPURLResponse, fallbackByteCount: Int64) -> Int64 {
        if let contentRange = response.value(forHTTPHeaderField: "Content-Range"),
           let slashIndex = contentRange.lastIndex(of: "/") {
            let totalString = contentRange[contentRange.index(after: slashIndex)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let total = Int64(totalString), total > 0 {
                return total
            }
        }
        if response.expectedContentLength > 0 {
            return response.expectedContentLength
        }
        return fallbackByteCount
    }
}
