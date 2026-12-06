import Foundation

/// Case-insensitive HTTP header collection designed for strict per-request isolation.
///
/// Common client headers and per-request headers are merged into a fresh `BlazeHeaders` copy
/// for each `URLRequest` so headers from one request never leak into another.
public struct BlazeHeaders: Sendable, Equatable, ExpressibleByDictionaryLiteral {
    private var storage: [String: Entry]

    private struct Entry: Sendable, Equatable {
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
            set(key, value: value)
        }
    }

    public var isEmpty: Bool {
        storage.isEmpty
    }

    public var count: Int {
        storage.count
    }

    public subscript(name: String) -> String? {
        get { storage[name.lowercased()]?.value }
        set {
            if let newValue {
                set(name, value: newValue)
            } else {
                remove(name)
            }
        }
    }

    /// Sets or replaces a header value (case-insensitive by name). Drops empty names.
    public mutating func set(_ name: String, value: String) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }
        storage[trimmedName.lowercased()] = Entry(originalName: trimmedName, value: value)
    }

    /// Removes a header (case-insensitive).
    public mutating func remove(_ name: String) {
        storage.removeValue(forKey: name.lowercased())
    }

    /// Returns a new `BlazeHeaders` with `other` overriding matching keys in `self`.
    public func merging(_ other: BlazeHeaders) -> BlazeHeaders {
        var copy = self
        for (_, entry) in other.storage {
            copy.set(entry.originalName, value: entry.value)
        }
        return copy
    }

    /// Returns a new `BlazeHeaders` with `other` setting values only for keys not already present in `self`.
    public func mergingDefaults(_ defaults: BlazeHeaders) -> BlazeHeaders {
        var copy = self
        for (lowercased, entry) in defaults.storage where copy.storage[lowercased] == nil {
            copy.storage[lowercased] = entry
        }
        return copy
    }

    /// Deterministically ordered header dictionary.
    public var dictionary: [String: String] {
        var result: [String: String] = [:]
        result.reserveCapacity(storage.count)
        for (_, entry) in storage {
            result[entry.originalName] = entry.value
        }
        return result
    }

    /// Sorted `(name, value)` pairs for deterministic inspection and wire writing.
    public var sortedPairs: [(name: String, value: String)] {
        storage.values
            .map { ($0.originalName, $0.value) }
            .sorted { $0.name.lowercased() < $1.name.lowercased() }
    }
}
