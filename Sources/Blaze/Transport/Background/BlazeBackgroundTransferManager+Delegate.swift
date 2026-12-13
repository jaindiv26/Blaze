import Foundation

internal extension BlazeBackgroundTransferManager {
    // MARK: - Delegate Callbacks

    func handleDownloadProgress(taskIdentifier: Int, totalWritten: Int64, totalExpected: Int64) {
        guard let record = recordsLock.value[taskIdentifier] else { return }
        emit(
            .progress(
                requestID: record.id,
                taskIdentifier: taskIdentifier,
                kind: .download,
                progress: BlazeTransferProgress(
                    bytesTransferred: totalWritten,
                    totalBytesExpected: totalExpected
                )
            )
        )
    }

    func handleUploadProgress(taskIdentifier: Int, totalSent: Int64, totalExpected: Int64) {
        guard let record = recordsLock.value[taskIdentifier] else { return }
        emit(
            .progress(
                requestID: record.id,
                taskIdentifier: taskIdentifier,
                kind: .upload,
                progress: BlazeTransferProgress(
                    bytesTransferred: totalSent,
                    totalBytesExpected: totalExpected
                )
            )
        )
    }

    func handleUploadResponseData(task: URLSessionDataTask, data: Data) {
        let taskIdentifier = task.taskIdentifier
        let overflowed = uploadBuffersByTaskID.withLock { buffers -> Bool in
            var current = buffers[taskIdentifier] ?? Data()
            if current.count + data.count > Self.maxUploadResponseBufferBytes {
                buffers.removeValue(forKey: taskIdentifier)
                return true
            }
            current.append(data)
            buffers[taskIdentifier] = current
            return false
        }
        if overflowed {
            uploadOverflowTaskIDs.withLock { _ = $0.insert(taskIdentifier) }
            task.cancel()
        }
    }

    func handleDownloadFinished(downloadTask: URLSessionDownloadTask, location: URL) {
        let taskID = downloadTask.taskIdentifier
        let record = recordsLock.value[taskID]
        let requestID = record?.id ?? UUID()

        let destinationURL: URL?
        if let configuredDest = record?.resolvedDestinationURL(fileManager: fileManager) {
            destinationURL = configuredDest
        } else if let desc = downloadTask.taskDescription,
                  let fallback = URL(string: desc),
                  fallback.isFileURL {
            destinationURL = BlazeRuntimeSupport.reresolvedContainerFileURL(fallback, fileManager: fileManager)
        } else {
            destinationURL = nil
        }

        guard let httpResponse = downloadTask.response as? HTTPURLResponse else {
            downloadOutcomesByTaskID.withLock { $0[taskID] = .failure(.invalidResponse) }
            return
        }

        let headers = BlazeHeaderExtractor.extract(from: httpResponse)
        guard configuration.acceptableStatusCodes.contains(httpResponse.statusCode) else {
            downloadOutcomesByTaskID.withLock {
                $0[taskID] = .failure(.backendFailure(statusCode: httpResponse.statusCode, headers: headers))
            }
            return
        }

        guard let destinationURL else {
            downloadOutcomesByTaskID.withLock {
                $0[taskID] = .failure(.underlying("Missing destination URL for background download."))
            }
            return
        }

        do {
            try BlazeFileOperations.moveReplacingItem(
                from: location,
                to: destinationURL,
                createParentDirectory: true,
                fileManager: fileManager
            )
            let completion = BlazeBackgroundTransferCompletion(
                requestID: requestID,
                taskIdentifier: taskID,
                kind: .download,
                statusCode: httpResponse.statusCode,
                headers: headers,
                fileURL: destinationURL,
                responseData: nil,
                sourceURL: httpResponse.url ?? record?.sourceURL
            )
            downloadOutcomesByTaskID.withLock { $0[taskID] = .success(completion) }
        } catch {
            downloadOutcomesByTaskID.withLock { $0[taskID] = .failure(BlazeError.classify(error)) }
        }
    }

    func handleTaskCompleted(task: URLSessionTask, error: (any Error)?) {
        let taskID = task.taskIdentifier
        let record = removeRecordQueued(forTaskIdentifier: taskID)
        let pendingDownload = downloadOutcomesByTaskID.withLock { $0.removeValue(forKey: taskID) }
        let uploadData = uploadBuffersByTaskID.withLock { $0.removeValue(forKey: taskID) }
        let uploadOverflowed = uploadOverflowTaskIDs.withLock { $0.remove(taskID) != nil }

        if let stagingURL = record?.resolvedStagingFileURL(stagingDirectory: stagingDirectory) {
            DispatchQueue.global(qos: .utility).async {
                try? FileManager.default.removeItem(at: stagingURL)
            }
        }

        let inferredKind: BlazeBackgroundTransferKind = record?.kind
            ?? (task is URLSessionDownloadTask ? .download : .upload)
        let requestID = record?.id ?? UUID()

        if uploadOverflowed {
            emit(
                .failed(
                    requestID: requestID,
                    taskIdentifier: taskID,
                    kind: inferredKind,
                    error: .decodingFailed("Background upload response exceeded limit of \(Self.maxUploadResponseBufferBytes) bytes.")
                )
            )
            return
        }

        if let error {
            emit(
                .failed(
                    requestID: requestID,
                    taskIdentifier: taskID,
                    kind: inferredKind,
                    error: BlazeError.classify(error)
                )
            )
            return
        }

        if let pendingDownload {
            switch pendingDownload {
            case .success(let completion):
                emit(.downloadCompleted(completion))
            case .failure(let failure):
                emit(.failed(requestID: requestID, taskIdentifier: taskID, kind: .download, error: failure))
            }
            return
        }

        guard let httpResponse = task.response as? HTTPURLResponse else {
            emit(.failed(requestID: requestID, taskIdentifier: taskID, kind: inferredKind, error: .invalidResponse))
            return
        }

        let headers = BlazeHeaderExtractor.extract(from: httpResponse)
        guard configuration.acceptableStatusCodes.contains(httpResponse.statusCode) else {
            emit(
                .failed(
                    requestID: requestID,
                    taskIdentifier: taskID,
                    kind: inferredKind,
                    error: .backendFailure(
                        statusCode: httpResponse.statusCode,
                        headers: headers,
                        bodyData: uploadData
                    )
                )
            )
            return
        }

        let completion = BlazeBackgroundTransferCompletion(
            requestID: requestID,
            taskIdentifier: taskID,
            kind: inferredKind,
            statusCode: httpResponse.statusCode,
            headers: headers,
            fileURL: record?.destinationURL,
            responseData: uploadData,
            sourceURL: httpResponse.url ?? record?.sourceURL
        )
        switch inferredKind {
        case .download:
            emit(.downloadCompleted(completion))
        case .upload:
            emit(.uploadCompleted(completion))
        }
    }

    func handleSessionFinishedEvents() {
        let handlers = backgroundHandlersLock.withLock { list -> [(@Sendable () -> Void)] in
            let copy = list
            list.removeAll()
            return copy
        }
        guard !handlers.isEmpty else { return }
        DispatchQueue.main.async {
            for handler in handlers {
                handler()
            }
        }
    }

    // MARK: - URLSessionDelegate Bridge

    internal final class DelegateBridge: NSObject,
                                         URLSessionDelegate,
                                         URLSessionTaskDelegate,
                                         URLSessionDataDelegate,
                                         URLSessionDownloadDelegate,
                                         @unchecked Sendable {
        private weak var manager: BlazeBackgroundTransferManager?
        private let redirectPolicy: BlazeRedirectPolicy
        private let sensitiveRedirectHeaders: Set<String>
        private let authenticationChallengeHandler: BlazeAuthenticationChallengeHandler?
        private let taintedCrossOriginTaskIDs = BlazeLock<Set<Int>>([])

        init(
            redirectPolicy: BlazeRedirectPolicy,
            additionalSensitiveRedirectHeaders: Set<String>,
            authenticationChallengeHandler: BlazeAuthenticationChallengeHandler?
        ) {
            self.redirectPolicy = redirectPolicy
            self.sensitiveRedirectHeaders = BlazeRedirectSanitizer.effectiveSensitiveHeaders(
                additional: additionalSensitiveRedirectHeaders
            )
            self.authenticationChallengeHandler = authenticationChallengeHandler
        }

        func attach(manager: BlazeBackgroundTransferManager) {
            self.manager = manager
        }

        func urlSession(
            _ session: URLSession,
            didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            BlazeAuthChallengeDispatcher.dispatch(
                challenge,
                handler: authenticationChallengeHandler,
                completionHandler: completionHandler
            )
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            BlazeAuthChallengeDispatcher.dispatch(
                challenge,
                handler: authenticationChallengeHandler,
                completionHandler: completionHandler
            )
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            let taskID = task.taskIdentifier
            let hopSource = response.url ?? task.currentRequest?.url ?? task.originalRequest?.url
            let alreadyTainted = taintedCrossOriginTaskIDs.withLock { $0.contains(taskID) }
            let evaluation = BlazeRedirectSanitizer.evaluate(
                originalRequestURL: task.originalRequest?.url,
                hopSourceURL: hopSource,
                proposedRequest: request,
                policy: redirectPolicy,
                sensitiveHeaders: sensitiveRedirectHeaders,
                alreadyTainted: alreadyTainted,
                markTainted: {
                    taintedCrossOriginTaskIDs.withLock { _ = $0.insert(taskID) }
                }
            )
            completionHandler(evaluation.resolvedRequest)
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didSendBodyData bytesSent: Int64,
            totalBytesSent: Int64,
            totalBytesExpectedToSend: Int64
        ) {
            manager?.handleUploadProgress(
                taskIdentifier: task.taskIdentifier,
                totalSent: totalBytesSent,
                totalExpected: totalBytesExpectedToSend
            )
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            manager?.handleUploadResponseData(task: dataTask, data: data)
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didWriteData bytesWritten: Int64,
            totalBytesWritten: Int64,
            totalBytesExpectedToWrite: Int64
        ) {
            manager?.handleDownloadProgress(
                taskIdentifier: downloadTask.taskIdentifier,
                totalWritten: totalBytesWritten,
                totalExpected: totalBytesExpectedToWrite
            )
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didFinishDownloadingTo location: URL
        ) {
            manager?.handleDownloadFinished(downloadTask: downloadTask, location: location)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            taintedCrossOriginTaskIDs.withLock { _ = $0.remove(task.taskIdentifier) }
            manager?.handleTaskCompleted(task: task, error: error)
        }

        func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
            manager?.handleSessionFinishedEvents()
        }

        func urlSession(_ session: URLSession, didBecomeInvalidWithError error: (any Error)?) {
            taintedCrossOriginTaskIDs.withLock { $0.removeAll() }
            manager?.handleSessionFinishedEvents()
        }
    }
}
