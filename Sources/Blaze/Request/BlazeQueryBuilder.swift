import Foundation

/// Fluent builder-pattern utility for constructing URL paths and query parameters.
///
/// Automatically drops empty key or empty value pairs (unless added via `addingFlag`)
/// and sorts query items alphabetically by `(name, value)` to maximize CDN/HTTP cache hit rates.
public struct BlazeQueryBuilder: Sendable, Equatable {
    private static let allowedQueryComponentBytes = Set(
        "-./0123456789?ABCDEFGHIJKLMNOPQRSTUVWXYZ_abcdefghijklmnopqrstuvwxyz~".utf8
    )
    private static let allowedPathSegmentBytes = Set(
        "!$&'()*+,-./0123456789:;=@ABCDEFGHIJKLMNOPQRSTUVWXYZ_abcdefghijklmnopqrstuvwxyz~".utf8
    )

    private var pathSegments: [String]
    private var items: [String: [String?]]
    private var overriddenKeys: Set<String>

    public init(pathSegments: [String] = []) {
        self.pathSegments = pathSegments
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
            .filter { !$0.isEmpty }
        self.items = [:]
        self.overriddenKeys = []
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

    /// Adds a valueless flag query parameter (serialized as `?flag` without `=`).
    @discardableResult
    public func addingFlag(_ key: String) -> BlazeQueryBuilder {
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return self }

        var copy = self
        copy.items[trimmedKey, default: []].append(nil)
        return copy
    }

    /// Adds a `LosslessStringConvertible` query value if non-nil and non-empty.
    @discardableResult
    public func adding<T: LosslessStringConvertible>(_ key: String, _ value: T?) -> BlazeQueryBuilder {
        guard let value else { return self }
        return adding(key, String(value))
    }

    /// Replaces any existing values (including parameters present in `baseURL` or `relativePath`)
    /// for `key` with `value`, or removes `key` if `value` is `nil`/empty.
    @discardableResult
    public func setting(_ key: String, _ value: String?) -> BlazeQueryBuilder {
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return self }

        var copy = self
        copy.overriddenKeys.insert(trimmedKey)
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
        copy.overriddenKeys.formUnion(other.overriddenKeys)
        for overridden in other.overriddenKeys {
            copy.items.removeValue(forKey: overridden)
        }
        for (key, values) in other.items {
            for value in values {
                if let value {
                    copy = copy.adding(key, value)
                } else {
                    copy = copy.addingFlag(key)
                }
            }
        }
        return copy
    }

    /// Removes all values for the given key (including parameters inherited from `baseURL` or `relativePath`).
    @discardableResult
    public func removing(key: String) -> BlazeQueryBuilder {
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return self }
        var copy = self
        copy.overriddenKeys.insert(trimmedKey)
        copy.items.removeValue(forKey: trimmedKey)
        return copy
    }

    /// Returns the normalized path segments appended via the builder.
    public var builtPathExtension: String {
        guard !pathSegments.isEmpty else { return "" }
        return pathSegments.joined(separator: "/")
    }

    /// Returns deterministically sorted `URLQueryItem`s with all empty key/value pairs removed.
    public var sortedQueryItems: [URLQueryItem] {
        var flattened: [(name: String, value: String?)] = []
        for (key, values) in items {
            for value in values {
                flattened.append((key, value))
            }
        }
        return flattened
            .sorted {
                if $0.name != $1.name {
                    return $0.name < $1.name
                }
                return ($0.value ?? "") < ($1.value ?? "")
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
    /// Preserves percent-encoded path segments (such as `%2F`), `baseURL`'s path prefix, trailing slash intent,
    /// and non-overridden query parameters.
    public func buildURL(baseURL: URL, relativePath: String) throws -> URL {
        guard var baseComponents = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw BlazeError.invalidURL(baseURL.absoluteString)
        }
        guard let relativeComponents = URLComponents(string: relativePath) else {
            throw BlazeError.invalidURL(relativePath)
        }

        let baseSegments = baseComponents.percentEncodedPath
            .split(separator: "/")
            .map(String.init)
        let relativeSegments = relativeComponents.percentEncodedPath
            .split(separator: "/")
            .map(String.init)
        let builderSegments = builtPathExtension
            .split(separator: "/")
            .map { Self.escapePathSegment(String($0)) }

        let combinedSegments = baseSegments + relativeSegments + builderSegments
        if combinedSegments.isEmpty {
            baseComponents.percentEncodedPath = baseComponents.percentEncodedPath.hasPrefix("/") ? "/" : ""
        } else {
            let preserveTrailingSlash = builderSegments.isEmpty && (
                relativeComponents.percentEncodedPath.hasSuffix("/") ||
                (relativeComponents.percentEncodedPath.isEmpty && baseComponents.percentEncodedPath.hasSuffix("/"))
            )
            baseComponents.percentEncodedPath = "/" + combinedSegments.joined(separator: "/") + (preserveTrailingSlash ? "/" : "")
        }

        var merged = BlazeQueryBuilder()
        if let baseQueryItems = baseComponents.queryItems {
            for item in baseQueryItems where !overriddenKeys.contains(item.name) {
                merged = item.value == nil
                    ? merged.addingFlag(item.name)
                    : merged.adding(item.name, item.value)
            }
        }
        if let relativeQueryItems = relativeComponents.queryItems {
            for item in relativeQueryItems where !overriddenKeys.contains(item.name) {
                merged = item.value == nil
                    ? merged.addingFlag(item.name)
                    : merged.adding(item.name, item.value)
            }
        }
        merged = merged.merging(self)

        let sorted = merged.sortedQueryItems
        baseComponents.percentEncodedQuery = sorted.isEmpty ? nil : Self.percentEncodeQueryItems(sorted)

        return Self.resolveURL(from: baseComponents, fallback: baseURL)
    }

    internal static func resolveURL(from components: URLComponents, fallback: URL) -> URL {
        components.url ?? fallback
    }

    private static func percentEncodeQueryItems(_ items: [URLQueryItem]) -> String {
        items.map { item in
            let name = escapeComponent(item.name)
            guard let rawValue = item.value else {
                return name
            }
            let value = escapeComponent(rawValue)
            return "\(name)=\(value)"
        }.joined(separator: "&")
    }

    private static func escapeComponent(_ string: String) -> String {
        var encoded = ""
        encoded.reserveCapacity(string.utf8.count)
        for byte in string.utf8 {
            if allowedQueryComponentBytes.contains(byte) {
                encoded.append(Character(UnicodeScalar(byte)))
            } else {
                encoded.append(String(format: "%%%02X", byte))
            }
        }
        return encoded
    }

    private static func escapePathSegment(_ segment: String) -> String {
        var encoded = ""
        encoded.reserveCapacity(segment.utf8.count)
        for byte in segment.utf8 {
            if allowedPathSegmentBytes.contains(byte) {
                encoded.append(Character(UnicodeScalar(byte)))
            } else {
                encoded.append(String(format: "%%%02X", byte))
            }
        }
        return encoded
    }
}
