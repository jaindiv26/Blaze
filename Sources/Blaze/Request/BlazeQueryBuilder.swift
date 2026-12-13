import Foundation

/// Fluent builder-pattern utility for constructing URL paths and query parameters.
///
/// By default, drops empty key or empty value pairs (unless added via `addingFlag` or `dropEmptyValues: false`)
/// and sorts query items alphabetically by `(name, value)` to maximize CDN/HTTP cache hit rates.
public struct BlazeQueryBuilder: Sendable, Equatable {
    private static let allowedQueryComponentBytes = Set(
        "-./0123456789?ABCDEFGHIJKLMNOPQRSTUVWXYZ_abcdefghijklmnopqrstuvwxyz~".utf8
    )
    private static let allowedPathSegmentBytes = Set(
        "!$&'()*+,-./0123456789:;=@ABCDEFGHIJKLMNOPQRSTUVWXYZ_abcdefghijklmnopqrstuvwxyz~".utf8
    )
    private static let hexBytes = Set("0123456789ABCDEFabcdef".utf8)

    private struct Entry: Sendable, Equatable {
        let key: String
        let value: String?
    }

    private var pathSegments: [String]
    private var entries: [Entry]
    private var overriddenKeys: Set<String>
    public let dropEmptyValues: Bool
    public let sortKeys: Bool

    public init(pathSegments: [String] = []) {
        self.init(pathSegments: pathSegments, dropEmptyValues: true, sortKeys: true)
    }

    public init(
        pathSegments: [String] = [],
        dropEmptyValues: Bool = true,
        sortKeys: Bool = true
    ) {
        self.pathSegments = pathSegments
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
            .filter { !$0.isEmpty }
        self.entries = []
        self.overriddenKeys = []
        self.dropEmptyValues = dropEmptyValues
        self.sortKeys = sortKeys
    }

    /// Creates a `BlazeQueryBuilder` that preserves insertion order (`sortKeys: false`) for backends expecting ordered query keys.
    public static func ordered(
        pathSegments: [String] = [],
        dropEmptyValues: Bool = true
    ) -> BlazeQueryBuilder {
        BlazeQueryBuilder(pathSegments: pathSegments, dropEmptyValues: dropEmptyValues, sortKeys: false)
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
    /// Pairs where either key or (when `dropEmptyValues` is true) value is empty after trimming whitespace are dropped.
    @discardableResult
    public func adding(_ key: String, _ value: String?) -> BlazeQueryBuilder {
        adding(key, value, dropEmptyValues: dropEmptyValues)
    }

    /// Adds a query key-value pair with explicit empty-value handling.
    @discardableResult
    public func adding(_ key: String, _ value: String?, dropEmptyValues: Bool) -> BlazeQueryBuilder {
        guard let rawValue = value else { return self }
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return self }
        if dropEmptyValues {
            let trimmedValue = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedValue.isEmpty else { return self }
        }

        var copy = self
        copy.entries.append(Entry(key: trimmedKey, value: rawValue))
        return copy
    }

    /// Adds a valueless flag query parameter (serialized as `?flag` without `=`).
    @discardableResult
    public func addingFlag(_ key: String) -> BlazeQueryBuilder {
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return self }

        var copy = self
        copy.entries.append(Entry(key: trimmedKey, value: nil))
        return copy
    }

    /// Adds a `LosslessStringConvertible` query value if non-nil and non-empty.
    @discardableResult
    public func adding<T: LosslessStringConvertible>(_ key: String, _ value: T?) -> BlazeQueryBuilder {
        guard let value else { return self }
        return adding(key, String(value))
    }

    /// Replaces any existing values (including parameters present in `baseURL` or `relativePath`)
    /// for `key` with `value`, or removes `key` if `value` is `nil` or empty (when `dropEmptyValues` is true).
    @discardableResult
    public func setting(_ key: String, _ value: String?) -> BlazeQueryBuilder {
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return self }

        var copy = self
        copy.overriddenKeys.insert(trimmedKey)
        copy.entries.removeAll { $0.key == trimmedKey }
        guard let rawValue = value else {
            return copy
        }
        if dropEmptyValues && rawValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return copy
        }
        copy.entries.append(Entry(key: trimmedKey, value: rawValue))
        return copy
    }

    /// Merges all entries from a dictionary, dropping empty keys/values unless `dropEmptyValues` is false.
    @discardableResult
    public func adding(contentsOf dictionary: [String: String?]) -> BlazeQueryBuilder {
        var copy = self
        let sortedKeys = dictionary.keys.sorted()
        for key in sortedKeys {
            if let value = dictionary[key] {
                copy = copy.adding(key, value)
            }
        }
        return copy
    }

    /// Appends multiple `(key, value)` query pairs cleanly in order.
    @discardableResult
    public func adding(contentsOf pairs: [(String, String?)]) -> BlazeQueryBuilder {
        var copy = self
        for (key, value) in pairs {
            copy = copy.adding(key, value)
        }
        return copy
    }

    /// Appends repeated query entries (`key=v1&key=v2`) for an array of string values.
    @discardableResult
    public func addingArray(_ key: String, _ values: [String]) -> BlazeQueryBuilder {
        var copy = self
        for value in values {
            copy = copy.adding(key, value)
        }
        return copy
    }

    /// Appends repeated query entries for an array of `LosslessStringConvertible` values.
    @discardableResult
    public func addingArray<T: LosslessStringConvertible>(_ key: String, _ values: [T]) -> BlazeQueryBuilder {
        var copy = self
        for value in values {
            copy = copy.adding(key, String(value))
        }
        return copy
    }

    /// Merges another `BlazeQueryBuilder` into this builder.
    @discardableResult
    public func merging(_ other: BlazeQueryBuilder) -> BlazeQueryBuilder {
        var copy = self
        copy.pathSegments.append(contentsOf: other.pathSegments)
        copy.overriddenKeys.formUnion(other.overriddenKeys)
        if !other.overriddenKeys.isEmpty {
            copy.entries.removeAll { other.overriddenKeys.contains($0.key) }
        }
        for entry in other.entries {
            if let value = entry.value {
                copy = copy.adding(entry.key, value, dropEmptyValues: other.dropEmptyValues && self.dropEmptyValues)
            } else {
                copy = copy.addingFlag(entry.key)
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
        copy.entries.removeAll { $0.key == trimmedKey }
        return copy
    }

    /// Returns the normalized path segments appended via the builder.
    public var builtPathExtension: String {
        guard !pathSegments.isEmpty else { return "" }
        return pathSegments.joined(separator: "/")
    }

    /// Returns `URLQueryItem`s, deterministically sorted unless `sortKeys` is `false`.
    public var sortedQueryItems: [URLQueryItem] {
        guard sortKeys else {
            return entries.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        return entries
            .sorted {
                if $0.key != $1.key {
                    return $0.key < $1.key
                }
                return ($0.value ?? "") < ($1.value ?? "")
            }
            .map { URLQueryItem(name: $0.key, value: $0.value) }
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
    /// and non-overridden query parameters. Auto-encodes unescaped spaces and non-ASCII characters in `relativePath`
    /// while still rejecting malformed `%` escapes or invalid hosts/ports.
    public func buildURL(baseURL: URL, relativePath: String) throws -> URL {
        guard var baseComponents = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw BlazeError.invalidURL(baseURL.absoluteString)
        }
        let relativeComponents = try Self.parseRelativeComponents(relativePath)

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

        var merged = BlazeQueryBuilder(dropEmptyValues: dropEmptyValues, sortKeys: sortKeys)
        if let baseQueryItems = baseComponents.queryItems {
            for item in baseQueryItems where !overriddenKeys.contains(item.name) {
                merged = item.value == nil
                    ? merged.addingFlag(item.name)
                    : merged.adding(item.name, item.value, dropEmptyValues: dropEmptyValues)
            }
        }
        if let relativeQueryItems = relativeComponents.queryItems {
            for item in relativeQueryItems where !overriddenKeys.contains(item.name) {
                merged = item.value == nil
                    ? merged.addingFlag(item.name)
                    : merged.adding(item.name, item.value, dropEmptyValues: dropEmptyValues)
            }
        }
        merged = merged.merging(self)

        let items = merged.sortedQueryItems
        baseComponents.percentEncodedQuery = items.isEmpty ? nil : Self.percentEncodeQueryItems(items)

        return try Self.resolveValidatedURL(from: baseComponents)
    }

    internal static func resolveValidatedURL(from components: URLComponents) throws -> URL {
        guard let url = components.url else {
            throw BlazeError.invalidURL(components.string ?? "")
        }
        return url
    }

    internal static func resolveURL(from components: URLComponents, fallback: URL) -> URL {
        components.url ?? fallback
    }

    private static func parseRelativeComponents(_ relativePath: String) throws -> URLComponents {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("//") {
            throw BlazeError.invalidURL(relativePath)
        }
        if let direct = URLComponents(string: relativePath) {
            if direct.scheme != nil || direct.host != nil {
                throw BlazeError.invalidURL(relativePath)
            }
            return direct
        }
        // Reject malformed percent-encoding (e.g. trailing `%` or `%ZZ`) instead of silently double-encoding.
        guard !hasMalformedPercentEscape(relativePath) else {
            throw BlazeError.invalidURL(relativePath)
        }
        let sanitized = encodeUnescapedSpacesAndNonASCII(relativePath)
        guard let recovered = URLComponents(string: sanitized),
              recovered.scheme == nil,
              recovered.host == nil else {
            throw BlazeError.invalidURL(relativePath)
        }
        return recovered
    }

    private static func hasMalformedPercentEscape(_ string: String) -> Bool {
        let bytes = Array(string.utf8)
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x25 { // '%'
                guard i + 2 < bytes.count,
                      hexBytes.contains(bytes[i + 1]),
                      hexBytes.contains(bytes[i + 2]) else {
                    return true
                }
                i += 3
            } else {
                i += 1
            }
        }
        return false
    }

    private static func encodeUnescapedSpacesAndNonASCII(_ string: String) -> String {
        var result = ""
        result.reserveCapacity(string.utf8.count)
        for byte in string.utf8 {
            if byte == 0x20 || byte >= 0x80 {
                result.append(String(format: "%%%02X", byte))
            } else {
                result.append(Character(UnicodeScalar(byte)))
            }
        }
        return result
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
