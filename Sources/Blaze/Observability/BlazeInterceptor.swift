import Foundation
import os

/// Context supplied to `BlazeRequestAdapter` right before dispatching a `URLRequest`.
public struct BlazeAdapterContext: Sendable, Equatable {
    public let requestID: UUID
    public let method: BlazeHTTPMethod
    public let attempt: Int

    public init(requestID: UUID, method: BlazeHTTPMethod, attempt: Int) {
        self.requestID = requestID
        self.method = method
        self.attempt = attempt
    }
}

/// Asynchronous request adapter middleware (e.g., injects fresh auth tokens or request signatures).
public protocol BlazeRequestAdapter: Sendable {
    func adapt(_ urlRequest: URLRequest, context: BlazeAdapterContext) async throws -> URLRequest
}

/// Guards against infinite `401` credential refresh loops inside a sliding time window
/// (matching Alamofire `AuthenticationInterceptor.RefreshWindow`).
public struct BlazeAuthRefreshWindow: Sendable, Equatable {
    public let interval: TimeInterval
    public let maximumAttempts: Int

    public init(interval: TimeInterval = 5.0, maximumAttempts: Int = 5) {
        self.interval = max(0, interval)
        self.maximumAttempts = max(1, maximumAttempts)
    }

    public static let `default` = BlazeAuthRefreshWindow()
}

/// Single-flight authentication/credential refresh handler invoked proactively when credentials
/// near expiration or reactively when the server rejects a request (typically `401 Unauthorized`).
/// `BlazeClient` ensures concurrent failures coalesce into ONE refresh call.
public protocol BlazeAuthRefreshHandler: Sendable {
    /// Returns `true` if `statusCode` / `headers` should trigger a credential refresh + replay.
    func shouldAttemptRefresh(statusCode: Int, headers: BlazeHeaders, attempt: Int) -> Bool
    /// Optional body-aware check invoked before refreshing credentials. Defaults to forwarding to `shouldAttemptRefresh(statusCode:headers:attempt:)`.
    func shouldAttemptRefresh(statusCode: Int, headers: BlazeHeaders, responseData: Data?, attempt: Int) -> Bool
    /// Optional proactive check evaluated before sending a request (e.g., JWT `exp` within refresh window).
    func needsProactiveRefresh() -> Bool
    /// Optional anti-loop refresh window configuration. Defaults to `.default`.
    var refreshWindow: BlazeAuthRefreshWindow { get }
    /// Maximum reactive refresh attempts per logical request before failing fast.
    var maxRefreshAttempts: Int { get }
    /// Optional stale-credential check verifying whether `urlRequest` already carries current credentials.
    func isRequest(_ urlRequest: URLRequest, authenticatedWithCurrentCredentials: Void) -> Bool
    /// Performs the credential refresh once across concurrent callers.
    func refreshCredentials() async throws
}

public extension BlazeAuthRefreshHandler {
    func shouldAttemptRefresh(statusCode: Int, headers: BlazeHeaders, attempt: Int) -> Bool {
        statusCode == 401 && attempt == 0
    }

    func shouldAttemptRefresh(statusCode: Int, headers: BlazeHeaders, responseData: Data?, attempt: Int) -> Bool {
        shouldAttemptRefresh(statusCode: statusCode, headers: headers, attempt: attempt)
    }

    func needsProactiveRefresh() -> Bool { false }
    var refreshWindow: BlazeAuthRefreshWindow { .default }
    var maxRefreshAttempts: Int { 2 }
    func isRequest(_ urlRequest: URLRequest, authenticatedWithCurrentCredentials: Void) -> Bool { true }
}

/// Sanitized request metadata exposed to interceptors — strictly excludes request & response bodies
/// and redacts sensitive query parameter values.
public struct BlazeInterceptorRequestContext: Sendable, Equatable {
    public static let defaultRedactedQueryKeys: Set<String> = [
        "token", "access_token", "refresh_token", "id_token",
        "api_key", "apikey", "key", "secret", "password", "auth", "signature", "sig"
    ]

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
        attempt: Int,
        redactedQueryKeys: Set<String> = BlazeInterceptorRequestContext.defaultRedactedQueryKeys
    ) {
        self.requestID = requestID
        self.method = method
        self.urlWithoutSensitiveQuery = Self.sanitizeURL(url, redactedQueryKeys: redactedQueryKeys)
        self.headerNames = headers.sortedPairs.map(\.name)
        self.attempt = attempt
    }

    private static func sanitizeURL(_ url: URL, redactedQueryKeys: Set<String>) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return sanitizeControlCharacters(url.path)
        }
        components.user = nil
        components.password = nil
        components.fragment = nil

        let lowercasedRedactions = Set(redactedQueryKeys.map { $0.lowercased() })
        if let queryItems = components.queryItems, !queryItems.isEmpty, !lowercasedRedactions.isEmpty {
            components.queryItems = queryItems.map { item in
                if lowercasedRedactions.contains(item.name.lowercased()) {
                    return URLQueryItem(name: item.name, value: "REDACTED")
                }
                return item
            }
        }
        return sanitizeURLComponents(components)
    }

    internal static func sanitizeURLComponents(_ components: URLComponents) -> String {
        let raw = components.string ?? components.path
        return sanitizeControlCharacters(raw)
    }

    internal static func sanitizeControlCharacters(_ string: String) -> String {
        string
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\0", with: "")
    }
}

/// Sanitized HTTP response metadata exposed to interceptors — strictly excludes response bodies.
public struct BlazeInterceptorResponseContext: Sendable, Equatable {
    public let requestContext: BlazeInterceptorRequestContext
    public let statusCode: Int
    public let headerNames: [String]

    public init(
        requestContext: BlazeInterceptorRequestContext,
        statusCode: Int,
        headers: BlazeHeaders
    ) {
        self.requestContext = requestContext
        self.statusCode = statusCode
        self.headerNames = headers.sortedPairs.map(\.name)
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
    public let underlyingErrorInfo: BlazeUnderlyingErrorInfo?
    public let formattedMessage: String

    public init(
        context: BlazeInterceptorRequestContext,
        status: Status,
        httpStatusCode: Int?,
        errorType: BlazeErrorType?,
        metric: BlazeAPIMetric?,
        underlyingErrorInfo: BlazeUnderlyingErrorInfo? = nil
    ) {
        self.requestID = context.requestID
        self.method = context.method
        let safeEndpoint = BlazeInterceptorRequestContext.sanitizeControlCharacters(context.urlWithoutSensitiveQuery)
        self.endpoint = safeEndpoint
        self.status = status
        self.httpStatusCode = httpStatusCode
        self.errorType = errorType
        self.metric = metric
        self.underlyingErrorInfo = underlyingErrorInfo

        var parts: [String] = [
            "[Blaze]",
            context.method.rawValue,
            safeEndpoint,
            "-> \(status.rawValue)"
        ]
        if let httpStatusCode {
            parts.append("status=\(httpStatusCode)")
        }
        if let errorType {
            parts.append("errorType=\(errorType.rawValue)")
        }
        if let underlyingErrorInfo, errorType == .unknown {
            parts.append("domain=\(underlyingErrorInfo.domain)(\(underlyingErrorInfo.code))")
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
            if let proto = metric.transport?.networkProtocolName {
                let safeProto = BlazeInterceptorRequestContext.sanitizeControlCharacters(proto)
                timingParts.append("proto=\(safeProto)")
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
    func didAdaptRequest(context: BlazeInterceptorRequestContext) async
    func didReceiveResponse(context: BlazeInterceptorResponseContext) async
    func willRetry(
        context: BlazeInterceptorRequestContext,
        error: BlazeError,
        nextAttempt: Int,
        delaySeconds: TimeInterval
    ) async
    func didComplete(entry: BlazeNetworkLogEntry) async
}

public extension BlazeInterceptor {
    func didAdaptRequest(context: BlazeInterceptorRequestContext) async {}
    func didReceiveResponse(context: BlazeInterceptorResponseContext) async {}
    func willRetry(
        context: BlazeInterceptorRequestContext,
        error: BlazeError,
        nextAttempt: Int,
        delaySeconds: TimeInterval
    ) async {}
}

public extension URLRequest {
    /// Generates a copy-pasteable `curl` command with sensitive headers and query parameters redacted by default.
    func cURLDescription(
        redactingHeaders: Set<String> = ["authorization", "proxy-authorization", "cookie", "set-cookie", "x-api-key"],
        redactingQueryKeys: Set<String> = BlazeInterceptorRequestContext.defaultRedactedQueryKeys,
        includeBody: Bool = false
    ) -> String {
        func shellEscape(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
        }

        var components = ["curl -i"]
        if let method = httpMethod, method.uppercased() != "GET" {
            components.append("-X \(method.uppercased())")
        }

        let lowerHeaders = Set(redactingHeaders.map { $0.lowercased() })
        if let headers = allHTTPHeaderFields {
            for key in headers.keys.sorted() {
                let value = headers[key] ?? ""
                let safeValue = lowerHeaders.contains(key.lowercased()) ? "<REDACTED>" : value
                components.append("-H \(shellEscape("\(key): \(safeValue)"))")
            }
        }

        if includeBody, let body = httpBody, !body.isEmpty,
           let text = String(data: body, encoding: .utf8) {
            components.append("--data \(shellEscape(text))")
        }

        if let url {
            let safeURL = BlazeInterceptorRequestContext(
                requestID: UUID(),
                method: .get,
                url: url,
                headers: BlazeHeaders(),
                attempt: 0,
                redactedQueryKeys: redactingQueryKeys
            ).urlWithoutSensitiveQuery
            components.append(shellEscape(safeURL))
        }
        return components.joined(separator: " ")
    }
}

/// Destination closure or custom handler for captured `BlazeNetworkLogEntry` records.
public protocol BlazeLogOutput: Sendable {
    func write(_ entry: BlazeNetworkLogEntry) async
}

/// Default `os.Logger`-backed output handler. Never records request or response payloads.
public struct BlazeOSLogOutput: BlazeLogOutput {
    private let logger: Logger

    public init(subsystem: String = "com.blaze.networking", category: String = "API") {
        self.logger = Logger(subsystem: subsystem, category: category)
    }

    public func write(_ entry: BlazeNetworkLogEntry) async {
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
