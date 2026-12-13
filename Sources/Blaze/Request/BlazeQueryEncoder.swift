import Foundation

/// Encodes any `Encodable` model into a `BlazeQueryBuilder` (or `application/x-www-form-urlencoded` pairs)
/// with configurable array, boolean, key, and date strategies (matching Alamofire `URLEncodedFormParameterEncoder` ergonomics).
public struct BlazeQueryEncoder: Sendable {
    public enum ArrayEncoding: Sendable, Equatable {
        /// Encodes `[1, 2]` as `key[]=1&key[]=2`.
        case brackets
        /// Encodes `[1, 2]` as `key=1&key=2`.
        case noBrackets
        /// Encodes `[1, 2]` as `key=1,2`.
        case commaSeparated
    }

    public enum BoolEncoding: Sendable, Equatable {
        /// Encodes `true`/`false` as `"1"`/`"0"`.
        case numeric
        /// Encodes `true`/`false` as `"true"`/`"false"`.
        case literal
    }

    public enum SpaceEncoding: Sendable, Equatable {
        case percentEscaped
        case plus
    }

    public let arrayEncoding: ArrayEncoding
    public let boolEncoding: BoolEncoding
    public let keyEncodingStrategy: JSONEncoder.KeyEncodingStrategy
    public let dateEncodingStrategy: JSONEncoder.DateEncodingStrategy
    public let sortKeys: Bool
    public let dropEmptyValues: Bool

    public init(
        arrayEncoding: ArrayEncoding = .brackets,
        boolEncoding: BoolEncoding = .literal,
        keyEncodingStrategy: JSONEncoder.KeyEncodingStrategy = .useDefaultKeys,
        dateEncodingStrategy: JSONEncoder.DateEncodingStrategy = .iso8601,
        sortKeys: Bool = true,
        dropEmptyValues: Bool = true
    ) {
        self.arrayEncoding = arrayEncoding
        self.boolEncoding = boolEncoding
        self.keyEncodingStrategy = keyEncodingStrategy
        self.dateEncodingStrategy = dateEncodingStrategy
        self.sortKeys = sortKeys
        self.dropEmptyValues = dropEmptyValues
    }

    public func encodePairs<T: Encodable>(_ value: T) throws -> [(name: String, value: String)] {
        let jsonEncoder = JSONEncoder()
        jsonEncoder.keyEncodingStrategy = keyEncodingStrategy
        jsonEncoder.dateEncodingStrategy = dateEncodingStrategy
        let jsonData = try jsonEncoder.encode(value)
        let object = try JSONSerialization.jsonObject(with: jsonData, options: [.fragmentsAllowed])
        guard let dict = object as? [String: Any] else {
            throw BlazeError.encodingFailed("BlazeQueryEncoder requires an Encodable that serializes to a JSON object.")
        }
        var collected: [(name: String, value: String)] = []
        let keys = sortKeys ? dict.keys.sorted() : Array(dict.keys)
        for key in keys {
            guard let raw = dict[key] else { continue }
            appendComponents(fromKey: key, value: raw, into: &collected)
        }
        return collected
    }

    public func encodeBuilder<T: Encodable>(_ value: T) throws -> BlazeQueryBuilder {
        let pairs = try encodePairs(value)
        var builder = BlazeQueryBuilder(dropEmptyValues: dropEmptyValues, sortKeys: sortKeys)
        for pair in pairs {
            builder = builder.adding(pair.name, pair.value, dropEmptyValues: dropEmptyValues)
        }
        return builder
    }

    public func encodeFormData<T: Encodable>(_ value: T) throws -> Data {
        let pairs = try encodePairs(value)
        let encoder = BlazeFormURLEncodedBodyEncoder(
            dropEmptyValues: dropEmptyValues,
            sortKeys: sortKeys,
            keyEncodingStrategy: keyEncodingStrategy,
            dateEncodingStrategy: dateEncodingStrategy
        )
        return try encoder.encode(.formFields(pairs))
    }

    private func appendComponents(
        fromKey key: String,
        value: Any,
        into output: inout [(name: String, value: String)]
    ) {
        switch value {
        case let dictionary as [String: Any]:
            let nestedKeys = sortKeys ? dictionary.keys.sorted() : Array(dictionary.keys)
            for nestedKey in nestedKeys {
                if let nestedValue = dictionary[nestedKey] {
                    appendComponents(fromKey: "\(key)[\(nestedKey)]", value: nestedValue, into: &output)
                }
            }
        case let array as [Any]:
            switch arrayEncoding {
            case .brackets:
                for element in array {
                    appendComponents(fromKey: "\(key)[]", value: element, into: &output)
                }
            case .noBrackets:
                for element in array {
                    appendComponents(fromKey: key, value: element, into: &output)
                }
            case .commaSeparated:
                let scalars = array.compactMap { scalarString(for: $0) }
                if !scalars.isEmpty || !dropEmptyValues {
                    output.append((key, scalars.joined(separator: ",")))
                }
            }
        case is NSNull:
            break
        default:
            if let str = scalarString(for: value) {
                if dropEmptyValues && str.isEmpty { return }
                output.append((key, str))
            }
        }
    }

    private func scalarString(for value: Any) -> String? {
        switch value {
        case let str as String:
            return str
        case let num as NSNumber where CFGetTypeID(num) == CFBooleanGetTypeID():
            switch boolEncoding {
            case .numeric: return num.boolValue ? "1" : "0"
            case .literal: return num.boolValue ? "true" : "false"
            }
        case let decimal as NSDecimalNumber:
            return decimal.stringValue
        case let num as NSNumber:
            return num.stringValue
        default:
            return nil
        }
    }
}
