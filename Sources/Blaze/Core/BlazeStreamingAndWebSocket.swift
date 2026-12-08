import Foundation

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

/// Incremental parser converting UTF-8 byte chunks or lines into `BlazeSSEEvent` records.
internal struct BlazeSSEParser: Sendable {
    private var buffer = ""
    private var currentID: String?
    private var currentEvent: String?
    private var dataLines: [String] = []
    private var currentRetryMs: Int?

    mutating func feed(_ chunk: Data) -> [BlazeSSEEvent] {
        guard let text = String(data: chunk, encoding: .utf8), !text.isEmpty else {
            return []
        }
        buffer += text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")

        var events: [BlazeSSEEvent] = []
        while let newlineIndex = buffer.firstIndex(of: "\n") {
            let line = String(buffer[..<newlineIndex])
            buffer.removeSubrange(...newlineIndex)
            if let event = processLine(line) {
                events.append(event)
            }
        }
        return events
    }

    mutating func finish() -> [BlazeSSEEvent] {
        var events: [BlazeSSEEvent] = []
        if !buffer.isEmpty {
            let tail = buffer
            buffer.removeAll()
            _ = processLine(tail)
        }
        if let finalEvent = flushEvent() {
            events.append(finalEvent)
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
        case "event":
            currentEvent = value
        case "id":
            if !value.contains("\0") {
                currentID = value
            }
        case "retry":
            if let ms = Int(value) {
                currentRetryMs = ms
            }
        default:
            break
        }
        return nil
    }

    private mutating func flushEvent() -> BlazeSSEEvent? {
        guard !dataLines.isEmpty || currentEvent != nil || currentID != nil else {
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
    var maximumMessageSize: Int { get }
    var executionPriority: BlazeExecutionPriority { get }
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
    var maximumMessageSize: Int { 16 * 1024 * 1024 }
    var executionPriority: BlazeExecutionPriority { .userInitiated }
    var protocolClasses: [AnyClass]? { nil }
}

/// Concrete configuration for `BlazeWebSocketClient` conforming to `BlazeWebSocketConfiguring`.
/// Optional heartbeat pings, auto-reconnect, connectivity wait, and global User-Agent default to OFF.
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
    public var maximumMessageSize: Int
    public var executionPriority: BlazeExecutionPriority
    public var enableGlobalUserAgent: Bool
    public var userAgentConfigurationSetting: BlazeUserAgentConfiguration
    public var requestAdapters: [any BlazeRequestAdapter]
    public var authRefreshHandler: (any BlazeAuthRefreshHandler)?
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
        maximumMessageSize: Int = 16 * 1024 * 1024,
        executionPriority: BlazeExecutionPriority = .userInitiated,
        enableGlobalUserAgent: Bool = false,
        userAgentConfiguration: BlazeUserAgentConfiguration = .default,
        requestAdapters: [any BlazeRequestAdapter] = [],
        authRefreshHandler: (any BlazeAuthRefreshHandler)? = nil,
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
        self.maximumMessageSize = max(1024, maximumMessageSize)
        self.executionPriority = executionPriority
        self.enableGlobalUserAgent = enableGlobalUserAgent
        self.userAgentConfigurationSetting = userAgentConfiguration
        self.requestAdapters = requestAdapters
        self.authRefreshHandler = authRefreshHandler
        self.protocolClasses = protocolClasses
    }
}

/// Structured-concurrency WebSocket client built on `URLSessionWebSocketTask` with optional heartbeat pings,
/// per-reconnect `BlazeRequestAdapter` middleware, optional auth refresh, and connectivity-aware reconnect backoff.
public actor BlazeWebSocketClient {
    public let configuration: any BlazeWebSocketConfiguring
    private let userAgentProvider: BlazeUserAgentProvider?
    private let session: URLSession
    private let authCoordinator = BlazeAuthRefreshCoordinator()
    private var webSocketTask: URLSessionWebSocketTask?
    private var connectTask: Task<Void, Never>?
    private var receiveLoopTask: Task<Void, Never>?
    private var pingLoopTask: Task<Void, Never>?
    private var isManuallyDisconnected = false
    private var subscribers: [UUID: AsyncThrowingStream<BlazeWebSocketMessage, Error>.Continuation] = [:]

    public init(
        configuration: any BlazeWebSocketConfiguring,
        userAgentProvider: BlazeUserAgentProvider? = nil,
        startNetworkMonitor: Bool = false
    ) {
        self.configuration = configuration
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
        sessionConfig.httpAdditionalHeaders = nil
        if let protocolClasses = configuration.protocolClasses {
            sessionConfig.protocolClasses = protocolClasses
        }
        let delegateQueue = OperationQueue()
        delegateQueue.name = "com.blaze.websocket.urlsession"
        delegateQueue.qualityOfService = .utility
        delegateQueue.maxConcurrentOperationCount = 2
        self.session = URLSession(configuration: sessionConfig, delegate: nil, delegateQueue: delegateQueue)
    }

    deinit {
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
        connectTask?.cancel()
        connectTask = nil
        receiveLoopTask?.cancel()
        receiveLoopTask = nil
        pingLoopTask?.cancel()
        pingLoopTask = nil
        webSocketTask?.cancel(with: code, reason: reason)
        webSocketTask = nil

        let active = subscribers
        subscribers.removeAll()
        for continuation in active.values {
            continuation.finish()
        }
    }

    /// Sends a UTF-8 text message.
    public func send(text: String) async throws {
        guard let task = webSocketTask else {
            throw BlazeError.networkFailure(URLError(.notConnectedToInternet))
        }
        try await task.send(.string(text))
    }

    /// Sends a binary message.
    public func send(data: Data) async throws {
        guard let task = webSocketTask else {
            throw BlazeError.networkFailure(URLError(.notConnectedToInternet))
        }
        try await task.send(.data(data))
    }

    /// Encodes and sends a JSON `Encodable` payload as a WebSocket text frame.
    public func sendJSON<T: Encodable>(_ payload: T, encoder: JSONEncoder = JSONEncoder()) async throws {
        let data = try encoder.encode(payload)
        try await send(text: String(decoding: data, as: UTF8.self))
    }

    /// Subscribes to inbound `BlazeWebSocketMessage` frames.
    public func messages() -> AsyncThrowingStream<BlazeWebSocketMessage, Error> {
        let id = UUID()
        return AsyncThrowingStream { continuation in
            self.subscribers[id] = continuation
            continuation.onTermination = { _ in
                Task { await self.removeSubscriber(id: id) }
            }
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
        do {
            let request = try await buildAdaptedRequest(attempt: attempt)
            if isManuallyDisconnected { return }
            let task = session.webSocketTask(with: request)
            task.maximumMessageSize = configuration.maximumMessageSize
            task.priority = configuration.executionPriority.urlSessionTaskPriority
            webSocketTask = task
            task.resume()

            startPingLoop(for: task)
            startReceiveLoop(for: task)
        } catch {
            failSubscribers(with: BlazeError.classify(error))
        }
    }

    private func startPingLoop(for task: URLSessionWebSocketTask) {
        pingLoopTask?.cancel()
        guard let pingInterval = configuration.pingInterval, pingInterval > 0 else {
            pingLoopTask = nil
            return
        }
        let priority = configuration.executionPriority.taskPriority
        pingLoopTask = Task(priority: priority) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(pingInterval))
                if Task.isCancelled { break }
                let failed: Bool = await withCheckedContinuation { continuation in
                    task.sendPing { error in
                        continuation.resume(returning: error != nil)
                    }
                }
                if failed { break }
            }
            _ = self
        }
    }

    private func startReceiveLoop(for task: URLSessionWebSocketTask) {
        receiveLoopTask?.cancel()
        let priority = configuration.executionPriority.taskPriority
        receiveLoopTask = Task(priority: priority) {
            var reconnectAttempt = 0
            var currentTask = task

            while !Task.isCancelled {
                do {
                    let message = try await currentTask.receive()
                    reconnectAttempt = 0
                    let wrapped: BlazeWebSocketMessage
                    switch message {
                    case .string(let text):
                        wrapped = .text(text)
                    case .data(let data):
                        wrapped = .data(data)
                    @unknown default:
                        continue
                    }
                    yieldMessage(wrapped)
                } catch {
                    if isManuallyDisconnected || Task.isCancelled {
                        break
                    }
                    guard configuration.autoReconnect,
                          reconnectAttempt < configuration.maxReconnectAttempts else {
                        failSubscribers(with: BlazeError.classify(error))
                        break
                    }

                    let classified = BlazeError.classify(error)
                    if case .networkFailure(let urlError) = classified,
                       urlError.code == .notConnectedToInternet,
                       configuration.waitForConnectivityBeforeReconnect {
                        try? await BlazeConnectivityWaiter.waitUntilReachable(
                            timeout: configuration.connectivityWaitTimeout
                        )
                    } else {
                        if let authHandler = configuration.authRefreshHandler {
                            try? await authCoordinator.refreshIfNeeded(using: authHandler)
                        }
                        let delay = configuration.reconnectBaseDelay * pow(2.0, Double(reconnectAttempt))
                        try? await Task.sleep(for: .seconds(delay))
                    }

                    reconnectAttempt += 1
                    if isManuallyDisconnected || Task.isCancelled {
                        break
                    }
                    if let nextTask = try? await rebuildTask(attempt: reconnectAttempt) {
                        currentTask = nextTask
                    } else {
                        failSubscribers(with: classified)
                        break
                    }
                }
            }
        }
    }

    private func rebuildTask(attempt: Int) async throws -> URLSessionWebSocketTask {
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        pingLoopTask?.cancel()

        let request = try await buildAdaptedRequest(attempt: attempt)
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
}
