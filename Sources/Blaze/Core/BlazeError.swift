import Foundation

/// High-level error category surfaced by Blaze interceptors & metrics (without body content).
public enum BlazeErrorType: String, Sendable, Equatable, Codable {
    case backend = "BACKEND"
    case network = "NETWORK"
    case decoding = "DECODING"
    case encoding = "ENCODING"
    case compression = "COMPRESSION"
    case invalidURL = "INVALID_URL"
    case cancelled = "CANCELLED"
    case invalidResponse = "INVALID_RESPONSE"
    case circuitBreakerOpen = "CIRCUIT_BREAKER_OPEN"
    case unknown = "UNKNOWN"
}

/// Comprehensive typed error emitted by Blaze API and CDN operations.
public enum BlazeError: Error, Sendable, Equatable {
    /// Server responded with a non-2xx HTTP status code.
    /// `bodyData` is excluded from error descriptions and interceptor logs so sensitive data is never logged,
    /// while remaining decodable by callers via `decodeBackendError(as:)`.
    case backendFailure(statusCode: Int, headers: BlazeHeaders, bodyData: Data? = nil)
    /// Underlying transport / OS network error.
    case networkFailure(URLError)
    /// JSON or media decoding failed.
    case decodingFailed(String)
    /// Request encoding failed.
    case encodingFailed(String)
    /// Brotli or response compression/decompression failed.
    case compressionFailed(String)
    /// Request URL could not be constructed cleanly.
    case invalidURL(String)
    /// Task was cancelled.
    case cancelled
    /// Response was not an HTTPURLResponse.
    case invalidResponse
    /// Per-host circuit breaker is open due to sustained upstream failures.
    case circuitBreakerOpen(host: String)
    /// Catch-all unexpected failure.
    case underlying(String)

    /// Classified category used by `BlazeNetworkLogger` and `BlazeAPIMetric`.
    public var errorType: BlazeErrorType {
        switch self {
        case .backendFailure:
            return .backend
        case .networkFailure(let urlError):
            return urlError.code == .cancelled ? .cancelled : .network
        case .decodingFailed:
            return .decoding
        case .encodingFailed:
            return .encoding
        case .compressionFailed:
            return .compression
        case .invalidURL:
            return .invalidURL
        case .cancelled:
            return .cancelled
        case .invalidResponse:
            return .invalidResponse
        case .circuitBreakerOpen:
            return .circuitBreakerOpen
        case .underlying:
            return .unknown
        }
    }

    public var statusCode: Int? {
        if case .backendFailure(let code, _, _) = self {
            return code
        }
        return nil
    }

    /// Raw error response payload (if captured and `encodeBackendErrorBody` is enabled). Never logged.
    public var backendErrorData: Data? {
        if case .backendFailure(_, _, let bodyData) = self {
            return bodyData
        }
        return nil
    }

    /// Decodes a structured backend JSON error envelope (e.g. `{"code":"...","message":"..."}`) when available.
    public func decodeBackendError<T: Decodable>(
        as type: T.Type,
        using parser: BlazeJSONParser = BlazeJSONParser()
    ) -> T? {
        guard case .backendFailure(_, _, let bodyData) = self,
              let bodyData,
              !bodyData.isEmpty else {
            return nil
        }
        return try? parser.decode(T.self, from: bodyData)
    }

    /// Classifies any Swift `Error` into a `BlazeError`.
    public static func classify(_ error: any Error) -> BlazeError {
        if let blazeError = error as? BlazeError {
            return blazeError
        }
        if error is CancellationError {
            return .cancelled
        }
        if let urlError = error as? URLError {
            return urlError.code == .cancelled ? .cancelled : .networkFailure(urlError)
        }
        if error is DecodingError {
            return .decodingFailed(error.localizedDescription)
        }
        if error is EncodingError {
            return .encodingFailed(error.localizedDescription)
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            let code = URLError.Code(rawValue: nsError.code)
            return code == .cancelled ? .cancelled : .networkFailure(URLError(code, userInfo: nsError.userInfo))
        }
        return .underlying(error.localizedDescription)
    }
}

extension BlazeError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .backendFailure(let statusCode, _, _):
            return "Backend HTTP failure with status code \(statusCode)"
        case .networkFailure(let urlError):
            return "Network failure (\(urlError.code.rawValue)): \(urlError.localizedDescription)"
        case .decodingFailed(let detail):
            return "Decoding failure: \(detail)"
        case .encodingFailed(let detail):
            return "Encoding failure: \(detail)"
        case .compressionFailed(let detail):
            return "Compression failure: \(detail)"
        case .invalidURL(let urlString):
            return "Invalid URL: \(urlString)"
        case .cancelled:
            return "Request cancelled"
        case .invalidResponse:
            return "Invalid non-HTTP response"
        case .circuitBreakerOpen(let host):
            return "Circuit breaker open for host: \(host)"
        case .underlying(let detail):
            return "Unexpected network error: \(detail)"
        }
    }
}
