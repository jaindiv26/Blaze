import Foundation

internal extension BlazeDefaultTrustDelegate {
    // MARK: - Metrics, Upload/Download Progress & Stream Replay

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        let taskID = task.taskIdentifier
        let requestID = tasksLock.withLock { map -> UUID? in
            guard var entry = map[taskID], entry.isActive else { return nil }
            entry.metrics = metrics
            map[taskID] = entry
            return entry.requestID ?? entry.downloadReg?.requestID
        }
        if let eventMonitor, let requestID {
            let summary = BlazeTransportMetrics.from(metrics)
            eventMonitor.request(requestID, didGatherMetrics: summary, rawMetrics: metrics)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        needNewBodyStream completionHandler: @escaping @Sendable (InputStream?) -> Void
    ) {
        let provider = tasksLock.withLock { $0[task.taskIdentifier]?.bodyStreamProvider }
        if let provider {
            completionHandler(provider())
        } else {
            completionHandler(task.originalRequest?.httpBodyStream)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        let handlers = tasksLock.withLock { map -> (upload: (@Sendable (BlazeTransferProgress) -> Void)?, legacy: (@Sendable (BlazeTransferProgress) -> Void)?) in
            let entry = map[task.taskIdentifier]
            return (entry?.uploadProgressHandler, entry?.progressHandler)
        }
        guard handlers.upload != nil || handlers.legacy != nil else { return }
        let progress = BlazeTransferProgress(
            bytesTransferred: totalBytesSent,
            totalBytesExpected: totalBytesExpectedToSend
        )
        handlers.upload?(progress)
        handlers.legacy?(progress)
    }

    // MARK: - Data / Upload / Streaming Delegate

    private static func isStreamContentTypeAcceptable(
        _ contentTypeHeader: String?,
        requiredPrefix: String?,
        acceptableContentTypes: Set<String>?
    ) -> Bool {
        let normalizedMime = contentTypeHeader?
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        if let requiredPrefix {
            guard let normalizedMime, normalizedMime.hasPrefix(requiredPrefix) else {
                return false
            }
        }
        if let acceptableContentTypes, !acceptableContentTypes.isEmpty {
            guard let normalizedMime else { return false }
            if acceptableContentTypes.contains(normalizedMime) { return true }
            if let slash = normalizedMime.firstIndex(of: "/") {
                let typeWildcard = String(normalizedMime[..<slash]) + "/*"
                if acceptableContentTypes.contains(typeWildcard) { return true }
            }
            return acceptableContentTypes.contains("*/*")
        }
        return true
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let entry = tasksLock.withLock { $0[dataTask.taskIdentifier] }
        if let dataReg = entry?.dataReg {
            let httpResponse = response as? HTTPURLResponse
            dataReg.response = httpResponse
            if let maxBytes = dataReg.maxBodyBytes,
               response.expectedContentLength > 0,
               response.expectedContentLength > Int64(maxBytes) {
                dataReg.overflowError = BlazeError.decodingFailed("Response body exceeded limit of \(maxBytes) bytes.")
                completionHandler(.cancel)
                return
            }
            completionHandler(.allow)
            return
        }
        if let uploadReg = entry?.uploadReg {
            uploadReg.response = response as? HTTPURLResponse
            if let maxBytes = uploadReg.maxBodyBytes,
               response.expectedContentLength > 0,
               response.expectedContentLength > Int64(maxBytes) {
                uploadReg.overflowError = BlazeError.decodingFailed("Response body exceeded limit of \(maxBytes) bytes.")
                completionHandler(.cancel)
                return
            }
            completionHandler(.allow)
            return
        }

        guard let reg = entry?.streamReg else {
            completionHandler(.allow)
            return
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            tasksLock.withLock { _ = $0.removeValue(forKey: dataTask.taskIdentifier) }
            reg.continuation.finish(throwing: BlazeError.invalidResponse)
            completionHandler(.cancel)
            return
        }
        reg.onResponse?(httpResponse)
        guard reg.acceptableStatusCodes.contains(httpResponse.statusCode) else {
            if reg.captureBackendErrorBody {
                reg.errorResponse = httpResponse
                reg.errorBuffer = Data()
                completionHandler(.allow)
            } else {
                let headers = BlazeHeaderExtractor.extract(from: httpResponse)
                tasksLock.withLock { _ = $0.removeValue(forKey: dataTask.taskIdentifier) }
                reg.continuation.finish(
                    throwing: BlazeError.backendFailure(statusCode: httpResponse.statusCode, headers: headers)
                )
                completionHandler(.cancel)
            }
            return
        }
        let headers = BlazeHeaderExtractor.extract(from: httpResponse)
        if !Self.isStreamContentTypeAcceptable(
            headers["Content-Type"],
            requiredPrefix: reg.requiredContentTypePrefix,
            acceptableContentTypes: reg.acceptableContentTypes
        ) {
            tasksLock.withLock { _ = $0.removeValue(forKey: dataTask.taskIdentifier) }
            reg.continuation.finish(throwing: BlazeError.invalidResponse)
            completionHandler(.cancel)
            return
        }
        if let maxBytes = reg.maxBodyBytes,
           httpResponse.expectedContentLength > 0,
           httpResponse.expectedContentLength > Int64(maxBytes) {
            tasksLock.withLock { _ = $0.removeValue(forKey: dataTask.taskIdentifier) }
            reg.continuation.finish(
                throwing: BlazeError.decodingFailed("Response body exceeded limit of \(maxBytes) bytes.")
            )
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let entry = tasksLock.withLock { $0[dataTask.taskIdentifier] }
        if let dataReg = entry?.dataReg {
            if let maxBytes = dataReg.maxBodyBytes,
               dataReg.data.count + data.count > maxBytes {
                dataReg.overflowError = BlazeError.decodingFailed("Response body exceeded limit of \(maxBytes) bytes.")
                dataReg.data.removeAll(keepingCapacity: false)
                dataTask.cancel()
                return
            }
            dataReg.data.append(data)
            let downloadHandler = entry?.downloadProgressHandler
            let legacyHandler = entry?.progressHandler
            if downloadHandler != nil || legacyHandler != nil {
                let progress = BlazeTransferProgress(
                    bytesTransferred: Int64(dataReg.data.count),
                    totalBytesExpected: dataTask.countOfBytesExpectedToReceive
                )
                downloadHandler?(progress)
                legacyHandler?(progress)
            }
            return
        }
        if let uploadReg = entry?.uploadReg {
            let cap = uploadReg.maxBodyBytes ?? (16 * 1024 * 1024)
            if uploadReg.data.count + data.count > cap {
                uploadReg.overflowError = BlazeError.decodingFailed("Response body exceeded limit of \(cap) bytes.")
                uploadReg.data.removeAll(keepingCapacity: false)
                dataTask.cancel()
                return
            }
            uploadReg.data.append(data)
            if let downloadHandler = entry?.downloadProgressHandler {
                downloadHandler(BlazeTransferProgress(
                    bytesTransferred: Int64(uploadReg.data.count),
                    totalBytesExpected: dataTask.countOfBytesExpectedToReceive
                ))
            }
            return
        }
        if let reg = entry?.streamReg {
            if reg.errorResponse != nil {
                var buf = reg.errorBuffer ?? Data()
                let remaining = Self.maxDownloadErrorBodyBytes - buf.count
                if remaining > 0 {
                    buf.append(data.prefix(remaining))
                    reg.errorBuffer = buf
                }
                if buf.count >= Self.maxDownloadErrorBodyBytes {
                    dataTask.cancel()
                }
                return
            }
            if let maxBytes = reg.maxBodyBytes {
                reg.receivedBytes += data.count
                if reg.receivedBytes > maxBytes {
                    tasksLock.withLock { _ = $0.removeValue(forKey: dataTask.taskIdentifier) }
                    reg.continuation.finish(
                        throwing: BlazeError.decodingFailed("Response body exceeded limit of \(maxBytes) bytes.")
                    )
                    dataTask.cancel()
                    return
                }
            }
            reg.continuation.yield(data)
        }
    }

    // MARK: - Download Delegate

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if let reg = tasksLock.withLock({ $0[downloadTask.taskIdentifier]?.downloadReg }) {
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
        let registration = tasksLock.withLock { $0[downloadTask.taskIdentifier]?.downloadReg }

        guard let registration else {
            if let desc = downloadTask.taskDescription,
               let rawFallback = URL(string: desc),
               rawFallback.isFileURL,
               let httpResponse = downloadTask.response as? HTTPURLResponse,
               (200..<300).contains(httpResponse.statusCode) {
                let fallbackDest = BlazeRuntimeSupport.reresolvedContainerFileURL(rawFallback)
                if (try? Self.moveDownloadedFile(from: location, to: fallbackDest)) != nil {
                    let result = BlazeDownloadResult(
                        requestID: UUID(),
                        fileURL: fallbackDest,
                        statusCode: httpResponse.statusCode,
                        headers: BlazeHeaderExtractor.extract(from: httpResponse),
                        sourceURL: httpResponse.url
                    )
                    onBackgroundDownloadCompleted?(result)
                }
            }
            return
        }

        guard let httpResponse = downloadTask.response as? HTTPURLResponse else {
            registration.performMoveIfNotCancelled { .failure(BlazeError.invalidResponse) }
            return
        }

        let responseHeaders = BlazeHeaderExtractor.extract(from: httpResponse)
        guard registration.acceptableStatusCodes.contains(httpResponse.statusCode) else {
            registration.performMoveIfNotCancelled {
                let bodyData: Data?
                if captureBackendErrorBody,
                   let handle = try? FileHandle(forReadingFrom: location) {
                    defer { try? handle.close() }
                    bodyData = try? handle.read(upToCount: Self.maxDownloadErrorBodyBytes)
                } else {
                    bodyData = nil
                }
                return .failure(
                    BlazeError.backendFailure(
                        statusCode: httpResponse.statusCode,
                        headers: responseHeaders,
                        bodyData: bodyData
                    )
                )
            }
            return
        }

        registration.performMoveIfNotCancelled {
            do {
                try Self.moveDownloadedFile(from: location, to: registration.destinationURL)
                return .success(
                    BlazeDownloadResult(
                        requestID: registration.requestID,
                        fileURL: registration.destinationURL,
                        statusCode: httpResponse.statusCode,
                        headers: responseHeaders,
                        sourceURL: httpResponse.url
                    )
                )
            } catch {
                return .failure(BlazeError.classify(error))
            }
        }
    }

    internal static func moveDownloadedFile(from location: URL, to destinationURL: URL) throws {
        try BlazeFileOperations.moveReplacingItem(
            from: location,
            to: destinationURL,
            createParentDirectory: true
        )
    }

    // MARK: - Task Completion & Background Session

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let taskID = task.taskIdentifier
        guard let entry = tasksLock.withLock({ $0.removeValue(forKey: taskID) }) else {
            return
        }
        let metrics = entry.metrics
        let eventRequestID = entry.requestID ?? entry.downloadReg?.requestID
        if let eventMonitor, let eventRequestID {
            eventMonitor.request(eventRequestID, didCompleteTaskWithError: error)
        }

        if let dataReg = entry.dataReg {
            if let overflow = dataReg.overflowError {
                dataReg.resume(with: .failure(overflow))
            } else if let error {
                dataReg.resume(with: .failure(error))
            } else if let httpResponse = dataReg.response ?? (task.response as? HTTPURLResponse) {
                dataReg.resume(with: .success((dataReg.data, httpResponse, metrics)))
            } else {
                dataReg.resume(with: .failure(BlazeError.invalidResponse))
            }
            return
        }

        if let uploadReg = entry.uploadReg {
            if let overflow = uploadReg.overflowError {
                uploadReg.resume(with: .failure(overflow))
            } else if let error {
                uploadReg.resume(with: .failure(error))
            } else if let httpResponse = uploadReg.response ?? (task.response as? HTTPURLResponse) {
                uploadReg.resume(with: .success((uploadReg.data, httpResponse, metrics)))
            } else {
                uploadReg.resume(with: .failure(BlazeError.invalidResponse))
            }
            return
        }

        if let streamReg = entry.streamReg {
            streamReg.onMetrics?(metrics.map { BlazeTransportMetrics.from($0) })
            if let errorResponse = streamReg.errorResponse {
                let headers = BlazeHeaderExtractor.extract(from: errorResponse)
                streamReg.continuation.finish(
                    throwing: BlazeError.backendFailure(
                        statusCode: errorResponse.statusCode,
                        headers: headers,
                        bodyData: streamReg.errorBuffer
                    )
                )
            } else if let error {
                streamReg.continuation.finish(throwing: BlazeError.classify(error))
            } else {
                streamReg.continuation.finish()
            }
            return
        }

        if let downloadReg = entry.downloadReg {
            if let pending = downloadReg.pendingResult {
                if case .success(var res) = pending {
                    if let metrics {
                        res = BlazeDownloadResult(
                            requestID: res.requestID,
                            fileURL: res.fileURL,
                            statusCode: res.statusCode,
                            headers: res.headers,
                            sourceURL: res.sourceURL,
                            transport: BlazeTransportMetrics.from(metrics)
                        )
                    }
                    downloadReg.resume(with: .success(res))
                } else {
                    downloadReg.resume(with: pending)
                }
            } else if let error {
                downloadReg.resume(with: .failure(BlazeError.classify(error)))
            } else {
                downloadReg.resume(with: .failure(BlazeError.invalidResponse))
            }
            return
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

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: (any Error)?) {
        let entries = tasksLock.withLock { map -> [TaskEntry] in
            let copy = Array(map.values)
            map.removeAll()
            return copy
        }
        let terminalError = error.map { BlazeError.classify($0) } ?? BlazeError.cancelled
        for entry in entries {
            if let dataReg = entry.dataReg {
                dataReg.resume(with: .failure(terminalError))
            } else if let uploadReg = entry.uploadReg {
                uploadReg.resume(with: .failure(terminalError))
            } else if let streamReg = entry.streamReg {
                streamReg.continuation.finish(throwing: terminalError)
            } else if let downloadReg = entry.downloadReg {
                if error != nil {
                    downloadReg.resume(with: .failure(terminalError))
                } else {
                    downloadReg.cancelAndResume()
                }
            }
        }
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
