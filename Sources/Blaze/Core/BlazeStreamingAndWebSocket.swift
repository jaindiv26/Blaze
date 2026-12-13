import Foundation
import Network

// MARK: - Server-Sent Events (SSE)

/// A parsed Server-Sent Event frame (`text/event-stream`).
public struct BlazeSSEEvent: Sendable, Equatable {
    public let id: String?
    public let event: String?
    public let data: String
    public let retryMs: Int?

    public init(id: String? = nil, event: String? = nil, data: String, retryMs: Int? = nil) {
        self.id = id
        self.event = event
        self.data = data
        self.retryMs = retryMs
    }
}

/// Incremental WHATWG-compliant parser converting UTF-8 byte chunks (including split multi-byte sequences,
/// BOM headers, and `\r\n`/`\r`/`\n` boundaries) into `BlazeSSEEvent` records with bounded buffer protection.
internal struct BlazeSSEParser: Sendable {
    static let defaultMaxBufferedBytes = 16 * 1024 * 1024

    let maxBufferedBytes: Int
    private var pendingBytes = Data()
    private var strippedBOM = false
    private var pendingCR = false
    private var buffer = ""
    private var bufferOffset: String.Index
    private var currentID: String?
    private var currentEvent: String?
    private var dataLines: [String] = []
    private var accumulatedDataBytes: Int = 0
    private var currentRetryMs: Int?

    init(maxBufferedBytes: Int = BlazeSSEParser.defaultMaxBufferedBytes) {
        self.maxBufferedBytes = max(1, maxBufferedBytes)
        self.bufferOffset = self.buffer.startIndex
    }

    private var unreadBufferByteCount: Int {
        buffer.utf8.distance(from: bufferOffset, to: buffer.endIndex)
    }

    mutating func feed(_ chunk: Data) throws -> [BlazeSSEEvent] {
        guard !chunk.isEmpty else { return [] }
        let projectedBytes = pendingBytes.count + unreadBufferByteCount + accumulatedDataBytes + chunk.count
        if projectedBytes > maxBufferedBytes {
            resetBuffers()
            throw BlazeError.decodingFailed("SSE stream buffer exceeded limit of \(maxBufferedBytes) bytes.")
        }
        pendingBytes.append(chunk)
        let decoded = extractUTF8Text(flushingAll: false)
        guard !decoded.isEmpty else { return [] }
        appendNormalized(decoded)
        if unreadBufferByteCount + accumulatedDataBytes > maxBufferedBytes {
            resetBuffers()
            throw BlazeError.decodingFailed("SSE stream buffer exceeded limit of \(maxBufferedBytes) bytes.")
        }
        return drainCompleteLines()
    }

    mutating func finish() -> [BlazeSSEEvent] {
        pendingBytes.removeAll()
        pendingCR = false

        var events = drainCompleteLines()
        if bufferOffset < buffer.endIndex {
            let tail = String(buffer[bufferOffset...])
            buffer.removeAll()
            bufferOffset = buffer.startIndex
            _ = processLine(tail)
        } else {
            buffer.removeAll()
            bufferOffset = buffer.startIndex
        }
        if let finalEvent = flushEvent() {
            events.append(finalEvent)
        }
        return events
    }

    private mutating func resetBuffers() {
        pendingBytes.removeAll(keepingCapacity: false)
        buffer.removeAll(keepingCapacity: false)
        bufferOffset = buffer.startIndex
        dataLines.removeAll(keepingCapacity: false)
        accumulatedDataBytes = 0
        currentEvent = nil
        currentRetryMs = nil
        pendingCR = false
    }

    private mutating func extractUTF8Text(flushingAll: Bool) -> String {
        guard !pendingBytes.isEmpty else { return "" }
        if !strippedBOM {
            if pendingBytes.starts(with: [0xEF, 0xBB, 0xBF]) {
                pendingBytes.removeFirst(3)
                strippedBOM = true
            } else if !flushingAll,
                      (pendingBytes == Data([0xEF]) || pendingBytes == Data([0xEF, 0xBB])) {
                return ""
            } else {
                strippedBOM = true
            }
        }
        guard !pendingBytes.isEmpty else { return "" }
        if let valid = String(data: pendingBytes, encoding: .utf8) {
            pendingBytes.removeAll(keepingCapacity: true)
            return valid
        }
        if !flushingAll, let splitIndex = Self.incompleteTrailingUTF8Index(in: pendingBytes) {
            let prefix = pendingBytes.prefix(splitIndex)
            let remainder = Data(pendingBytes.dropFirst(splitIndex))
            if let validPrefix = String(data: prefix, encoding: .utf8) {
                pendingBytes = remainder
                return validPrefix
            }
        }
        pendingBytes.removeAll(keepingCapacity: true)
        return ""
    }

    private static func incompleteTrailingUTF8Index(in data: Data) -> Int? {
        let count = data.count
        let maxLookback = min(3, count)
        for offset in 1...maxLookback {
            let idx = count - offset
            let byte = data[data.startIndex + idx]
            if (byte & 0xC0) == 0x80 {
                continue
            }
            let expectedLength: Int
            if (byte & 0xE0) == 0xC0, byte >= 0xC2 {
                expectedLength = 2
            } else if (byte & 0xF0) == 0xE0 {
                expectedLength = 3
            } else if (byte & 0xF8) == 0xF0, byte <= 0xF4 {
                expectedLength = 4
            } else {
                return nil
            }
            return offset < expectedLength ? idx : nil
        }
        return nil
    }

    private mutating func appendNormalized(_ text: String) {
        if !pendingCR && !text.utf8.contains(0x0D) {
            if bufferOffset == buffer.endIndex && !buffer.isEmpty {
                buffer.removeAll(keepingCapacity: true)
                bufferOffset = buffer.startIndex
            }
            buffer.append(text)
            return
        }

        if bufferOffset == buffer.endIndex && !buffer.isEmpty {
            buffer.removeAll(keepingCapacity: true)
            bufferOffset = buffer.startIndex
        }

        var normalized = String.UnicodeScalarView()
        let scalars = text.unicodeScalars
        var idx = scalars.startIndex
        if pendingCR {
            if idx < scalars.endIndex && scalars[idx] == "\n" {
                idx = scalars.index(after: idx)
            }
            pendingCR = false
        }
        while idx < scalars.endIndex {
            let scalar = scalars[idx]
            if scalar == "\r" {
                normalized.append("\n")
                let nextIdx = scalars.index(after: idx)
                if nextIdx == scalars.endIndex {
                    pendingCR = true
                    idx = nextIdx
                } else if scalars[nextIdx] == "\n" {
                    idx = scalars.index(after: nextIdx)
                } else {
                    idx = nextIdx
                }
            } else {
                normalized.append(scalar)
                idx = scalars.index(after: idx)
            }
        }
        buffer.append(String(normalized))
    }

    private mutating func drainCompleteLines() -> [BlazeSSEEvent] {
        var events: [BlazeSSEEvent] = []
        while let newlineIndex = buffer[bufferOffset...].firstIndex(of: "\n") {
            let line = String(buffer[bufferOffset..<newlineIndex])
            bufferOffset = buffer.index(after: newlineIndex)
            if let event = processLine(line) {
                events.append(event)
            }
        }
        if bufferOffset == buffer.endIndex {
            buffer.removeAll(keepingCapacity: true)
            bufferOffset = buffer.startIndex
        } else {
            let consumedBytes = buffer.utf8.distance(from: buffer.startIndex, to: bufferOffset)
            let totalBytes = buffer.utf8.count
            if consumedBytes >= 4096 && consumedBytes * 2 >= totalBytes {
                buffer.removeSubrange(..<bufferOffset)
                bufferOffset = buffer.startIndex
            }
        }
        return events
    }

    private mutating func processLine(_ line: String) -> BlazeSSEEvent? {
        if line.isEmpty {
            return flushEvent()
        }
        if line.hasPrefix(":") {
            return nil // Comment / keep-alive line
        }
        let field: String
        let value: String
        if let colonIndex = line.firstIndex(of: ":") {
            field = String(line[..<colonIndex])
            var rawValue = String(line[line.index(after: colonIndex)...])
            if rawValue.hasPrefix(" ") {
                rawValue.removeFirst()
            }
            value = rawValue
        } else {
            field = line
            value = ""
        }

        switch field {
        case "data":
            dataLines.append(value)
            accumulatedDataBytes += value.utf8.count
        case "event":
            currentEvent = value
        case "id":
            if !value.contains("\0") {
                currentID = value.isEmpty ? nil : value
            }
        case "retry":
            if !value.isEmpty,
               value.allSatisfy({ $0.isASCII && $0.isNumber }),
               let ms = Int(value) {
                currentRetryMs = ms
            }
        default:
            break
        }
        return nil
    }

    private mutating func flushEvent() -> BlazeSSEEvent? {
        // WHATWG HTML §9.2.6: If the data buffer is empty, abort dispatching and reset event type & retry
        // while preserving `Last-Event-ID`.
        guard !dataLines.isEmpty else {
            currentEvent = nil
            currentRetryMs = nil
            return nil
        }
        let payload = dataLines.joined(separator: "\n")
        let event = BlazeSSEEvent(
            id: currentID,
            event: currentEvent,
            data: payload,
            retryMs: currentRetryMs
        )
        currentEvent = nil
        dataLines.removeAll()
        accumulatedDataBytes = 0
        currentRetryMs = nil
        return event
    }
}

// MARK: - WebSockets

/// Message sent or received over a `BlazeWebSocketClient`.
public enum BlazeWebSocketMessage: Sendable, Equatable {
    case text(String)
    case data(Data)
}

/// Lifecycle state transitions observable on `BlazeWebSocketClient`.
public enum BlazeWebSocketState: Sendable, Equatable {
    case disconnected
    case connecting
    case connected(negotiatedProtocol: String?)
    case reconnecting(attempt: Int)
    case failed(BlazeError)
}

/// Segregated configuration protocol for `BlazeWebSocketClient` with optional capabilities OFF by default.
public protocol BlazeWebSocketConfiguring: BlazeAuthConfiguring, BlazeUserAgentConfiguring {
    var url: URL { get }
    var headers: BlazeHeaders { get }
    var subprotocols: [String] { get }
    var pingInterval: TimeInterval? { get }
    var autoReconnect: Bool { get }
    var maxReconnectAttempts: Int { get }
    var reconnectBaseDelay: TimeInterval { get }
    var waitForConnectivityBeforeReconnect: Bool { get }
    var connectivityWaitTimeout: TimeInterval { get }
    var allowsConstrainedNetworkAccess: Bool { get }
    var allowsUltraConstrainedNetworkAccess: Bool { get }
    var allowsExpensiveNetworkAccess: Bool { get }
    var allowsCellularAccess: Bool { get }
    var maximumMessageSize: Int { get }
    var maxBufferedOutboundMessages: Int { get }
    var executionPriority: BlazeExecutionPriority { get }
    var authenticationChallengeHandler: BlazeAuthenticationChallengeHandler? { get }
    var protocolClasses: [AnyClass]? { get }
}

public extension BlazeWebSocketConfiguring {
    var headers: BlazeHeaders { BlazeHeaders() }
    var subprotocols: [String] { [] }
    var pingInterval: TimeInterval? { nil }
    var autoReconnect: Bool { false }
    var maxReconnectAttempts: Int { 0 }
    var reconnectBaseDelay: TimeInterval { 1.0 }
    var waitForConnectivityBeforeReconnect: Bool { false }
    var connectivityWaitTimeout: TimeInterval { 15.0 }
    var allowsConstrainedNetworkAccess: Bool { true }
    var allowsUltraConstrainedNetworkAccess: Bool { true }
    var allowsExpensiveNetworkAccess: Bool { true }
    var allowsCellularAccess: Bool { true }
    var maximumMessageSize: Int { 16 * 1024 * 1024 }
    var maxBufferedOutboundMessages: Int { 0 }
    var executionPriority: BlazeExecutionPriority { .userInitiated }
    var authenticationChallengeHandler: BlazeAuthenticationChallengeHandler? { nil }
    var protocolClasses: [AnyClass]? { nil }
}

/// Concrete configuration for `BlazeWebSocketClient` conforming to `BlazeWebSocketConfiguring`.
/// Optional heartbeat pings, auto-reconnect, connectivity wait, outbound buffering, and global User-Agent default to OFF.
public struct BlazeWebSocketConfiguration: BlazeWebSocketConfiguring, Sendable {
    public var url: URL
    public var headers: BlazeHeaders
    public var subprotocols: [String]
    public var pingInterval: TimeInterval?
    public var autoReconnect: Bool
    public var maxReconnectAttempts: Int
    public var reconnectBaseDelay: TimeInterval
    public var waitForConnectivityBeforeReconnect: Bool
    public var connectivityWaitTimeout: TimeInterval
    public var allowsConstrainedNetworkAccess: Bool
    public var allowsUltraConstrainedNetworkAccess: Bool
    public var allowsExpensiveNetworkAccess: Bool
    public var allowsCellularAccess: Bool
    public var maximumMessageSize: Int
    public var maxBufferedOutboundMessages: Int
    public var executionPriority: BlazeExecutionPriority
    public var enableGlobalUserAgent: Bool
    public var userAgentConfigurationSetting: BlazeUserAgentConfiguration
    public var requestAdapters: [any BlazeRequestAdapter]
    public var authRefreshHandler: (any BlazeAuthRefreshHandler)?
    public var sharedAuthCoordinator: BlazeAuthRefreshCoordinator?
    public var authenticationChallengeHandler: BlazeAuthenticationChallengeHandler?
    public var protocolClasses: [AnyClass]?

    public var userAgentConfiguration: BlazeUserAgentConfiguration? {
        enableGlobalUserAgent ? userAgentConfigurationSetting : nil
    }

    public init(
        url: URL,
        headers: BlazeHeaders = BlazeHeaders(),
        subprotocols: [String] = [],
        pingInterval: TimeInterval? = nil,
        autoReconnect: Bool = false,
        maxReconnectAttempts: Int = 0,
        reconnectBaseDelay: TimeInterval = 1.0,
        waitForConnectivityBeforeReconnect: Bool = false,
        connectivityWaitTimeout: TimeInterval = 15.0,
        allowsConstrainedNetworkAccess: Bool = true,
        allowsUltraConstrainedNetworkAccess: Bool = true,
        allowsExpensiveNetworkAccess: Bool = true,
        allowsCellularAccess: Bool = true,
        maximumMessageSize: Int = 16 * 1024 * 1024,
        maxBufferedOutboundMessages: Int = 0,
        executionPriority: BlazeExecutionPriority = .userInitiated,
        enableGlobalUserAgent: Bool = false,
        userAgentConfiguration: BlazeUserAgentConfiguration = .default,
        requestAdapters: [any BlazeRequestAdapter] = [],
        authRefreshHandler: (any BlazeAuthRefreshHandler)? = nil,
        sharedAuthCoordinator: BlazeAuthRefreshCoordinator? = nil,
        authenticationChallengeHandler: BlazeAuthenticationChallengeHandler? = nil,
        protocolClasses: [AnyClass]? = nil
    ) {
        self.url = url
        self.headers = headers
        self.subprotocols = subprotocols
        self.pingInterval = pingInterval
        self.autoReconnect = autoReconnect
        self.maxReconnectAttempts = max(0, maxReconnectAttempts)
        self.reconnectBaseDelay = max(0.05, reconnectBaseDelay)
        self.waitForConnectivityBeforeReconnect = waitForConnectivityBeforeReconnect
        self.connectivityWaitTimeout = max(0.2, connectivityWaitTimeout)
        self.allowsConstrainedNetworkAccess = allowsConstrainedNetworkAccess
        self.allowsUltraConstrainedNetworkAccess = allowsUltraConstrainedNetworkAccess
        self.allowsExpensiveNetworkAccess = allowsExpensiveNetworkAccess
        self.allowsCellularAccess = allowsCellularAccess
        self.maximumMessageSize = max(1024, maximumMessageSize)
        self.maxBufferedOutboundMessages = max(0, maxBufferedOutboundMessages)
        self.executionPriority = executionPriority
        self.enableGlobalUserAgent = enableGlobalUserAgent
        self.userAgentConfigurationSetting = userAgentConfiguration
        self.requestAdapters = requestAdapters
        self.authRefreshHandler = authRefreshHandler
        self.sharedAuthCoordinator = sharedAuthCoordinator
        self.authenticationChallengeHandler = authenticationChallengeHandler
        self.protocolClasses = protocolClasses
    }
}

private final class BlazeWebSocketSessionDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    var onOpen: (@Sendable (Int, String?) -> Void)?
    var onClose: (@Sendable (Int, URLSessionWebSocketTask.CloseCode, Data?) -> Void)?
    var onComplete: (@Sendable (Int, (any Error)?) -> Void)?
    var authenticationChallengeHandler: BlazeAuthenticationChallengeHandler?
    private let challengeQueue = DispatchQueue(
        label: "com.blaze.websocket.challenge",
        qos: .userInitiated,
        attributes: .concurrent
    )

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        onOpen?(webSocketTask.taskIdentifier, `protocol`)
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        onClose?(webSocketTask.taskIdentifier, closeCode, reason)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        onComplete?(task.taskIdentifier, error)
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handleChallenge(challenge, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handleChallenge(challenge, completionHandler: completionHandler)
    }

    private func handleChallenge(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard let authenticationChallengeHandler else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        challengeQueue.async {
            let (disposition, credential) = authenticationChallengeHandler(challenge)
            completionHandler(disposition, credential)
        }
    }
}

/// Lock-protected single-shot gate ensuring `URLSessionWebSocketTask.sendPing` continuations
/// always resume exactly once even when cancelled or when Foundation drops the pong callback.
internal final class BlazePingContinuationBox: @unchecked Sendable {
    private let lock = BlazeLock<(resumed: Bool, continuation: CheckedContinuation<Bool, Never>?)>((false, nil))

    func attach(_ continuation: CheckedContinuation<Bool, Never>) -> Bool {
        lock.withLock { state in
            if state.resumed { return false }
            state.continuation = continuation
            return true
        }
    }

    func resume(didFail: Bool) {
        let cont = lock.withLock { state -> CheckedContinuation<Bool, Never>? in
            if state.resumed { return nil }
            state.resumed = true
            let pending = state.continuation
            state.continuation = nil
            return pending
        }
        cont?.resume(returning: didFail)
    }
}

/// Structured-concurrency WebSocket client built on `URLSessionWebSocketTask` with optional heartbeat pings,
/// serialized FIFO outbound message delivery, negotiated subprotocol/state tracking, per-reconnect
/// `BlazeRequestAdapter` middleware, optional auth refresh, optional outbound buffering, and connectivity-aware reconnect backoff.
public actor BlazeWebSocketClient {
    public let configuration: any BlazeWebSocketConfiguring
    private let userAgentProvider: BlazeUserAgentProvider?
    private let session: URLSession
    private let sessionDelegate: BlazeWebSocketSessionDelegate
    private let authCoordinator: BlazeAuthRefreshCoordinator
    private let monitorListenerIDLock = BlazeLock<UUID?>(nil)
    private let delegateEventChain = BlazeLock<Task<Void, Never>?>(nil)
    private var lastObservedSatisfied: Bool?
    private var webSocketTask: URLSessionWebSocketTask?
    private var openTaskIdentifier: Int?
    private var hasOpenedCurrentTask = false
    private var connectTask: Task<Void, Never>?
    private var receiveLoopTask: Task<Void, Never>?
    private var pingLoopTask: Task<Void, Never>?
    private var reconnectSleepTask: Task<Void, Never>?
    private var isManuallyDisconnected = false
    private var subscribers: [UUID: AsyncThrowingStream<BlazeWebSocketMessage, Error>.Continuation] = [:]
    private var stateSubscribers: [UUID: AsyncStream<BlazeWebSocketState>.Continuation] = [:]
    private var currentState: BlazeWebSocketState = .disconnected
    private var outboundBuffer: [BlazeWebSocketMessage] = []
    private var isSendingOutbound = false
    private var outboundWaiters: [CoalescedWaiter<Void>] = []
    private var lastCloseCode: URLSessionWebSocketTask.CloseCode?

    public var connectionState: BlazeWebSocketState {
        currentState
    }

    public var closeCode: URLSessionWebSocketTask.CloseCode? {
        lastCloseCode
    }

    public init(
        configuration: any BlazeWebSocketConfiguring,
        userAgentProvider: BlazeUserAgentProvider? = nil,
        startNetworkMonitor: Bool = false
    ) {
        self.configuration = configuration
        self.authCoordinator = configuration.sharedAuthCoordinator ?? BlazeAuthRefreshCoordinator()
        if let userAgentProvider {
            self.userAgentProvider = userAgentProvider
        } else if let uaConfig = configuration.userAgentConfiguration {
            self.userAgentProvider = BlazeUserAgentProvider(
                configuration: uaConfig,
                startMonitoring: startNetworkMonitor
            )
        } else {
            self.userAgentProvider = nil
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.allowsConstrainedNetworkAccess = configuration.allowsConstrainedNetworkAccess
        if #available(iOS 26.1, *) {
            sessionConfig.allowsUltraConstrainedNetworkAccess = configuration.allowsUltraConstrainedNetworkAccess
        }
        sessionConfig.allowsExpensiveNetworkAccess = configuration.allowsExpensiveNetworkAccess
        sessionConfig.allowsCellularAccess = configuration.allowsCellularAccess
        sessionConfig.httpAdditionalHeaders = nil
        if let protocolClasses = configuration.protocolClasses {
            sessionConfig.protocolClasses = protocolClasses
        }
        let delegate = BlazeWebSocketSessionDelegate()
        delegate.authenticationChallengeHandler = configuration.authenticationChallengeHandler
        self.sessionDelegate = delegate
        let delegateQueue = OperationQueue()
        delegateQueue.name = "com.blaze.websocket.urlsession"
        delegateQueue.qualityOfService = .utility
        delegateQueue.maxConcurrentOperationCount = 1
        self.session = URLSession(configuration: sessionConfig, delegate: delegate, delegateQueue: delegateQueue)

        let eventChain = self.delegateEventChain
        delegate.onOpen = { [weak self] taskID, negotiatedProtocol in
            eventChain.withLock { previous in
                let prev = previous
                let next = Task { [weak self] in
                    _ = await prev?.value
                    await self?.handleDelegateOpen(taskID: taskID, negotiatedProtocol: negotiatedProtocol)
                }
                previous = next
            }
        }
        delegate.onClose = { [weak self] taskID, code, _ in
            eventChain.withLock { previous in
                let prev = previous
                let next = Task { [weak self] in
                    _ = await prev?.value
                    await self?.handleDelegateClose(taskID: taskID, closeCode: code)
                }
                previous = next
            }
        }

        if startNetworkMonitor {
            let listenerID = BlazeSharedPathMonitor.shared.addListener(deliverCurrent: true) { [weak self] status in
                let isSatisfied = status.isConnected
                Task { [weak self] in
                    await self?.handleNetworkTransition(isSatisfied: isSatisfied)
                }
            }
            monitorListenerIDLock.setValue(listenerID)
        }
    }

    deinit {
        if let monitorListenerID = monitorListenerIDLock.value {
            BlazeSharedPathMonitor.shared.removeListener(id: monitorListenerID)
        }
        delegateEventChain.value?.cancel()
        reconnectSleepTask?.cancel()
        connectTask?.cancel()
        receiveLoopTask?.cancel()
        pingLoopTask?.cancel()
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }

    /// Connects (or ensures active connection) and starts receiving messages + optional heartbeat pings.
    public func connect() async {
        isManuallyDisconnected = false
        if webSocketTask != nil { return }
        if let existing = connectTask {
            await existing.value
            return
        }
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.startSocketTask(attempt: 0)
        }
        connectTask = task
        await task.value
        if connectTask == task {
            connectTask = nil
        }
    }

    /// Cleanly closes the WebSocket connection without auto-reconnecting.
    public func disconnect(
        code: URLSessionWebSocketTask.CloseCode = .normalClosure,
        reason: Data? = nil
    ) {
        isManuallyDisconnected = true
        reconnectSleepTask?.cancel()
        reconnectSleepTask = nil
        connectTask?.cancel()
        connectTask = nil
        receiveLoopTask?.cancel()
        receiveLoopTask = nil
        pingLoopTask?.cancel()
        pingLoopTask = nil
        webSocketTask?.cancel(with: code, reason: reason)
        webSocketTask = nil
        openTaskIdentifier = nil
        hasOpenedCurrentTask = false
        outboundBuffer.removeAll()

        let pendingWaiters = outboundWaiters
        outboundWaiters.removeAll()
        for waiter in pendingWaiters {
            _ = waiter.resume(with: .failure(BlazeError.cancelled))
        }

        updateState(.disconnected)

        let active = subscribers
        subscribers.removeAll()
        for continuation in active.values {
            continuation.finish()
        }
    }

    /// Sends a UTF-8 text message (or buffers if `maxBufferedOutboundMessages > 0` while connecting/reconnecting).
    public func send(text: String) async throws {
        try await sendMessage(.text(text))
    }

    /// Sends a binary message (or buffers if `maxBufferedOutboundMessages > 0` while connecting/reconnecting).
    public func send(data: Data) async throws {
        try await sendMessage(.data(data))
    }

    internal func acquireSendTurn() async throws {
        while isSendingOutbound {
            try Task.checkCancellation()
            let waiter = CoalescedWaiter<Void>()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    waiter.attachOrCancel(continuation) {
                        outboundWaiters.append(waiter)
                    }
                }
            } onCancel: {
                waiter.resume(with: .failure(CancellationError()))
                Task { await self.removeOutboundWaiter(id: waiter.id) }
            }
        }
        isSendingOutbound = true
    }

    internal func releaseSendTurn() {
        isSendingOutbound = false
        while !outboundWaiters.isEmpty {
            let next = outboundWaiters.removeFirst()
            if next.resume(with: .success(())) {
                return
            }
        }
    }

    private func removeOutboundWaiter(id: UUID) {
        outboundWaiters.removeAll { $0.id == id }
    }

    private func sendMessage(_ message: BlazeWebSocketMessage) async throws {
        do {
            try await acquireSendTurn()
        } catch {
            throw BlazeError.classify(error)
        }
        defer { releaseSendTurn() }

        let isSocketOpen = (openTaskIdentifier == webSocketTask?.taskIdentifier)
        let isReadyForDirectSend = (isSocketOpen && outboundBuffer.isEmpty)
            || (configuration.maxBufferedOutboundMessages == 0 && outboundBuffer.isEmpty)
        guard let task = webSocketTask, isReadyForDirectSend else {
            if configuration.maxBufferedOutboundMessages > 0,
               !isManuallyDisconnected,
               outboundBuffer.count < configuration.maxBufferedOutboundMessages {
                outboundBuffer.append(message)
                return
            }
            throw BlazeError.networkFailure(URLError(.notConnectedToInternet))
        }
        switch message {
        case .text(let text):
            try await task.send(.string(text))
        case .data(let data):
            try await task.send(.data(data))
        }
    }

    /// Encodes and sends a JSON `Encodable` payload as a WebSocket text frame.
    public func sendJSON<T: Encodable>(_ payload: T, encoder: JSONEncoder = JSONEncoder()) async throws {
        let data = try encoder.encode(payload)
        try await send(text: String(decoding: data, as: UTF8.self))
    }

    /// Subscribes to inbound `BlazeWebSocketMessage` frames with a bounded backpressure policy.
    public func messages(
        bufferingPolicy: AsyncThrowingStream<BlazeWebSocketMessage, Error>.Continuation.BufferingPolicy = .bufferingNewest(256)
    ) -> AsyncThrowingStream<BlazeWebSocketMessage, Error> {
        let id = UUID()
        return AsyncThrowingStream(bufferingPolicy: bufferingPolicy) { continuation in
            self.subscribers[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { [weak self] in
                    await self?.removeSubscriber(id: id)
                }
            }
        }
    }

    /// Subscribes to WebSocket connection lifecycle state transitions.
    public func stateUpdates() -> AsyncStream<BlazeWebSocketState> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(16)) { continuation in
            continuation.yield(self.currentState)
            self.stateSubscribers[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { [weak self] in
                    await self?.removeStateSubscriber(id: id)
                }
            }
        }
    }

    internal func handleDelegateOpen(taskID: Int, negotiatedProtocol: String?) async {
        do {
            try await acquireSendTurn()
        } catch {
            return
        }
        defer { releaseSendTurn() }
        guard webSocketTask?.taskIdentifier == taskID, !isManuallyDisconnected else { return }
        openTaskIdentifier = taskID
        hasOpenedCurrentTask = true
        updateState(.connected(negotiatedProtocol: negotiatedProtocol))
        await flushOutboundBufferLocked(forTaskIdentifier: taskID)
    }

    internal func handleDelegateClose(taskID: Int, closeCode: URLSessionWebSocketTask.CloseCode) {
        if webSocketTask?.taskIdentifier == taskID {
            if openTaskIdentifier == taskID {
                openTaskIdentifier = nil
            }
            lastCloseCode = closeCode
        }
    }

    internal func handleDelegateComplete(taskID: Int, error: (any Error)?) {
        guard webSocketTask?.taskIdentifier == taskID else { return }
        if openTaskIdentifier == taskID {
            openTaskIdentifier = nil
        }
        if let error, !isManuallyDisconnected, !configuration.autoReconnect {
            handleTerminalFailure(BlazeError.classify(error))
        }
    }

    private func consumeOpenedFlag() -> Bool {
        let wasOpened = hasOpenedCurrentTask
        hasOpenedCurrentTask = false
        return wasOpened
    }

    private func handleNetworkTransition(isSatisfied: Bool) {
        let previous = lastObservedSatisfied
        lastObservedSatisfied = isSatisfied
        guard previous == false, isSatisfied else { return }
        guard configuration.autoReconnect, !isManuallyDisconnected else { return }
        if case .reconnecting = currentState {
            reconnectSleepTask?.cancel()
        } else if case .failed = currentState {
            Task { [weak self] in
                await self?.connect()
            }
        }
    }

    internal func flushOutboundBuffer(forTaskIdentifier taskID: Int) async {
        do {
            try await acquireSendTurn()
        } catch {
            return
        }
        defer { releaseSendTurn() }
        await flushOutboundBufferLocked(forTaskIdentifier: taskID)
    }

    private func flushOutboundBufferLocked(forTaskIdentifier taskID: Int) async {
        guard !outboundBuffer.isEmpty,
              let task = webSocketTask,
              task.taskIdentifier == taskID else {
            return
        }
        let pending = outboundBuffer
        outboundBuffer.removeAll()
        for (index, message) in pending.enumerated() {
            if isManuallyDisconnected || webSocketTask !== task {
                if !isManuallyDisconnected {
                    outboundBuffer.insert(contentsOf: pending[index...], at: 0)
                }
                break
            }
            do {
                switch message {
                case .text(let text):
                    try await task.send(.string(text))
                case .data(let data):
                    try await task.send(.data(data))
                }
            } catch {
                if !isManuallyDisconnected {
                    outboundBuffer.insert(contentsOf: pending[index...], at: 0)
                }
                break
            }
        }
    }

    private func updateState(_ next: BlazeWebSocketState) {
        guard currentState != next else { return }
        currentState = next
        for continuation in stateSubscribers.values {
            continuation.yield(next)
        }
    }

    private func buildAdaptedRequest(attempt: Int) async throws -> URLRequest {
        var request = URLRequest(url: configuration.url)
        var headers = configuration.headers
        if let userAgentProvider, headers["User-Agent"] == nil {
            headers.set("User-Agent", value: userAgentProvider.userAgentString())
        }
        if !configuration.subprotocols.isEmpty, headers["Sec-WebSocket-Protocol"] == nil {
            headers.set("Sec-WebSocket-Protocol", value: configuration.subprotocols.joined(separator: ", "))
        }
        headers.apply(to: &request)

        let context = BlazeAdapterContext(requestID: UUID(), method: .get, attempt: attempt)
        for adapter in configuration.requestAdapters {
            request = try await adapter.adapt(request, context: context)
        }
        return request
    }

    private func startSocketTask(attempt: Int) async {
        updateState(.connecting)
        do {
            let request = try await buildAdaptedRequest(attempt: attempt)
            try Task.checkCancellation()
            if isManuallyDisconnected { return }
            let task = session.webSocketTask(with: request)
            task.maximumMessageSize = configuration.maximumMessageSize
            task.priority = configuration.executionPriority.urlSessionTaskPriority
            hasOpenedCurrentTask = false
            webSocketTask = task
            task.resume()

            startPingLoop(for: task)
            startReceiveLoop(for: task)
        } catch {
            let classified = BlazeError.classify(error)
            handleTerminalFailure(classified)
        }
    }

    private func startPingLoop(for task: URLSessionWebSocketTask) {
        pingLoopTask?.cancel()
        guard let pingInterval = configuration.pingInterval, pingInterval > 0 else {
            pingLoopTask = nil
            return
        }
        let priority = configuration.executionPriority.taskPriority
        pingLoopTask = Task(priority: priority) { [weak task] in
            while !Task.isCancelled, let activeTask = task, activeTask.state == .running {
                try? await Task.sleep(for: .seconds(pingInterval))
                if Task.isCancelled || activeTask.state != .running { break }

                let failed = await Self.sendPingSafely(activeTask, timeout: max(pingInterval * 2.0, 1.0))
                if failed {
                    activeTask.cancel(with: .goingAway, reason: nil)
                    break
                }
            }
        }
    }

    internal static func sendPingSafely(
        _ task: URLSessionWebSocketTask,
        timeout: TimeInterval
    ) async -> Bool {
        let box = BlazePingContinuationBox()
        let timeoutTask = Task {
            try? await Task.sleep(for: .seconds(timeout))
            box.resume(didFail: true)
        }
        defer { timeoutTask.cancel() }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if !box.attach(continuation) {
                    continuation.resume(returning: true)
                    return
                }
                task.sendPing { error in
                    box.resume(didFail: error != nil)
                }
            }
        } onCancel: {
            box.resume(didFail: true)
        }
    }

    private func startReceiveLoop(for task: URLSessionWebSocketTask) {
        receiveLoopTask?.cancel()
        let priority = configuration.executionPriority.taskPriority
        receiveLoopTask = Task(priority: priority) { [weak self] in
            var reconnectAttempt = 0
            var currentTask = task

            while !Task.isCancelled {
                let seenAuthGeneration: UInt64
                if let client = self {
                    seenAuthGeneration = await client.authCoordinator.currentGeneration
                    if await client.consumeOpenedFlag() {
                        reconnectAttempt = 0
                    }
                } else {
                    break
                }

                do {
                    // Never hold a strong `client` reference across the suspended `receive()` call
                    // so `BlazeWebSocketClient` can deallocate and trigger `deinit` cleanly.
                    let message = try await currentTask.receive()
                    reconnectAttempt = 0
                    guard let client = self else { break }
                    if case .string(let text) = message {
                        await client.yieldMessage(.text(text))
                    } else if case .data(let data) = message {
                        await client.yieldMessage(.data(data))
                    }
                } catch {
                    guard let client = self else { break }
                    if await client.consumeOpenedFlag() {
                        reconnectAttempt = 0
                    }
                    if await client.isManuallyDisconnected || Task.isCancelled {
                        break
                    }
                    let classified = BlazeError.classify(error)
                    let httpResponse = currentTask.response as? HTTPURLResponse
                    let httpStatus = httpResponse?.statusCode
                    let httpHeaders = httpResponse.map { BlazeHeaderExtractor.extract(from: $0) } ?? BlazeHeaders()

                    var reconnectedTask: URLSessionWebSocketTask?
                    while let loopClient = self,
                          await loopClient.shouldAttemptReconnect(afterAttempt: reconnectAttempt),
                          !(await loopClient.isManuallyDisconnected),
                          !Task.isCancelled {
                        reconnectAttempt += 1
                        await loopClient.updateState(.reconnecting(attempt: reconnectAttempt))

                        if let nextTask = await loopClient.performReconnectStep(
                            attempt: reconnectAttempt,
                            classifiedError: classified,
                            httpStatus: httpStatus,
                            httpHeaders: httpHeaders,
                            seenAuthGeneration: seenAuthGeneration
                        ) {
                            reconnectedTask = nextTask
                            break
                        }
                    }

                    if let reconnectedTask {
                        currentTask = reconnectedTask
                    } else {
                        if let terminalClient = self,
                           !(await terminalClient.isManuallyDisconnected) && !Task.isCancelled {
                            await terminalClient.handleTerminalFailure(classified)
                        }
                        break
                    }
                }
            }
        }
    }

    private func shouldAttemptReconnect(afterAttempt reconnectAttempt: Int) -> Bool {
        configuration.autoReconnect && reconnectAttempt < configuration.maxReconnectAttempts
    }

    private func handleTerminalFailure(_ error: BlazeError) {
        if case .failed = currentState {
            return
        }
        reconnectSleepTask?.cancel()
        reconnectSleepTask = nil
        pingLoopTask?.cancel()
        pingLoopTask = nil
        receiveLoopTask = nil
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        openTaskIdentifier = nil
        hasOpenedCurrentTask = false
        updateState(.failed(error))
        failSubscribers(with: error)
    }

    internal func performReconnectStep(
        attempt: Int,
        classifiedError: BlazeError,
        httpStatus: Int?,
        httpHeaders: BlazeHeaders = BlazeHeaders(),
        seenAuthGeneration: UInt64
    ) async -> URLSessionWebSocketTask? {
        if case .networkFailure(let urlError) = classifiedError,
           urlError.code == .notConnectedToInternet,
           configuration.waitForConnectivityBeforeReconnect {
            let waitTask = Task<Void, Never> { [timeout = configuration.connectivityWaitTimeout] in
                _ = try? await BlazeConnectivityWaiter.waitUntilReachable(timeout: timeout)
            }
            reconnectSleepTask = waitTask
            await waitTask.value
            reconnectSleepTask = nil
        } else {
            if let authHandler = configuration.authRefreshHandler,
               let httpStatus,
               authHandler.shouldAttemptRefresh(statusCode: httpStatus, headers: httpHeaders, attempt: attempt - 1) {
                try? await authCoordinator.refreshIfNeeded(
                    using: authHandler,
                    seenGeneration: seenAuthGeneration
                )
            }
            let baseDelay = min(60.0, configuration.reconnectBaseDelay * pow(2.0, Double(attempt - 1)))
            let jitteredDelay = baseDelay * Double.random(in: 0.85...1.15)
            let sleepTask = Task<Void, Never> {
                _ = try? await Task.sleep(for: .seconds(jitteredDelay))
            }
            reconnectSleepTask = sleepTask
            await sleepTask.value
            reconnectSleepTask = nil
        }

        if isManuallyDisconnected || Task.isCancelled {
            return nil
        }
        return try? await rebuildTask(attempt: attempt)
    }

    private func rebuildTask(attempt: Int) async throws -> URLSessionWebSocketTask {
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        openTaskIdentifier = nil
        hasOpenedCurrentTask = false
        pingLoopTask?.cancel()

        let request = try await buildAdaptedRequest(attempt: attempt)
        try Task.checkCancellation()
        if isManuallyDisconnected {
            throw BlazeError.cancelled
        }
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = configuration.maximumMessageSize
        task.priority = configuration.executionPriority.urlSessionTaskPriority
        webSocketTask = task
        task.resume()
        startPingLoop(for: task)
        return task
    }

    private func yieldMessage(_ message: BlazeWebSocketMessage) {
        for continuation in subscribers.values {
            continuation.yield(message)
        }
    }

    private func failSubscribers(with error: Error) {
        let active = subscribers
        subscribers.removeAll()
        for continuation in active.values {
            continuation.finish(throwing: error)
        }
    }

    private func removeSubscriber(id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    private func removeStateSubscriber(id: UUID) {
        stateSubscribers.removeValue(forKey: id)
    }
}
