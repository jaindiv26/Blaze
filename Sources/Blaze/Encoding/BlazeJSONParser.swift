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

/// Sendable `Data` decoding strategy bridged cleanly to both `ZippyJSONDecoder` and `Foundation.JSONDecoder`.
public enum BlazeDataDecodingStrategy: Sendable {
    case deferredToData
    case base64
    case custom(@Sendable (any Decoder) throws -> Data)
}

/// Sendable non-conforming floating-point decoding strategy bridged cleanly to both `ZippyJSONDecoder` and `Foundation.JSONDecoder`.
public enum BlazeNonConformingFloatDecodingStrategy: Sendable, Hashable {
    case `throw`
    case convertFromString(positiveInfinity: String, negativeInfinity: String, nan: String)
}

/// Strategy configuration for JSON decoding in Blaze.
public struct BlazeJSONDecodingOptions: Sendable {
    public var keyDecodingStrategy: BlazeKeyDecodingStrategy
    public var dateDecodingStrategy: BlazeDateDecodingStrategy
    public var dataDecodingStrategy: BlazeDataDecodingStrategy
    public var nonConformingFloatDecodingStrategy: BlazeNonConformingFloatDecodingStrategy
    public var userInfo: [CodingUserInfoKey: any Sendable]
    /// Uses `Foundation.JSONDecoder.allowsJSON5` when `true` (automatically bypassing `ZippyJSONDecoder`).
    public var allowsJSON5: Bool

    public init(
        keyDecodingStrategy: BlazeKeyDecodingStrategy = .useDefaultKeys,
        dateDecodingStrategy: BlazeDateDecodingStrategy = .iso8601,
        dataDecodingStrategy: BlazeDataDecodingStrategy = .base64,
        nonConformingFloatDecodingStrategy: BlazeNonConformingFloatDecodingStrategy = .throw,
        userInfo: [CodingUserInfoKey: any Sendable] = [:],
        allowsJSON5: Bool = false
    ) {
        self.keyDecodingStrategy = keyDecodingStrategy
        self.dateDecodingStrategy = dateDecodingStrategy
        self.dataDecodingStrategy = dataDecodingStrategy
        self.nonConformingFloatDecodingStrategy = nonConformingFloatDecodingStrategy
        self.userInfo = userInfo
        self.allowsJSON5 = allowsJSON5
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

        let dataPart: String
        switch dataDecodingStrategy {
        case .deferredToData:
            dataPart = "datadef"
        case .base64:
            dataPart = "datab64"
        case .custom:
            dataPart = "datacustom"
        }

        let floatPart: String
        switch nonConformingFloatDecodingStrategy {
        case .throw:
            floatPart = "fthrow"
        case .convertFromString(let posInf, let negInf, let nan):
            floatPart = "fstr:\(posInf),\(negInf),\(nan)"
        }

        let json5Part = allowsJSON5 ? "j5" : "jstd"
        let userInfoPart: String
        if userInfo.isEmpty {
            userInfoPart = "u0"
        } else {
            let sorted = userInfo
                .sorted { $0.key.rawValue < $1.key.rawValue }
                .map { "\($0.key.rawValue)=\(String(describing: $0.value))" }
                .joined(separator: ",")
            userInfoPart = "u:\(sorted)"
        }

        return "\(keyPart):\(datePart):\(dataPart):\(floatPart):\(json5Part):\(userInfoPart)"
    }
}

/// Toggleable JSON decoder defaulting to `ZippyJSONDecoder` (`defaultUseZippyJSON == true`),
/// with optional fallback to `Foundation.JSONDecoder` (or automatically when `allowsJSON5 == true`).
public struct BlazeJSONParser: BlazeJSONOptionsConfigurable, Sendable {
    public static let defaultUseZippyJSON = true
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
        enum DataMode: Hashable, Sendable { case deferredToData, base64 }

        case config(KeyMode, DateMode, DataMode, BlazeNonConformingFloatDecodingStrategy, Bool)

        init?(_ options: BlazeJSONDecodingOptions) {
            guard options.userInfo.isEmpty else { return nil }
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
            let dataMode: DataMode
            switch options.dataDecodingStrategy {
            case .deferredToData: dataMode = .deferredToData
            case .base64: dataMode = .base64
            case .custom: return nil
            }
            self = .config(keyMode, dateMode, dataMode, options.nonConformingFloatDecodingStrategy, options.allowsJSON5)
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

    public func configured(with options: BlazeJSONDecodingOptions) -> any BlazeJSONDecoding {
        with(options: options)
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
            if useZippyJSON && !options.allowsJSON5 {
                if let poolKey = StandardPoolKey(options) {
                    let decoder: ZippyJSONDecoder = Self.zippyDecoderPool.withLock { pool in
                        if var list = pool.buckets[poolKey], let popped = list.popLast() {
                            pool.buckets[poolKey] = list
                            return popped
                        }
                        return Self.makeZippyDecoder(options: options)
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
                    let decoder = Self.makeZippyDecoder(options: options)
                    return try decoder.decode(type, from: data)
                }
            } else if let poolKey = StandardPoolKey(options) {
                let decoder: JSONDecoder = Self.standardDecoderPool.withLock { pool in
                    if var list = pool.buckets[poolKey], let popped = list.popLast() {
                        pool.buckets[poolKey] = list
                        return popped
                    }
                    return Self.makeStandardDecoder(options: options)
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
                let decoder = Self.makeStandardDecoder(options: options)
                return try decoder.decode(type, from: data)
            }
        } catch let decodingError as DecodingError {
            throw BlazeError.decodingFailed(BlazeError.describeDecodingError(decodingError))
        } catch {
            throw BlazeError.decodingFailed(error.localizedDescription)
        }
    }

    private static func makeZippyDecoder(options: BlazeJSONDecodingOptions) -> ZippyJSONDecoder {
        let decoder = ZippyJSONDecoder()
        decoder.keyDecodingStrategy = zippyKeyStrategy(options.keyDecodingStrategy)
        decoder.dateDecodingStrategy = zippyDateStrategy(options.dateDecodingStrategy)
        decoder.dataDecodingStrategy = zippyDataStrategy(options.dataDecodingStrategy)
        decoder.nonConformingFloatDecodingStrategy = zippyFloatStrategy(options.nonConformingFloatDecodingStrategy)
        if !options.userInfo.isEmpty {
            decoder.userInfo = foundationUserInfo(options.userInfo)
        }
        return decoder
    }

    private static func makeStandardDecoder(options: BlazeJSONDecodingOptions) -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = standardKeyStrategy(options.keyDecodingStrategy)
        decoder.dateDecodingStrategy = standardDateStrategy(options.dateDecodingStrategy)
        decoder.dataDecodingStrategy = standardDataStrategy(options.dataDecodingStrategy)
        decoder.nonConformingFloatDecodingStrategy = standardFloatStrategy(options.nonConformingFloatDecodingStrategy)
        decoder.allowsJSON5 = options.allowsJSON5
        if !options.userInfo.isEmpty {
            decoder.userInfo = options.userInfo
        }
        return decoder
    }

    private static func foundationUserInfo(_ userInfo: [CodingUserInfoKey: any Sendable]) -> [CodingUserInfoKey: Any] {
        var result: [CodingUserInfoKey: Any] = [:]
        result.reserveCapacity(userInfo.count)
        for (key, value) in userInfo {
            result[key] = value
        }
        return result
    }

    private static func zippyDataStrategy(
        _ strategy: BlazeDataDecodingStrategy
    ) -> ZippyJSONDecoder.DataDecodingStrategy {
        switch strategy {
        case .deferredToData:
            return .deferredToData
        case .base64:
            return .base64
        case .custom(let block):
            return .custom(block)
        }
    }

    private static func zippyFloatStrategy(
        _ strategy: BlazeNonConformingFloatDecodingStrategy
    ) -> ZippyJSONDecoder.NonConformingFloatDecodingStrategy {
        switch strategy {
        case .throw:
            return .throw
        case .convertFromString(let posInf, let negInf, let nan):
            return .convertFromString(positiveInfinity: posInf, negativeInfinity: negInf, nan: nan)
        }
    }

    private static func standardDataStrategy(
        _ strategy: BlazeDataDecodingStrategy
    ) -> JSONDecoder.DataDecodingStrategy {
        switch strategy {
        case .deferredToData:
            return .deferredToData
        case .base64:
            return .base64
        case .custom(let block):
            return .custom(block)
        }
    }

    private static func standardFloatStrategy(
        _ strategy: BlazeNonConformingFloatDecodingStrategy
    ) -> JSONDecoder.NonConformingFloatDecodingStrategy {
        switch strategy {
        case .throw:
            return .throw
        case .convertFromString(let posInf, let negInf, let nan):
            return .convertFromString(positiveInfinity: posInf, negativeInfinity: negInf, nan: nan)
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
