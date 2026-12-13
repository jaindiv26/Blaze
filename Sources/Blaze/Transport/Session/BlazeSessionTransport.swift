import Foundation

/// URLSession delegate guaranteeing NO SSL pinning by default (standard OS TLS validation unless an explicit
/// `authenticationChallengeHandler` is supplied), while handling metrics collection, separated upload/download
/// progress streams, redirect policies (scheme, host, and port origin checks), `needNewBodyStream` replay,
/// delegate-based uploads, byte streaming, file downloads, event monitoring, and background session events.
internal final class BlazeDefaultTrustDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, URLSessionDataDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
    internal static let maxDownloadErrorBodyBytes = 1_048_576

    final class StreamRegistration: @unchecked Sendable {
        let continuation: AsyncThrowingStream<Data, Error>.Continuation
        let requiredContentTypePrefix: String?
        let acceptableStatusCodes: ClosedRange<Int>
        let acceptableContentTypes: Set<String>?
        let captureBackendErrorBody: Bool
        let maxBodyBytes: Int?
        var receivedBytes: Int = 0
        let onResponse: (@Sendable (HTTPURLResponse) -> Void)?
        let onMetrics: (@Sendable (BlazeTransportMetrics?) -> Void)?
        var errorResponse: HTTPURLResponse?
        var errorBuffer: Data?

        init(
            continuation: AsyncThrowingStream<Data, Error>.Continuation,
            requiredContentTypePrefix: String?,
            acceptableStatusCodes: ClosedRange<Int> = 200...299,
            acceptableContentTypes: Set<String>? = nil,
            captureBackendErrorBody: Bool = false,
            maxBodyBytes: Int? = nil,
            onResponse: (@Sendable (HTTPURLResponse) -> Void)?,
            onMetrics: (@Sendable (BlazeTransportMetrics?) -> Void)? = nil
        ) {
            self.continuation = continuation
            self.requiredContentTypePrefix = requiredContentTypePrefix
            self.acceptableStatusCodes = acceptableStatusCodes
            self.acceptableContentTypes = acceptableContentTypes
            self.captureBackendErrorBody = captureBackendErrorBody
            self.maxBodyBytes = maxBodyBytes
            self.onResponse = onResponse
            self.onMetrics = onMetrics
        }
    }

    final class UploadRegistration: @unchecked Sendable {
        var response: HTTPURLResponse?
        var data = Data()
        let maxBodyBytes: Int?
        var overflowError: Error?
        private let continuationLock: BlazeLock<CheckedContinuation<(data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?), Error>?>

        init(
            maxBodyBytes: Int? = nil,
            continuation: CheckedContinuation<(data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?), Error>
        ) {
            self.maxBodyBytes = maxBodyBytes
            self.continuationLock = BlazeLock(continuation)
        }

        @discardableResult
        func resume(with result: Result<(data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?), Error>) -> Bool {
            let continuation = continuationLock.withLock { current -> CheckedContinuation<(data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?), Error>? in
                let taken = current
                current = nil
                return taken
            }
            guard let continuation else { return false }
            continuation.resume(with: result)
            return true
        }
    }

    final class DownloadRegistration: @unchecked Sendable {
        private enum MoveState {
            case idle
            case moving
            case completed(Result<BlazeDownloadResult, Error>)
            case cancelled
        }

        let requestID: UUID
        let destinationURL: URL
        let acceptableStatusCodes: ClosedRange<Int>
        let progress: @Sendable (BlazeTransferProgress) -> Void
        private let moveLock = BlazeLock<MoveState>(.idle)
        private let continuationLock: BlazeLock<CheckedContinuation<BlazeDownloadResult, Error>?>

        var pendingResult: Result<BlazeDownloadResult, Error>? {
            moveLock.withLock { state in
                if case .completed(let result) = state {
                    return result
                }
                return nil
            }
        }

        init(
            requestID: UUID,
            destinationURL: URL,
            acceptableStatusCodes: ClosedRange<Int> = 200...299,
            progress: @escaping @Sendable (BlazeTransferProgress) -> Void,
            continuation: CheckedContinuation<BlazeDownloadResult, Error>
        ) {
            self.requestID = requestID
            self.destinationURL = destinationURL
            self.acceptableStatusCodes = acceptableStatusCodes
            self.progress = progress
            self.continuationLock = BlazeLock(continuation)
        }

        /// Executes `work` only if the download has not already been cancelled, without holding
        /// the spinlock across blocking filesystem I/O, and discards the output if cancelled mid-move.
        func performMoveIfNotCancelled(_ work: () -> Result<BlazeDownloadResult, Error>) {
            let shouldProceed = moveLock.withLock { state -> Bool in
                guard case .idle = state else { return false }
                state = .moving
                return true
            }
            guard shouldProceed else { return }

            let outcome = work()

            let cancelledDuringWork = moveLock.withLock { state -> Bool in
                if case .cancelled = state {
                    return true
                }
                state = .completed(outcome)
                return false
            }
            if cancelledDuringWork {
                if case .success(let res) = outcome {
                    try? FileManager.default.removeItem(at: res.fileURL)
                }
            }
        }

        @discardableResult
        func cancelAndResume() -> Bool {
            moveLock.withLock { state in
                state = .cancelled
            }
            return resume(with: .failure(BlazeError.cancelled))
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

    internal struct TaskEntry: @unchecked Sendable {
        var isActive: Bool = false
        var requestID: UUID?
        var metrics: URLSessionTaskMetrics?
        var isTaintedCrossOrigin: Bool = false
        var redirectPolicy: BlazeRedirectPolicy?
        var progressHandler: (@Sendable (BlazeTransferProgress) -> Void)?
        var uploadProgressHandler: (@Sendable (BlazeTransferProgress) -> Void)?
        var downloadProgressHandler: (@Sendable (BlazeTransferProgress) -> Void)?
        var bodyStreamProvider: (@Sendable () -> InputStream?)?
        var dataReg: UploadRegistration?
        var uploadReg: UploadRegistration?
        var streamReg: StreamRegistration?
        var downloadReg: DownloadRegistration?
    }

    internal let redirectPolicy: BlazeRedirectPolicy
    internal let redirectHandler: BlazeRedirectHandler?
    internal let sensitiveRedirectHeaders: Set<String>
    internal let authenticationChallengeHandler: BlazeAuthenticationChallengeHandler?
    internal let onBackgroundDownloadCompleted: (@Sendable (BlazeDownloadResult) -> Void)?
    internal let captureBackendErrorBody: Bool
    internal let eventMonitor: (any BlazeEventMonitor)?
    internal let tasksLock = BlazeLock<[Int: TaskEntry]>([:])
    internal let backgroundHandlerLock = BlazeLock<(@Sendable () -> Void)?>(nil)

    init(
        redirectPolicy: BlazeRedirectPolicy = .followAll,
        redirectHandler: BlazeRedirectHandler? = nil,
        additionalSensitiveRedirectHeaders: Set<String> = [],
        authenticationChallengeHandler: BlazeAuthenticationChallengeHandler? = nil,
        onBackgroundDownloadCompleted: (@Sendable (BlazeDownloadResult) -> Void)? = nil,
        captureBackendErrorBody: Bool = false,
        eventMonitor: (any BlazeEventMonitor)? = nil
    ) {
        self.redirectPolicy = redirectPolicy
        self.redirectHandler = redirectHandler
        self.sensitiveRedirectHeaders = BlazeRedirectSanitizer.effectiveSensitiveHeaders(
            additional: additionalSensitiveRedirectHeaders
        )
        self.authenticationChallengeHandler = authenticationChallengeHandler
        self.onBackgroundDownloadCompleted = onBackgroundDownloadCompleted
        self.captureBackendErrorBody = captureBackendErrorBody
        self.eventMonitor = eventMonitor
    }

    internal var pendingMetricsCountForTesting: Int {
        tasksLock.withLock { $0.values.count { $0.metrics != nil } }
    }

    func setBackgroundCompletionHandler(_ handler: @escaping @Sendable () -> Void) {
        backgroundHandlerLock.setValue(handler)
    }

    func registerRequestID(_ requestID: UUID, forTaskIdentifier identifier: Int) {
        tasksLock.withLock { map in
            var entry = map[identifier] ?? TaskEntry()
            entry.isActive = true
            entry.requestID = requestID
            map[identifier] = entry
        }
    }

    func notifyDidResumeTask(_ task: URLSessionTask, requestID: UUID?) {
        guard let eventMonitor, let resolvedID = requestID ?? tasksLock.withLock({ $0[task.taskIdentifier]?.requestID }),
              let urlRequest = task.currentRequest ?? task.originalRequest else { return }
        eventMonitor.request(resolvedID, didResumeTask: task.taskIdentifier, urlRequest: urlRequest)
    }

    func notifyDidCancelTask(_ task: URLSessionTask, requestID: UUID?) {
        guard let eventMonitor, let resolvedID = requestID ?? tasksLock.withLock({ $0[task.taskIdentifier]?.requestID }) else {
            return
        }
        eventMonitor.request(resolvedID, didCancelTask: task.taskIdentifier)
    }

    func registerBodyStreamProvider(
        forTaskIdentifier identifier: Int,
        provider: @escaping @Sendable () -> InputStream?
    ) {
        tasksLock.withLock { map in
            var entry = map[identifier] ?? TaskEntry()
            entry.isActive = true
            entry.bodyStreamProvider = provider
            map[identifier] = entry
        }
    }

    func registerProgressHandler(
        forTaskIdentifier identifier: Int,
        handler: @escaping @Sendable (BlazeTransferProgress) -> Void
    ) {
        tasksLock.withLock { map in
            var entry = map[identifier] ?? TaskEntry()
            entry.isActive = true
            entry.progressHandler = handler
            map[identifier] = entry
        }
    }

    func registerUploadProgressHandler(
        forTaskIdentifier identifier: Int,
        handler: @escaping @Sendable (BlazeTransferProgress) -> Void
    ) {
        tasksLock.withLock { map in
            var entry = map[identifier] ?? TaskEntry()
            entry.isActive = true
            entry.uploadProgressHandler = handler
            map[identifier] = entry
        }
    }

    func registerDownloadProgressHandler(
        forTaskIdentifier identifier: Int,
        handler: @escaping @Sendable (BlazeTransferProgress) -> Void
    ) {
        tasksLock.withLock { map in
            var entry = map[identifier] ?? TaskEntry()
            entry.isActive = true
            entry.downloadProgressHandler = handler
            map[identifier] = entry
        }
    }

    func registerRedirectPolicy(forTaskIdentifier identifier: Int, policy: BlazeRedirectPolicy) {
        tasksLock.withLock { map in
            var entry = map[identifier] ?? TaskEntry()
            entry.redirectPolicy = policy
            map[identifier] = entry
        }
    }

    func registerDataTask(
        forTaskIdentifier identifier: Int,
        requestID: UUID? = nil,
        registration: UploadRegistration
    ) {
        tasksLock.withLock { map in
            var entry = map[identifier] ?? TaskEntry()
            entry.isActive = true
            if let requestID { entry.requestID = requestID }
            entry.dataReg = registration
            map[identifier] = entry
        }
    }

    func removeDataTask(forTaskIdentifier identifier: Int) -> UploadRegistration? {
        tasksLock.withLock { map in
            guard let entry = map.removeValue(forKey: identifier) else { return nil }
            return entry.dataReg
        }
    }

    func consumeMetrics(forTaskIdentifier identifier: Int) -> URLSessionTaskMetrics? {
        tasksLock.withLock { map in
            guard var entry = map[identifier] else { return nil }
            let metrics = entry.metrics
            entry.isActive = false
            entry.metrics = nil
            entry.progressHandler = nil
            entry.uploadProgressHandler = nil
            entry.downloadProgressHandler = nil
            entry.bodyStreamProvider = nil
            if entry.dataReg == nil, entry.uploadReg == nil, entry.streamReg == nil, entry.downloadReg == nil {
                map.removeValue(forKey: identifier)
            } else {
                map[identifier] = entry
            }
            return metrics
        }
    }

    func registerStream(
        forTaskIdentifier identifier: Int,
        requestID: UUID? = nil,
        requiredContentTypePrefix: String? = nil,
        acceptableStatusCodes: ClosedRange<Int> = 200...299,
        acceptableContentTypes: Set<String>? = nil,
        captureBackendErrorBody: Bool = false,
        maxBodyBytes: Int? = nil,
        onResponse: (@Sendable (HTTPURLResponse) -> Void)? = nil,
        onMetrics: (@Sendable (BlazeTransportMetrics?) -> Void)? = nil,
        continuation: AsyncThrowingStream<Data, Error>.Continuation
    ) {
        tasksLock.withLock { map in
            var entry = map[identifier] ?? TaskEntry()
            entry.isActive = true
            if let requestID { entry.requestID = requestID }
            entry.streamReg = StreamRegistration(
                continuation: continuation,
                requiredContentTypePrefix: requiredContentTypePrefix?.lowercased(),
                acceptableStatusCodes: acceptableStatusCodes,
                acceptableContentTypes: acceptableContentTypes.map { Set($0.map { $0.lowercased() }) },
                captureBackendErrorBody: captureBackendErrorBody,
                maxBodyBytes: maxBodyBytes,
                onResponse: onResponse,
                onMetrics: onMetrics
            )
            map[identifier] = entry
        }
    }

    @discardableResult
    func removeStream(forTaskIdentifier identifier: Int) -> StreamRegistration? {
        tasksLock.withLock { $0.removeValue(forKey: identifier)?.streamReg }
    }

    func registerUpload(
        forTaskIdentifier identifier: Int,
        requestID: UUID? = nil,
        registration: UploadRegistration
    ) {
        tasksLock.withLock { map in
            var entry = map[identifier] ?? TaskEntry()
            entry.isActive = true
            if let requestID { entry.requestID = requestID }
            entry.uploadReg = registration
            map[identifier] = entry
        }
    }

    func removeUpload(forTaskIdentifier identifier: Int) -> UploadRegistration? {
        tasksLock.withLock { map in
            map.removeValue(forKey: identifier)?.uploadReg
        }
    }

    func registerDownload(
        forTaskIdentifier identifier: Int,
        registration: DownloadRegistration
    ) {
        tasksLock.withLock { map in
            var entry = map[identifier] ?? TaskEntry()
            entry.isActive = true
            entry.requestID = registration.requestID
            entry.downloadReg = registration
            map[identifier] = entry
        }
    }

    func removeDownload(forTaskIdentifier identifier: Int) -> DownloadRegistration? {
        tasksLock.withLock { map in
            map.removeValue(forKey: identifier)?.downloadReg
        }
    }
}
