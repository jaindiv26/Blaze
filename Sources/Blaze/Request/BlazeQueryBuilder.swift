import Foundation

/// Fluent builder-pattern utility for constructing URL paths and query parameters.
///
/// Automatically drops empty key or empty value pairs and sorts query items
/// alphabetically by `(name, value)` to maximize CDN/HTTP cache hit rates.
public struct BlazeQueryBuilder: Sendable, Equatable {
    private var pathSegments: [String]
    private var items: [String: [String]]

    public init(pathSegments: [String] = []) {
        self.pathSegments = pathSegments
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
            .filter { !$0.isEmpty }
        self.items = [:]
    }

    /// Appends a path segment using the builder pattern. Empty segments are ignored.
    @discardableResult
    public func addingPathComponent(_ segment: String) -> BlazeQueryBuilder {
        var copy = self
        let cleaned = segment.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !cleaned.isEmpty {
            copy.pathSegments.append(cleaned)
        }
        return copy
    }

    /// Appends multiple path segments using the builder pattern.
    @discardableResult
    public func addingPathComponents(_ segments: [String]) -> BlazeQueryBuilder {
        var copy = self
        for segment in segments {
            let cleaned = segment.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if !cleaned.isEmpty {
                copy.pathSegments.append(cleaned)
            }
        }
        return copy
    }

    /// Adds a query key-value pair.
    /// Pairs where either key or value is empty (after trimming whitespace) are dropped.
    @discardableResult
    public func adding(_ key: String, _ value: String?) -> BlazeQueryBuilder {
        guard let rawValue = value else { return self }
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedValue = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty, !trimmedValue.isEmpty else { return self }

        var copy = self
        copy.items[trimmedKey, default: []].append(rawValue)
        return copy
    }

    /// Adds a `LosslessStringConvertible` query value if non-nil and non-empty.
    @discardableResult
    public func adding<T: LosslessStringConvertible>(_ key: String, _ value: T?) -> BlazeQueryBuilder {
        guard let value else { return self }
        return adding(key, String(value))
    }

    /// Replaces any existing values for `key` with `value` (or removes `key` if nil/empty).
    @discardableResult
    public func setting(_ key: String, _ value: String?) -> BlazeQueryBuilder {
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return self }

        var copy = self
        copy.items.removeValue(forKey: trimmedKey)
        guard let rawValue = value,
              !rawValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return copy
        }
        copy.items[trimmedKey] = [rawValue]
        return copy
    }

    /// Merges all entries from a dictionary, dropping empty keys/values.
    @discardableResult
    public func adding(contentsOf dictionary: [String: String?]) -> BlazeQueryBuilder {
        var copy = self
        for (key, value) in dictionary {
            copy = copy.adding(key, value)
        }
        return copy
    }

    /// Merges another `BlazeQueryBuilder` into this builder.
    @discardableResult
    public func merging(_ other: BlazeQueryBuilder) -> BlazeQueryBuilder {
        var copy = self
        copy.pathSegments.append(contentsOf: other.pathSegments)
        for (key, values) in other.items {
            for value in values {
                copy = copy.adding(key, value)
            }
        }
        return copy
    }

    /// Removes all values for the given key.
    @discardableResult
    public func removing(key: String) -> BlazeQueryBuilder {
        var copy = self
        copy.items.removeValue(forKey: key.trimmingCharacters(in: .whitespacesAndNewlines))
        return copy
    }

    /// Returns the normalized path segments appended via the builder.
    public var builtPathExtension: String {
        guard !pathSegments.isEmpty else { return "" }
        return pathSegments.joined(separator: "/")
    }

    /// Returns deterministically sorted `URLQueryItem`s with all empty key/value pairs removed.
    public var sortedQueryItems: [URLQueryItem] {
        var flattened: [(name: String, value: String)] = []
        for (key, values) in items {
            let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedKey.isEmpty else { continue }
            for value in values {
                guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                flattened.append((trimmedKey, value))
            }
        }
        return flattened
            .sorted {
                if $0.name != $1.name {
                    return $0.name < $1.name
                }
                return $0.value < $1.value
            }
            .map { URLQueryItem(name: $0.name, value: $0.value) }
    }

    /// Produces a sorted, RFC-3986 percent-encoded query string (`key=value&...`) or `nil` when empty.
    /// Escapes `+` as `%2B` so backends never misinterpret `+` as a space.
    public var sortedQueryString: String? {
        let queryItems = sortedQueryItems
        guard !queryItems.isEmpty else { return nil }
        return Self.percentEncodeQueryItems(queryItems)
    }

    /// Applies the built path segments and sorted query parameters onto `baseURL` + `relativePath`.
    /// Preserves both `baseURL`'s path prefix and any existing query parameters on `baseURL` or `relativePath`.
    public func buildURL(baseURL: URL, relativePath: String) throws -> URL {
        guard var baseComponents = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw BlazeError.invalidURL(baseURL.absoluteString)
        }
        guard let relativeComponents = URLComponents(string: relativePath) else {
            throw BlazeError.invalidURL(relativePath)
        }

        let baseSegments = baseComponents.path
            .split(separator: "/")
            .map(String.init)
        let relativeSegments = relativeComponents.path
            .split(separator: "/")
            .map(String.init)
        let builderSegments = builtPathExtension
            .split(separator: "/")
            .map(String.init)

        let combinedSegments = baseSegments + relativeSegments + builderSegments
        if combinedSegments.isEmpty {
            baseComponents.path = baseComponents.path.hasPrefix("/") ? "/" : ""
        } else {
            baseComponents.path = "/" + combinedSegments.joined(separator: "/")
        }

        var merged = self
        if let baseQueryItems = baseComponents.queryItems {
            for item in baseQueryItems {
                merged = merged.adding(item.name, item.value)
            }
        }
        if let relativeQueryItems = relativeComponents.queryItems {
            for item in relativeQueryItems {
                merged = merged.adding(item.name, item.value)
            }
        }

        let sorted = merged.sortedQueryItems
        baseComponents.percentEncodedQuery = sorted.isEmpty ? nil : Self.percentEncodeQueryItems(sorted)

        guard let finalURL = baseComponents.url else {
            throw BlazeError.invalidURL("\(baseURL.absoluteString)/\(relativePath)")
        }
        return finalURL
    }

    private static func percentEncodeQueryItems(_ items: [URLQueryItem]) -> String {
        items.map { item in
            let name = escapeComponent(item.name)
            let value = escapeComponent(item.value ?? "")
            return "\(name)=\(value)"
        }.joined(separator: "&")
    }

    private static func escapeComponent(_ string: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: ":#[]@!$&'()*+,;=")
        return string.addingPercentEncoding(withAllowedCharacters: allowed) ?? string
    }
}
