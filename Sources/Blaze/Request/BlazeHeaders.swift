import Foundation

/// Case-insensitive HTTP header collection supporting both single-value replacement (`set`)
/// and repeated multi-value headers (`add`, e.g. `Set-Cookie`, `Link`), designed for strict
/// per-request isolation without cross-request header bleed.
public struct BlazeHeaders: Sendable, Equatable, Codable, ExpressibleByDictionaryLiteral {
    private var storage: [String: [Entry]]

    private struct Entry: Sendable, Equatable, Codable {
        let originalName: String
        var value: String
    }

    public init() {
        self.storage = [:]
    }

    public init(_ dictionary: [String: String]) {
        self.storage = [:]
        for (key, value) in dictionary {
            set(key, value: value)
        }
    }

    public init(dictionaryLiteral elements: (String, String)...) {
        self.storage = [:]
        for (key, value) in elements {
            add(key, value: value)
        }
    }

    public var isEmpty: Bool {
        storage.isEmpty
    }

    /// Number of distinct header names (case-insensitive).
    public var count: Int {
        storage.count
    }

    /// Total number of header entries including repeated names.
    public var totalEntryCount: Int {
        storage.values.reduce(0) { $0 + $1.count }
    }

    public subscript(name: String) -> String? {
        get {
            guard let entries = storage[name.lowercased()] else { return nil }
            if entries.count == 1 {
                return entries[0].value
            }
            return entries.map(\.value).joined(separator: ", ")
        }
        set {
            if let newValue {
                set(name, value: newValue)
            } else {
                remove(name)
            }
        }
    }

    /// Returns all values recorded for `name` (case-insensitive) in insertion order.
    public func values(for name: String) -> [String] {
        storage[name.lowercased()]?.map(\.value) ?? []
    }

    /// Sets or replaces all header values for `name` (case-insensitive).
    /// Drops empty names and strips CR/LF characters to prevent HTTP header injection.
    public mutating func set(_ name: String, value: String) {
        let safeName = Self.sanitizeName(name)
        guard !safeName.isEmpty else { return }
        let safeValue = Self.sanitizeValue(value)
        storage[safeName.lowercased()] = [Entry(originalName: safeName, value: safeValue)]
    }

    /// Appends a header value without overwriting existing entries for `name`.
    /// Drops empty names and strips CR/LF characters to prevent HTTP header injection.
    public mutating func add(_ name: String, value: String) {
        let safeName = Self.sanitizeName(name)
        guard !safeName.isEmpty else { return }
        let safeValue = Self.sanitizeValue(value)
        storage[safeName.lowercased(), default: []].append(
            Entry(originalName: safeName, value: safeValue)
        )
    }

    /// Removes a header (case-insensitive).
    public mutating func remove(_ name: String) {
        storage.removeValue(forKey: name.lowercased())
    }

    /// Returns a new `BlazeHeaders` with `other` overriding matching keys in `self`.
    public func merging(_ other: BlazeHeaders) -> BlazeHeaders {
        var copy = self
        for (lowercased, entries) in other.storage {
            copy.storage[lowercased] = entries
        }
        return copy
    }

    /// Returns a new `BlazeHeaders` with `other` setting values only for keys not already present in `self`.
    public func mergingDefaults(_ defaults: BlazeHeaders) -> BlazeHeaders {
        var copy = self
        for (lowercased, entries) in defaults.storage where copy.storage[lowercased] == nil {
            copy.storage[lowercased] = entries
        }
        return copy
    }

    /// Deterministically ordered header dictionary (comma-joined when repeated).
    public var dictionary: [String: String] {
        var result: [String: String] = [:]
        result.reserveCapacity(storage.count)
        for (_, entries) in storage {
            guard let first = entries.first else { continue }
            result[first.originalName] = entries.count == 1
                ? first.value
                : entries.map(\.value).joined(separator: ", ")
        }
        return result
    }

    /// Sorted `(name, value)` pairs for deterministic inspection and wire writing (preserving repeated keys).
    public var sortedPairs: [(name: String, value: String)] {
        let sortedKeys = storage.keys.sorted()
        var pairs: [(name: String, value: String)] = []
        for key in sortedKeys {
            if let entries = storage[key] {
                for entry in entries {
                    pairs.append((entry.originalName, entry.value))
                }
            }
        }
        return pairs
    }

    /// Applies isolated headers onto `urlRequest` using `setValue` for the first entry
    /// and `addValue` for subsequent repeated entries of the same header name.
    public func apply(to urlRequest: inout URLRequest) {
        var seen = Set<String>()
        for pair in sortedPairs {
            let lower = pair.name.lowercased()
            if seen.insert(lower).inserted {
                urlRequest.setValue(pair.value, forHTTPHeaderField: pair.name)
            } else {
                urlRequest.addValue(pair.value, forHTTPHeaderField: pair.name)
            }
        }
    }

    private static func sanitizeName(_ name: String) -> String {
        sanitizeValue(name).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func sanitizeValue(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\0", with: "")
    }
}
