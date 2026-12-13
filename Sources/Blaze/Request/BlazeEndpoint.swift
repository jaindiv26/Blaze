import Foundation

/// Declarative, Moya/Alamofire-style API endpoint router protocol built atop `BlazeRequest`.
/// Enables enum-driven endpoint definitions with minimal boilerplate while retaining full
/// Blaze type safety, resilience, caching, and compression capabilities.
public protocol BlazeEndpoint: BlazeRequest {}

/// Convenience extension allowing an `BlazeEndpoint` enum without a custom response type
/// or ad-hoc builder to provide declarative parameter encoding directly.
public extension BlazeEndpoint {
    static func query<Parameters: Encodable>(
        _ parameters: Parameters,
        encoder: BlazeQueryEncoder = BlazeQueryEncoder()
    ) throws -> BlazeQueryBuilder {
        try encoder.encodeBuilder(parameters)
    }
}
