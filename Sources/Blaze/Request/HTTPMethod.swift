import Foundation

/// Supported HTTP request methods in Blaze.
public enum BlazeHTTPMethod: String, Sendable, Codable, CaseIterable {
    case get = "GET"
    case post = "POST"
    case put = "PUT"
    case patch = "PATCH"
    case delete = "DELETE"
    case head = "HEAD"
    case options = "OPTIONS"

    /// Indicates whether this HTTP method is safe to retry automatically according to RFC 9110.
    public var isIdempotent: Bool {
        switch self {
        case .get, .head, .put, .delete, .options:
            return true
        case .post, .patch:
            return false
        }
    }

    /// Indicates whether HTTP semantics allow attaching a request payload body.
    public var allowsRequestBody: Bool {
        switch self {
        case .get, .head:
            return false
        case .post, .put, .patch, .delete, .options:
            return true
        }
    }
}
