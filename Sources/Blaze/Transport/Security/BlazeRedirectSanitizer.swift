import Foundation

/// Custom HTTP redirect decision hook invoked after Blaze's cross-origin header sanitization.
/// Return the `URLRequest` to follow (possibly modified), or `nil` to refuse the redirect.
public typealias BlazeRedirectHandler = @Sendable (_ response: HTTPURLResponse, _ proposedRequest: URLRequest) -> URLRequest?

internal enum BlazeRedirectSanitizer {
    static let defaultSensitiveHeaders: Set<String> = [
        "authorization",
        "proxy-authorization",
        "cookie",
        "x-api-key"
    ]

    static func effectiveSensitiveHeaders(additional: Set<String>) -> Set<String> {
        defaultSensitiveHeaders.union(additional.map { $0.lowercased() })
    }

    static func isSameOrigin(original: URL?, redirected: URL?) -> Bool {
        guard let original, let redirected,
              let origScheme = original.scheme?.lowercased(),
              let newScheme = redirected.scheme?.lowercased(),
              origScheme == newScheme,
              let origHost = original.host?.lowercased(),
              let newHost = redirected.host?.lowercased(),
              origHost == newHost else {
            return false
        }
        let origPort = original.port ?? defaultPort(for: origScheme)
        let newPort = redirected.port ?? defaultPort(for: newScheme)
        return origPort == newPort
    }

    private static func defaultPort(for scheme: String) -> Int? {
        switch scheme {
        case "http", "ws":
            return 80
        case "https", "wss":
            return 443
        default:
            return nil
        }
    }

    static func sanitizeCrossOriginRequest(
        _ request: URLRequest,
        sensitiveHeaders: Set<String>
    ) -> URLRequest {
        var sanitized = request
        if let fields = sanitized.allHTTPHeaderFields {
            for key in fields.keys where sensitiveHeaders.contains(key.lowercased()) {
                sanitized.setValue(nil, forHTTPHeaderField: key)
            }
        }
        let method = (sanitized.httpMethod ?? "GET").uppercased()
        let isBodylessMethod = method == "GET" || method == "HEAD"
        if sanitized.httpBody != nil || sanitized.httpBodyStream != nil || isBodylessMethod {
            sanitized.httpBody = nil
            sanitized.httpBodyStream = nil
            sanitized.setValue(nil, forHTTPHeaderField: "Content-Length")
            sanitized.setValue(nil, forHTTPHeaderField: "Content-Type")
            sanitized.setValue(nil, forHTTPHeaderField: "Content-Encoding")
        }
        return sanitized
    }

    static func stripBodyHeadersWhenConvertedToGET(_ request: URLRequest) -> URLRequest {
        let method = (request.httpMethod ?? "GET").uppercased()
        guard (method == "GET" || method == "HEAD"),
              request.httpBody == nil,
              request.httpBodyStream == nil else {
            return request
        }
        var sanitized = request
        sanitized.setValue(nil, forHTTPHeaderField: "Content-Length")
        sanitized.setValue(nil, forHTTPHeaderField: "Content-Type")
        sanitized.setValue(nil, forHTTPHeaderField: "Content-Encoding")
        return sanitized
    }

    static func evaluate(
        originalRequestURL: URL?,
        hopSourceURL: URL?,
        proposedRequest: URLRequest,
        policy: BlazeRedirectPolicy,
        sensitiveHeaders: Set<String>,
        alreadyTainted: Bool,
        markTainted: () -> Void
    ) -> (resolvedRequest: URLRequest?, becameTainted: Bool) {
        let matchesOriginal = isSameOrigin(original: originalRequestURL, redirected: proposedRequest.url)
        let matchesCurrent = isSameOrigin(original: hopSourceURL, redirected: proposedRequest.url)
        let sameOrigin = matchesOriginal && matchesCurrent

        var tainted = alreadyTainted
        if !sameOrigin {
            markTainted()
            tainted = true
        }

        switch policy {
        case .followAll:
            if sameOrigin && !tainted {
                return (stripBodyHeadersWhenConvertedToGET(proposedRequest), false)
            }
            return (sanitizeCrossOriginRequest(proposedRequest, sensitiveHeaders: sensitiveHeaders), tainted)
        case .deny:
            return (nil, tainted)
        case .followSameHostOnly:
            return ((sameOrigin && !tainted) ? stripBodyHeadersWhenConvertedToGET(proposedRequest) : nil, tainted)
        }
    }
}
