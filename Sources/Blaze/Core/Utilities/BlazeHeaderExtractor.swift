import Foundation

/// Utility for extracting normalized `BlazeHeaders` from `HTTPURLResponse` or raw header dictionaries.
internal enum BlazeHeaderExtractor {
    static func extract(from response: HTTPURLResponse) -> BlazeHeaders {
        var headers = BlazeHeaders()
        for (rawKey, rawValue) in response.allHeaderFields {
            headers.set(String(describing: rawKey), value: String(describing: rawValue))
        }
        return headers
    }

    static func extract(from fields: [String: String]?) -> BlazeHeaders {
        var headers = BlazeHeaders()
        guard let fields else { return headers }
        for (key, value) in fields {
            headers.set(key, value: value)
        }
        return headers
    }
}
