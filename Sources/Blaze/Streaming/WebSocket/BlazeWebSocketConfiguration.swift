import Foundation

// MARK: - WebSockets Models & Configuration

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

internal final class BlazeWebSocketSessionDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    var onOpen: (@Sendable (Int, String?) -> Void)?
    var onClose: (@Sendable (Int, URLSessionWebSocketTask.CloseCode, Data?) -> Void)?
    var onComplete: (@Sendable (Int, (any Error)?) -> Void)?
    var authenticationChallengeHandler: BlazeAuthenticationChallengeHandler?
    #if DEBUG
    var onEventChainLockAcquiredForTesting: (@Sendable () -> Void)?
    #endif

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
