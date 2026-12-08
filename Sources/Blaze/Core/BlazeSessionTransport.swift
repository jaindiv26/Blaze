import Foundation

/// Utility for extracting normalized `BlazeHeaders` from `HTTPURLResponse` or raw header dictionaries.
internal enum BlazeHeaderExtractor {
    static func extract(from response: HTTPURLResponse) -> BlazeHeaders {
        extract(from: response.allHeaderFields as? [String: String])
    }

    static func extract(from fields: [String: String]?) -> BlazeHeaders {
        var headers = BlazeHeaders()
        guard let fields else { return headers }
        for (key, value) in fields {
            headers.set(key, value: value)
        }
        return headers
    }
}

/// Thread-safe runtime host/base URL manager allowing dynamic host switching.
public final class BlazeHostManager: @unchecked Sendable {
    private let baseURLLock: BlazeLock<URL>

    public init(baseURL: URL) {
        self.baseURLLock = BlazeLock(baseURL)
    }

    public var currentBaseURL: URL {
        baseURLLock.value
    }

    public var currentHost: String? {
        baseURLLock.value.host
    }

    /// Replaces the entire base URL used for subsequent requests.
    public func updateBaseURL(_ newBaseURL: URL) {
        baseURLLock.setValue(newBaseURL)
    }

    /// Updates only the host (and optional port/scheme) of the active base URL.
    public func updateHost(_ newHost: String, scheme: String? = nil, port: Int? = nil) throws {
        let trimmed = newHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw BlazeError.invalidURL(newHost)
        }
        try baseURLLock.withLock { url in
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                throw BlazeError.invalidURL(url.absoluteString)
            }
            components.host = trimmed
            if let scheme {
                components.scheme = scheme
            }
            if let port {
                components.port = port
            }
            guard let updated = components.url else {
                throw BlazeError.invalidURL(trimmed)
            }
            url = updated
        }
    }

    /// Resolves the effective base URL for a request considering runtime switches and per-request overrides.
    public func resolveBaseURL(
        baseURLOverride: URL?,
        hostOverride: String?
    ) throws -> URL {
        let base = baseURLOverride ?? baseURLLock.value
        guard let hostOverride,
              !hostOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return base
        }
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw BlazeError.invalidURL(base.absoluteString)
        }
        components.host = hostOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let resolved = components.url else {
            throw BlazeError.invalidURL(hostOverride)
        }
        return resolved
    }
}

/// URLSession delegate guaranteeing NO SSL pinning (standard OS TLS validation only),
/// while handling metrics collection, upload/download progress, redirect policies,
/// byte streaming (`dataTask`), file downloads (`downloadTask`), and background session events.
internal final class BlazeDefaultTrustDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, URLSessionDataDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
    struct StreamRegistration: Sendable {
        let continuation: AsyncThrowingStream<Data, Error>.Continuation
    }

    final class DownloadRegistration: @unchecked Sendable {
        let requestID: UUID
        let destinationURL: URL
        let progress: @Sendable (BlazeTransferProgress) -> Void
        private let continuationLock: BlazeLock<CheckedContinuation<BlazeDownloadResult, Error>?>

        init(
            requestID: UUID,
            destinationURL: URL,
            progress: @escaping @Sendable (BlazeTransferProgress) -> Void,
            continuation: CheckedContinuation<BlazeDownloadResult, Error>
        ) {
            self.requestID = requestID
            self.destinationURL = destinationURL
            self.progress = progress
            self.continuationLock = BlazeLock(continuation)
        }

        @discardableResult
        func resume(with result: Result<BlazeDownloadResult, Error>) -> Bool {
            let continuation = continuationLock.withLock { current -> CheckedContinuation<BlazeDownloadResult, Error>? in
                let taken = current
                current = nil
                return taken
            }
            guard let continuation else { return false }
            continuation.resume(with: result)
            return true
        }
    }

    private let redirectPolicy: BlazeRedirectPolicy
    private let metricsByTaskID = BlazeLock<[Int: URLSessionTaskMetrics]>([:])
    private let progressHandlersByTaskID = BlazeLock<[Int: @Sendable (BlazeTransferProgress) -> Void]>([:])
    private let streamByTaskID = BlazeLock<[Int: StreamRegistration]>([:])
    private let downloadByTaskID = BlazeLock<[Int: DownloadRegistration]>([:])
    private let backgroundHandlerLock = BlazeLock<(@Sendable () -> Void)?>(nil)

    init(redirectPolicy: BlazeRedirectPolicy = .followAll) {
        self.redirectPolicy = redirectPolicy
    }

    func setBackgroundCompletionHandler(_ handler: @escaping @Sendable () -> Void) {
        backgroundHandlerLock.setValue(handler)
    }

    func registerProgressHandler(
        forTaskIdentifier identifier: Int,
        handler: @escaping @Sendable (BlazeTransferProgress) -> Void
    ) {
        progressHandlersByTaskID.withLock { $0[identifier] = handler }
    }

    func consumeMetrics(forTaskIdentifier identifier: Int) -> URLSessionTaskMetrics? {
        progressHandlersByTaskID.withLock { _ = $0.removeValue(forKey: identifier) }
        return metricsByTaskID.withLock { $0.removeValue(forKey: identifier) }
    }

    func registerStream(
        forTaskIdentifier identifier: Int,
        continuation: AsyncThrowingStream<Data, Error>.Continuation
    ) {
        streamByTaskID.withLock { $0[identifier] = StreamRegistration(continuation: continuation) }
    }

    func removeStream(forTaskIdentifier identifier: Int) {
        _ = streamByTaskID.withLock { $0.removeValue(forKey: identifier) }
    }

    func registerDownload(
        forTaskIdentifier identifier: Int,
        registration: DownloadRegistration
    ) {
        downloadByTaskID.withLock { $0[identifier] = registration }
    }

    // MARK: TLS (No Pinning)

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        completionHandler(.performDefaultHandling, nil)
    }

    // MARK: Redirects

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        switch redirectPolicy {
        case .followAll:
            completionHandler(request)
        case .deny:
            completionHandler(nil)
        case .followSameHostOnly:
            let origScheme = task.originalRequest?.url?.scheme?.lowercased()
            let origHost = task.originalRequest?.url?.host?.lowercased()
            let newScheme = request.url?.scheme?.lowercased()
            let newHost = request.url?.host?.lowercased()
            if origScheme == newScheme && origHost == newHost {
                completionHandler(request)
            } else {
                completionHandler(nil)
            }
        }
    }

    // MARK: Metrics & Upload Progress

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        metricsByTaskID.withLock { $0[task.taskIdentifier] = metrics }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        let handler = progressHandlersByTaskID.value[task.taskIdentifier]
        handler?(BlazeTransferProgress(
            bytesTransferred: totalBytesSent,
            totalBytesExpected: totalBytesExpectedToSend
        ))
    }

    // MARK: Byte Streaming Delegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let reg = streamByTaskID.value[dataTask.taskIdentifier] else {
            completionHandler(.allow)
            return
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            streamByTaskID.withLock { _ = $0.removeValue(forKey: dataTask.taskIdentifier) }
            reg.continuation.finish(throwing: BlazeError.invalidResponse)
            completionHandler(.cancel)
            return
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            let headers = BlazeHeaderExtractor.extract(from: httpResponse)
            streamByTaskID.withLock { _ = $0.removeValue(forKey: dataTask.taskIdentifier) }
            reg.continuation.finish(
                throwing: BlazeError.backendFailure(statusCode: httpResponse.statusCode, headers: headers)
            )
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if let reg = streamByTaskID.value[dataTask.taskIdentifier] {
            reg.continuation.yield(data)
        }
    }

    // MARK: Download Delegate

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if let reg = downloadByTaskID.value[downloadTask.taskIdentifier] {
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
        let registration = downloadByTaskID.withLock { $0.removeValue(forKey: downloadTask.taskIdentifier) }
        guard let registration else { return }

        guard let httpResponse = downloadTask.response as? HTTPURLResponse else {
            registration.resume(with: .failure(BlazeError.invalidResponse))
            return
        }

        let responseHeaders = BlazeHeaderExtractor.extract(from: httpResponse)
        guard (200..<300).contains(httpResponse.statusCode) else {
            let bodyData = try? Data(contentsOf: location)
            registration.resume(
                with: .failure(
                    BlazeError.backendFailure(
                        statusCode: httpResponse.statusCode,
                        headers: responseHeaders,
                        bodyData: bodyData
                    )
                )
            )
            return
        }

        do {
            let fm = FileManager.default
            let parent = registration.destinationURL.deletingLastPathComponent()
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            if fm.fileExists(atPath: registration.destinationURL.path) {
                try fm.removeItem(at: registration.destinationURL)
            }
            try fm.moveItem(at: location, to: registration.destinationURL)
            registration.resume(
                with: .success(
                    BlazeDownloadResult(
                        requestID: registration.requestID,
                        fileURL: registration.destinationURL,
                        statusCode: httpResponse.statusCode,
                        headers: responseHeaders,
                        sourceURL: httpResponse.url
                    )
                )
            )
        } catch {
            registration.resume(with: .failure(BlazeError.classify(error)))
        }
    }

    // MARK: Task Completion & Background Session

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let taskID = task.taskIdentifier

        if let streamReg = streamByTaskID.withLock({ $0.removeValue(forKey: taskID) }) {
            if let error {
                streamReg.continuation.finish(throwing: BlazeError.classify(error))
            } else {
                streamReg.continuation.finish()
            }
        }

        if let downloadReg = downloadByTaskID.withLock({ $0.removeValue(forKey: taskID) }) {
            if let error {
                downloadReg.resume(with: .failure(BlazeError.classify(error)))
            } else {
                downloadReg.resume(with: .failure(BlazeError.invalidResponse))
            }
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
}
