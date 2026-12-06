import Foundation
import os

/// Sanitized request metadata exposed to interceptors — strictly excludes request & response bodies.
public struct BlazeInterceptorRequestContext: Sendable, Equatable {
    public let requestID: UUID
    public let method: BlazeHTTPMethod
    public let urlWithoutSensitiveQuery: String
    public let headerNames: [String]
    public let attempt: Int

    public init(
        requestID: UUID,
        method: BlazeHTTPMethod,
        url: URL,
        headers: BlazeHeaders,
        attempt: Int
    ) {
        self.requestID = requestID
        self.method = method
        self.urlWithoutSensitiveQuery = Self.sanitizeURL(url)
        self.headerNames = headers.sortedPairs.map(\.name)
        self.attempt = attempt
    }

    private static func sanitizeURL(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.path
        }
        components.user = nil
        components.password = nil
        components.fragment = nil
        return components.string ?? "\(components.host ?? "")\(components.path)"
    }
}

/// Sanitized log entry emitted on request completion (success or failure).
/// Guarantees request and response bodies are NEVER logged.
public struct BlazeNetworkLogEntry: Sendable, Equatable {
    public enum Status: String, Sendable, Equatable {
        case success = "SUCCESS"
        case failure = "FAILURE"
    }

    public let requestID: UUID
    public let method: BlazeHTTPMethod
    public let endpoint: String
    public let status: Status
    public let httpStatusCode: Int?
    public let errorType: BlazeErrorType?
    public let metric: BlazeAPIMetric?
    public let formattedMessage: String

    public init(
        context: BlazeInterceptorRequestContext,
        status: Status,
        httpStatusCode: Int?,
        errorType: BlazeErrorType?,
        metric: BlazeAPIMetric?
    ) {
        self.requestID = context.requestID
        self.method = context.method
        self.endpoint = context.urlWithoutSensitiveQuery
        self.status = status
        self.httpStatusCode = httpStatusCode
        self.errorType = errorType
        self.metric = metric

        var parts: [String] = [
            "[Blaze]",
            context.method.rawValue,
            context.urlWithoutSensitiveQuery,
            "-> \(status.rawValue)"
        ]
        if let httpStatusCode {
            parts.append("status=\(httpStatusCode)")
        }
        if let errorType {
            parts.append("errorType=\(errorType.rawValue)")
        }
        if let metric {
            var timingParts = [
                String(format: "init=%.2fms", metric.initTimeMs),
                String(format: "network=%.2fms", metric.networkTimeMs),
                String(format: "parse=%.2fms", metric.parsingTimeMs)
            ]
            if let renderMs = metric.renderingTimeMs {
                timingParts.append(String(format: "render=%.2fms", renderMs))
            }
            timingParts.append("retries=\(metric.retryCount)")
            parts.append("metrics=(\(timingParts.joined(separator: ", ")))")
        }
        self.formattedMessage = parts.joined(separator: " ")
    }
}

/// Protocol for observing sanitized API lifecycle events.
public protocol BlazeInterceptor: Sendable {
    func willSend(context: BlazeInterceptorRequestContext) async
    func didComplete(entry: BlazeNetworkLogEntry) async
}

/// Destination closure or custom handler for captured `BlazeNetworkLogEntry` records.
public protocol BlazeLogOutput: Sendable {
    func write(_ entry: BlazeNetworkLogEntry) async
}

/// Default `os.Logger`-backed output handler. Never records request or response payloads.
public struct BlazeOSLogOutput: BlazeLogOutput {
    private let subsystem: String
    private let category: String

    public init(subsystem: String = "com.blaze.networking", category: String = "API") {
        self.subsystem = subsystem
        self.category = category
    }

    public func write(_ entry: BlazeNetworkLogEntry) async {
        let logger = Logger(subsystem: subsystem, category: category)
        switch entry.status {
        case .success:
            logger.info("\(entry.formattedMessage, privacy: .public)")
        case .failure:
            logger.error("\(entry.formattedMessage, privacy: .public)")
        }
    }
}

/// Built-in network interceptor logging only outcome (`SUCCESS` / `FAILURE`), error type,
/// and API metrics — excluding request and response bodies.
public final class BlazeNetworkLogger: BlazeInterceptor {
    public let isEnabled: Bool
    private let outputs: [any BlazeLogOutput]

    public init(
        isEnabled: Bool = true,
        outputs: [any BlazeLogOutput] = [BlazeOSLogOutput()]
    ) {
        self.isEnabled = isEnabled
        self.outputs = outputs
    }

    public func willSend(context: BlazeInterceptorRequestContext) async {
        // Intentionally quiet before completion so logs stay concise (one line per outcome + metrics).
    }

    public func didComplete(entry: BlazeNetworkLogEntry) async {
        guard isEnabled else { return }
        for output in outputs {
            await output.write(entry)
        }
    }
}
