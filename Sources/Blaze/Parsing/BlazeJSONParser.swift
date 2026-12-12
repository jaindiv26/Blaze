import Foundation
@preconcurrency import ZippyJSON

/// Thread-safe `Sendable` wrapper for `DateFormatter` configuration used during JSON decoding.
public final class BlazeDateFormatterBox: @unchecked Sendable {
    private let templateLock: BlazeLock<DateFormatter>

    public init(_ formatter: DateFormatter) {
        let initial = (formatter.copy() as? DateFormatter) ?? formatter
        self.templateLock = BlazeLock(initial)
    }

    public func makeFormatter() -> DateFormatter {
        templateLock.withLock { template in
            (template.copy() as? DateFormatter) ?? template
        }
    }
}

/// Sendable key decoding strategy bridged cleanly to both `ZippyJSONDecoder` and `Foundation.JSONDecoder`.
public enum BlazeKeyDecodingStrategy: Sendable {
    case useDefaultKeys
    case convertFromSnakeCase
    case custom(@Sendable ([any CodingKey]) -> any CodingKey)
}

/// Sendable date decoding strategy bridged cleanly to both `ZippyJSONDecoder` and `Foundation.JSONDecoder`.
public enum BlazeDateDecodingStrategy: Sendable {
    case deferredToDate
    case secondsSince1970
    case millisecondsSince1970
    case iso8601
    case formatted(BlazeDateFormatterBox)
    case custom(@Sendable (any Decoder) throws -> Date)
}

/// Strategy configuration for JSON decoding in Blaze.
public struct BlazeJSONDecodingOptions: Sendable {
    public var keyDecodingStrategy: BlazeKeyDecodingStrategy
    public var dateDecodingStrategy: BlazeDateDecodingStrategy

    public init(
        keyDecodingStrategy: BlazeKeyDecodingStrategy = .useDefaultKeys,
        dateDecodingStrategy: BlazeDateDecodingStrategy = .iso8601
    ) {
        self.keyDecodingStrategy = keyDecodingStrategy
        self.dateDecodingStrategy = dateDecodingStrategy
    }

    public static let `default` = BlazeJSONDecodingOptions()

    internal var cacheKeyToken: String {
        let keyPart: String
        switch keyDecodingStrategy {
        case .useDefaultKeys:
            keyPart = "kdef"
        case .convertFromSnakeCase:
            keyPart = "ksnake"
        case .custom:
            keyPart = "kcustom"
        }

        let datePart: String
        switch dateDecodingStrategy {
        case .deferredToDate:
            datePart = "ddef"
        case .secondsSince1970:
            datePart = "ds"
        case .millisecondsSince1970:
            datePart = "dms"
        case .iso8601:
            datePart = "diso"
        case .formatted(let box):
            datePart = "dfmt:\(ObjectIdentifier(box))"
        case .custom:
            datePart = "dcustom"
        }

        return "\(keyPart):\(datePart)"
    }
}

/// Toggleable JSON decoder choosing between native iOS 17+ `Foundation.JSONDecoder` (default)
/// and optional `ZippyJSONDecoder`.
public struct BlazeJSONParser: BlazeJSONDecoding, Sendable {
    public static let defaultUseZippyJSON = false
    private static let maxPooledKeys = 16

    private enum StandardPoolKey: Hashable, Sendable {
        enum KeyMode: Hashable, Sendable { case useDefaultKeys, convertFromSnakeCase }
        enum DateMode: Hashable, Sendable {
            case deferredToDate
            case secondsSince1970
            case millisecondsSince1970
            case iso8601
            case formatted(ObjectIdentifier)
        }

        case config(KeyMode, DateMode)

        init?(_ options: BlazeJSONDecodingOptions) {
            let keyMode: KeyMode
            switch options.keyDecodingStrategy {
            case .useDefaultKeys: keyMode = .useDefaultKeys
            case .convertFromSnakeCase: keyMode = .convertFromSnakeCase
            case .custom: return nil
            }
            let dateMode: DateMode
            switch options.dateDecodingStrategy {
            case .deferredToDate: dateMode = .deferredToDate
            case .secondsSince1970: dateMode = .secondsSince1970
            case .millisecondsSince1970: dateMode = .millisecondsSince1970
            case .iso8601: dateMode = .iso8601
            case .formatted(let box): dateMode = .formatted(ObjectIdentifier(box))
            case .custom: return nil
            }
            self = .config(keyMode, dateMode)
        }
    }

    private struct PoolState: @unchecked Sendable {
        var buckets: [StandardPoolKey: [JSONDecoder]] = [:]
        var keyOrder: [StandardPoolKey] = []
    }

    private struct ZippyPoolState: @unchecked Sendable {
        var buckets: [StandardPoolKey: [ZippyJSONDecoder]] = [:]
        var keyOrder: [StandardPoolKey] = []
    }

    private static let standardDecoderPool = BlazeLock<PoolState>(PoolState())
    private static let zippyDecoderPool = BlazeLock<ZippyPoolState>(ZippyPoolState())

    public let useZippyJSON: Bool
    public let options: BlazeJSONDecodingOptions

    public init(
        useZippyJSON: Bool = BlazeJSONParser.defaultUseZippyJSON,
        options: BlazeJSONDecodingOptions = .default
    ) {
        self.useZippyJSON = useZippyJSON
        self.options = options
    }

    /// Returns a copy configured with per-request decoding options.
    public func with(options: BlazeJSONDecodingOptions) -> BlazeJSONParser {
        BlazeJSONParser(useZippyJSON: useZippyJSON, options: options)
    }

    public func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        if let empty = BlazeEmptyResponse() as? T, data.isEmpty {
            return empty
        }
        if let rawData = data as? T {
            return rawData
        }
        if data.isEmpty {
            throw BlazeError.decodingFailed("Cannot decode \(T.self) from empty response body.")
        }

        do {
            if useZippyJSON {
                if let poolKey = StandardPoolKey(options) {
                    let decoder: ZippyJSONDecoder = Self.zippyDecoderPool.withLock { pool in
                        if var list = pool.buckets[poolKey], let popped = list.popLast() {
                            pool.buckets[poolKey] = list
                            return popped
                        }
                        let created = ZippyJSONDecoder()
                        created.keyDecodingStrategy = Self.zippyKeyStrategy(options.keyDecodingStrategy)
                        created.dateDecodingStrategy = Self.zippyDateStrategy(options.dateDecodingStrategy)
                        return created
                    }
                    defer {
                        Self.zippyDecoderPool.withLock { pool in
                            if pool.buckets[poolKey] == nil {
                                if pool.buckets.count >= Self.maxPooledKeys, !pool.keyOrder.isEmpty {
                                    let evicted = pool.keyOrder.removeFirst()
                                    pool.buckets.removeValue(forKey: evicted)
                                }
                                pool.keyOrder.append(poolKey)
                            }
                            var list = pool.buckets[poolKey, default: []]
                            if list.count < 4 {
                                list.append(decoder)
                                pool.buckets[poolKey] = list
                            }
                        }
                    }
                    return try decoder.decode(type, from: data)
                } else {
                    let decoder = ZippyJSONDecoder()
                    decoder.keyDecodingStrategy = Self.zippyKeyStrategy(options.keyDecodingStrategy)
                    decoder.dateDecodingStrategy = Self.zippyDateStrategy(options.dateDecodingStrategy)
                    return try decoder.decode(type, from: data)
                }
            } else if let poolKey = StandardPoolKey(options) {
                let decoder: JSONDecoder = Self.standardDecoderPool.withLock { pool in
                    if var list = pool.buckets[poolKey], let popped = list.popLast() {
                        pool.buckets[poolKey] = list
                        return popped
                    }
                    let created = JSONDecoder()
                    created.keyDecodingStrategy = Self.standardKeyStrategy(options.keyDecodingStrategy)
                    created.dateDecodingStrategy = Self.standardDateStrategy(options.dateDecodingStrategy)
                    return created
                }
                defer {
                    Self.standardDecoderPool.withLock { pool in
                        if pool.buckets[poolKey] == nil {
                            if pool.buckets.count >= Self.maxPooledKeys, !pool.keyOrder.isEmpty {
                                let evicted = pool.keyOrder.removeFirst()
                                pool.buckets.removeValue(forKey: evicted)
                            }
                            pool.keyOrder.append(poolKey)
                        }
                        var list = pool.buckets[poolKey, default: []]
                        if list.count < 4 {
                            list.append(decoder)
                            pool.buckets[poolKey] = list
                        }
                    }
                }
                return try decoder.decode(type, from: data)
            } else {
                let decoder = JSONDecoder()
                decoder.keyDecodingStrategy = Self.standardKeyStrategy(options.keyDecodingStrategy)
                decoder.dateDecodingStrategy = Self.standardDateStrategy(options.dateDecodingStrategy)
                return try decoder.decode(type, from: data)
            }
        } catch let decodingError as DecodingError {
            throw BlazeError.decodingFailed(BlazeError.describeDecodingError(decodingError))
        } catch {
            throw BlazeError.decodingFailed(error.localizedDescription)
        }
    }

    private static func zippyKeyStrategy(
        _ strategy: BlazeKeyDecodingStrategy
    ) -> ZippyJSONDecoder.KeyDecodingStrategy {
        switch strategy {
        case .useDefaultKeys:
            return .useDefaultKeys
        case .convertFromSnakeCase:
            return .convertFromSnakeCase
        case .custom(let converter):
            return .custom(converter)
        }
    }

    private static func zippyDateStrategy(
        _ strategy: BlazeDateDecodingStrategy
    ) -> ZippyJSONDecoder.DateDecodingStrategy {
        switch strategy {
        case .deferredToDate:
            return .deferredToDate
        case .secondsSince1970:
            return .secondsSince1970
        case .millisecondsSince1970:
            return .millisecondsSince1970
        case .iso8601:
            return .iso8601
        case .formatted(let box):
            return .formatted(box.makeFormatter())
        case .custom(let block):
            return .custom(block)
        }
    }

    private static func standardKeyStrategy(
        _ strategy: BlazeKeyDecodingStrategy
    ) -> JSONDecoder.KeyDecodingStrategy {
        switch strategy {
        case .useDefaultKeys:
            return .useDefaultKeys
        case .convertFromSnakeCase:
            return .convertFromSnakeCase
        case .custom(let converter):
            return .custom(converter)
        }
    }

    private static func standardDateStrategy(
        _ strategy: BlazeDateDecodingStrategy
    ) -> JSONDecoder.DateDecodingStrategy {
        switch strategy {
        case .deferredToDate:
            return .deferredToDate
        case .secondsSince1970:
            return .secondsSince1970
        case .millisecondsSince1970:
            return .millisecondsSince1970
        case .iso8601:
            return .iso8601
        case .formatted(let box):
            return .formatted(box.makeFormatter())
        case .custom(let block):
            return .custom(block)
        }
    }
}
