import Foundation

/// Granular `URLSession` task & request lifecycle observer protocol (Alamofire `EventMonitor` parity).
/// All callbacks provide sanitized metadata (`URLRequest` / `BlazeTransportMetrics`) and avoid
/// holding locks across async boundaries.
public protocol BlazeEventMonitor: Sendable {
    func request(_ requestID: UUID, didCreateURLRequest urlRequest: URLRequest, attempt: Int)
    func request(_ requestID: UUID, didResumeTask taskIdentifier: Int, urlRequest: URLRequest)
    func request(_ requestID: UUID, didSuspendTask taskIdentifier: Int)
    func request(_ requestID: UUID, didCancelTask taskIdentifier: Int)
    func request(_ requestID: UUID, didGatherMetrics metrics: BlazeTransportMetrics, rawMetrics: URLSessionTaskMetrics)
    func request(_ requestID: UUID, didCompleteTaskWithError error: Error?)
}

public extension BlazeEventMonitor {
    func request(_ requestID: UUID, didCreateURLRequest urlRequest: URLRequest, attempt: Int) {}
    func request(_ requestID: UUID, didResumeTask taskIdentifier: Int, urlRequest: URLRequest) {}
    func request(_ requestID: UUID, didSuspendTask taskIdentifier: Int) {}
    func request(_ requestID: UUID, didCancelTask taskIdentifier: Int) {}
    func request(_ requestID: UUID, didGatherMetrics metrics: BlazeTransportMetrics, rawMetrics: URLSessionTaskMetrics) {}
    func request(_ requestID: UUID, didCompleteTaskWithError error: Error?) {}
}

/// Closure-based `BlazeEventMonitor` convenience for quick instrumentation or tests.
public final class BlazeClosureEventMonitor: BlazeEventMonitor, @unchecked Sendable {
    public var onDidCreateURLRequest: (@Sendable (UUID, URLRequest, Int) -> Void)?
    public var onDidResumeTask: (@Sendable (UUID, Int, URLRequest) -> Void)?
    public var onDidSuspendTask: (@Sendable (UUID, Int) -> Void)?
    public var onDidCancelTask: (@Sendable (UUID, Int) -> Void)?
    public var onDidGatherMetrics: (@Sendable (UUID, BlazeTransportMetrics, URLSessionTaskMetrics) -> Void)?
    public var onDidCompleteTask: (@Sendable (UUID, Error?) -> Void)?

    public init(
        onDidCreateURLRequest: (@Sendable (UUID, URLRequest, Int) -> Void)? = nil,
        onDidResumeTask: (@Sendable (UUID, Int, URLRequest) -> Void)? = nil,
        onDidSuspendTask: (@Sendable (UUID, Int) -> Void)? = nil,
        onDidCancelTask: (@Sendable (UUID, Int) -> Void)? = nil,
        onDidGatherMetrics: (@Sendable (UUID, BlazeTransportMetrics, URLSessionTaskMetrics) -> Void)? = nil,
        onDidCompleteTask: (@Sendable (UUID, Error?) -> Void)? = nil
    ) {
        self.onDidCreateURLRequest = onDidCreateURLRequest
        self.onDidResumeTask = onDidResumeTask
        self.onDidSuspendTask = onDidSuspendTask
        self.onDidCancelTask = onDidCancelTask
        self.onDidGatherMetrics = onDidGatherMetrics
        self.onDidCompleteTask = onDidCompleteTask
    }

    public func request(_ requestID: UUID, didCreateURLRequest urlRequest: URLRequest, attempt: Int) {
        onDidCreateURLRequest?(requestID, urlRequest, attempt)
    }

    public func request(_ requestID: UUID, didResumeTask taskIdentifier: Int, urlRequest: URLRequest) {
        onDidResumeTask?(requestID, taskIdentifier, urlRequest)
    }

    public func request(_ requestID: UUID, didSuspendTask taskIdentifier: Int) {
        onDidSuspendTask?(requestID, taskIdentifier)
    }

    public func request(_ requestID: UUID, didCancelTask taskIdentifier: Int) {
        onDidCancelTask?(requestID, taskIdentifier)
    }

    public func request(_ requestID: UUID, didGatherMetrics metrics: BlazeTransportMetrics, rawMetrics: URLSessionTaskMetrics) {
        onDidGatherMetrics?(requestID, metrics, rawMetrics)
    }

    public func request(_ requestID: UUID, didCompleteTaskWithError error: Error?) {
        onDidCompleteTask?(requestID, error)
    }
}

/// Fan-out composite wrapper forwarding events to multiple `BlazeEventMonitor`s.
public struct BlazeCompositeEventMonitor: BlazeEventMonitor, Sendable {
    public let monitors: [any BlazeEventMonitor]

    public init(monitors: [any BlazeEventMonitor]) {
        self.monitors = monitors
    }

    public func request(_ requestID: UUID, didCreateURLRequest urlRequest: URLRequest, attempt: Int) {
        for monitor in monitors { monitor.request(requestID, didCreateURLRequest: urlRequest, attempt: attempt) }
    }

    public func request(_ requestID: UUID, didResumeTask taskIdentifier: Int, urlRequest: URLRequest) {
        for monitor in monitors { monitor.request(requestID, didResumeTask: taskIdentifier, urlRequest: urlRequest) }
    }

    public func request(_ requestID: UUID, didSuspendTask taskIdentifier: Int) {
        for monitor in monitors { monitor.request(requestID, didSuspendTask: taskIdentifier) }
    }

    public func request(_ requestID: UUID, didCancelTask taskIdentifier: Int) {
        for monitor in monitors { monitor.request(requestID, didCancelTask: taskIdentifier) }
    }

    public func request(_ requestID: UUID, didGatherMetrics metrics: BlazeTransportMetrics, rawMetrics: URLSessionTaskMetrics) {
        for monitor in monitors { monitor.request(requestID, didGatherMetrics: metrics, rawMetrics: rawMetrics) }
    }

    public func request(_ requestID: UUID, didCompleteTaskWithError error: Error?) {
        for monitor in monitors { monitor.request(requestID, didCompleteTaskWithError: error) }
    }
}
