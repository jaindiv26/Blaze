import Foundation

/// Supported HTTP request methods in Blaze.
public enum BlazeHTTPMethod: String, Sendable, Codable, CaseIterable {
    case get = "GET"
    case post = "POST"
    case patch = "PATCH"
    case delete = "DELETE"
}
