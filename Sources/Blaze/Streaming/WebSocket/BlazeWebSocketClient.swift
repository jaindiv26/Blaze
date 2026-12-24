import Foundation

/// Structured-concurrency WebSocket client built on `URLSessionWebSocketTask` with optional heartbeat pings,
/// serialized FIFO outbound message delivery, negotiated subprotocol/state tracking, per-reconnect
/// `BlazeRequestAdapter` middleware, optional proactive/reactive auth refresh, optional outbound buffering,
/// and connectivity-aware reconnect backoff.
public actor BlazeWebSocketClient {
    public let configuration: any BlazeWebSocketConfiguring
    internal let userAgentProvider: BlazeUserAgentProvider?
    internal let session: URLSession
    internal let sessionDelegate: BlazeWebSocketSessionDelegate
    internal let authCoordinator: BlazeAuthRefreshCoordinator
    private let monitorListenerIDLock = BlazeLock<UUID?>(nil)
    private let delegateEventChain = BlazeLock<Task<Void, Never>?>(nil)
    internal var lastObservedSatisfied: Bool?
    internal var webSocketTask: URLSessionWebSocketTask?
    internal var openTaskIdentifier: Int?
    internal var hasOpenedCurrentTask = false
    private var connectTask: Task<Void, Never>?
    internal var receiveLoopTask: Task<Void, Never>?
    internal var pingLoopTask: Task<Void, Never>?
    internal var reconnectSleepTask: Task<Void, Never>?
    internal var isManuallyDisconnected = false
    private var subscribers: [UUID: AsyncThrowingStream<BlazeWebSocketMessage, Error>.Continuation] = [:]
    private let stateSubscribersLock = BlazeLock<[UUID: AsyncStream<BlazeWebSocketState>.Continuation]>([:])
    internal var currentState: BlazeWebSocketState = .disconnected
    internal var outboundBuffer: [BlazeWebSocketMessage] = []
    private var isSendingOutbound = false
    private var outboundWaiters: [CoalescedWaiter<Void>] = []
    internal var lastCloseCode: URLSessionWebSocketTask.CloseCode?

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

        let sessionConfig = BlazeURLSessionFactory.makeConfiguration(
            requestTimeout: 60,
            resourceTimeout: 604_800,
            waitsForConnectivity: false,
            allowsConstrainedNetworkAccess: configuration.allowsConstrainedNetworkAccess,
            allowsUltraConstrainedNetworkAccess: configuration.allowsUltraConstrainedNetworkAccess,
            allowsExpensiveNetworkAccess: configuration.allowsExpensiveNetworkAccess,
            allowsCellularAccess: configuration.allowsCellularAccess,
            httpMaximumConnectionsPerHost: 6,
            protocolClasses: configuration.protocolClasses
        ) { config in
            config.httpAdditionalHeaders = nil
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
        delegate.onOpen = { [weak self, weak delegate] taskID, negotiatedProtocol in
            guard let self else { return }
            // Building a nested weak capture can release the last strong actor reference.
            // Keep it alive until the lock is released; deinit also reads eventChain.
            withExtendedLifetime(self) {
                eventChain.withLock { previous in
                    let prev = previous
                    let next = Task { [weak self] in
                        _ = await prev?.value
                        await self?.handleDelegateOpen(taskID: taskID, negotiatedProtocol: negotiatedProtocol)
                    }
                    previous = next
                    #if DEBUG
                    delegate?.onEventChainLockAcquiredForTesting?()
                    #endif
                }
            }
        }
        delegate.onClose = { [weak self, weak delegate] taskID, code, _ in
            guard let self else { return }
            // Building a nested weak capture can release the last strong actor reference.
            // Keep it alive until the lock is released; deinit also reads eventChain.
            withExtendedLifetime(self) {
                eventChain.withLock { previous in
                    let prev = previous
                    let next = Task { [weak self] in
                        _ = await prev?.value
                        await self?.handleDelegateClose(taskID: taskID, closeCode: code)
                    }
                    previous = next
                    #if DEBUG
                    delegate?.onEventChainLockAcquiredForTesting?()
                    #endif
                }
            }
        }
        delegate.onComplete = { [weak self, weak delegate] taskID, error in
            guard let self else { return }
            // Building a nested weak capture can release the last strong actor reference.
            // Keep it alive until the lock is released; deinit also reads eventChain.
            withExtendedLifetime(self) {
                eventChain.withLock { previous in
                    let prev = previous
                    let next = Task { [weak self] in
                        _ = await prev?.value
                        await self?.handleDelegateComplete(taskID: taskID, error: error)
                    }
                    previous = next
                    #if DEBUG
                    delegate?.onEventChainLockAcquiredForTesting?()
                    #endif
                }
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
        let stateConts = stateSubscribersLock.withLock { map -> [AsyncStream<BlazeWebSocketState>.Continuation] in
            let copy = Array(map.values)
            map.removeAll()
            return copy
        }
        for continuation in stateConts {
            continuation.finish()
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
            self.stateSubscribersLock.withLock { $0[id] = continuation }
            continuation.onTermination = { [weak self] _ in
                self?.stateSubscribersLock.withLock { _ = $0.removeValue(forKey: id) }
            }
        }
    }

    internal func updateState(_ next: BlazeWebSocketState) {
        guard currentState != next else { return }
        currentState = next
        let targets = Array(stateSubscribersLock.value.values)
        for continuation in targets {
            continuation.yield(next)
        }
    }

    internal func yieldMessage(_ message: BlazeWebSocketMessage) {
        for continuation in subscribers.values {
            continuation.yield(message)
        }
    }

    internal func failSubscribers(with error: Error) {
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
