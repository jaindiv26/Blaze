import Foundation

/// Transfer progress emitted during request body uploads or downloads.
public struct BlazeTransferProgress: Sendable, Equatable {
    public let bytesTransferred: Int64
    public let totalBytesExpected: Int64
    public var fractionCompleted: Double {
        guard totalBytesExpected > 0 else { return 0 }
        return min(max(Double(bytesTransferred) / Double(totalBytesExpected), 0), 1)
    }

    public init(bytesTransferred: Int64, totalBytesExpected: Int64) {
        self.bytesTransferred = bytesTransferred
        self.totalBytesExpected = totalBytesExpected
    }
}

/// Represents the encoded HTTP payload ready to attach to a `URLRequest`.
public struct BlazeEncodedBody: Sendable, Equatable {
    public let data: Data
    public let contentTypeHeader: String

    public init(data: Data, contentTypeHeader: String) {
        self.data = data
        self.contentTypeHeader = contentTypeHeader
    }
}

/// Extensible encoder protocol allowing requests to use JSON, Form URL encoding,
/// Multipart Form Data, or any custom encoding type.
public protocol BlazeBodyEncoder: Sendable {
    var contentTypeHeader: String { get }
    func encode(_ body: BlazeRequestBody) throws -> Data
}

/// Protocol for multipart body encoders capable of streaming directly to temporary files
/// to avoid loading large attachments into memory.
public protocol BlazeMultipartBodyEncoding: BlazeBodyEncoder {
    func encodeToTemporaryFile(_ body: BlazeRequestBody) throws -> URL
    func encodeToTemporaryFile(_ body: BlazeRequestBody, filenamePrefix: String) throws -> URL
}

public extension BlazeMultipartBodyEncoding {
    func encodeToTemporaryFile(_ body: BlazeRequestBody, filenamePrefix: String) throws -> URL {
        try encodeToTemporaryFile(body)
    }
}

/// Type-safe container of request body payloads supported across standard and custom encoders.
public enum BlazeRequestBody: Sendable {
    case encodable(any Encodable & Sendable)
    case jsonObject([String: BlazeJSONValue])
    case formFields([(name: String, value: String)])
    case multipartParts([BlazeMultipartPart])
    case text(String)
    case data(Data)
    case fileURL(URL)

    internal func estimatedDiskPayloadSize() -> Int? {
        switch self {
        case .fileURL(let url):
            return (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        case .multipartParts(let parts):
            var total = 0
            for part in parts {
                switch part.source {
                case .data(let d):
                    total += d.count
                case .fileURL(let url):
                    if let sz = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                        total += sz
                    }
                }
            }
            return total
        case .data(let raw):
            return raw.count
        case .text(let s):
            return s.utf8.count
        case .encodable, .jsonObject, .formFields:
            return nil
        }
    }
}

/// Sendable JSON value tree for untyped dictionary payloads.
public enum BlazeJSONValue: Sendable, Encodable, Equatable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([BlazeJSONValue])
    case object([String: BlazeJSONValue])
    case null

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let v): try container.encode(v)
        case .int(let v): try container.encode(v)
        case .double(let v): try container.encode(v)
        case .bool(let v): try container.encode(v)
        case .array(let v): try container.encode(v)
        case .object(let v): try container.encode(v)
        case .null: try container.encodeNil()
        }
    }
}

/// Single part in a `multipart/form-data` request supporting in-memory `Data` or file-URL sources.
public struct BlazeMultipartPart: Sendable, Equatable {
    public enum Source: Sendable, Equatable {
        case data(Data)
        case fileURL(URL)
    }

    public let name: String
    public let filename: String?
    public let mimeType: String?
    public let source: Source
    public let additionalHeaders: BlazeHeaders

    public var data: Data? {
        if case .data(let d) = source { return d }
        return nil
    }

    public init(
        name: String,
        filename: String? = nil,
        mimeType: String? = nil,
        data: Data,
        additionalHeaders: BlazeHeaders = BlazeHeaders()
    ) {
        self.name = name
        self.filename = filename
        self.mimeType = mimeType
        self.source = .data(data)
        self.additionalHeaders = additionalHeaders
    }

    public init(
        name: String,
        filename: String? = nil,
        mimeType: String? = nil,
        fileURL: URL,
        additionalHeaders: BlazeHeaders = BlazeHeaders()
    ) {
        self.name = name
        self.filename = filename ?? fileURL.lastPathComponent
        self.mimeType = mimeType
        self.source = .fileURL(fileURL)
        self.additionalHeaders = additionalHeaders
    }
}

/// Per-request content type & encoding selector.
public enum BlazeContentType: Sendable {
    case json
    case formURLEncoded
    case multipartFormData(boundary: String = "Blaze-\(UUID().uuidString)")
    case plainText
    case octetStream
    case custom(encoder: any BlazeBodyEncoder)

    public var headerValue: String {
        switch self {
        case .json:
            return "application/json; charset=utf-8"
        case .formURLEncoded:
            return "application/x-www-form-urlencoded; charset=utf-8"
        case .multipartFormData(let boundary):
            return "multipart/form-data; boundary=\(boundary)"
        case .plainText:
            return "text/plain; charset=utf-8"
        case .octetStream:
            return "application/octet-stream"
        case .custom(let encoder):
            return encoder.contentTypeHeader
        }
    }

    public func makeEncoder() -> any BlazeBodyEncoder {
        switch self {
        case .json:
            return BlazeJSONBodyEncoder()
        case .formURLEncoded:
            return BlazeFormURLEncodedBodyEncoder()
        case .multipartFormData(let boundary):
            return BlazeMultipartBodyEncoder(boundary: boundary)
        case .plainText:
            return BlazePlainTextBodyEncoder()
        case .octetStream:
            return BlazeRawDataBodyEncoder()
        case .custom(let encoder):
            return encoder
        }
    }
}

// MARK: - Built-in Body Encoders

public struct BlazeJSONBodyEncoder: BlazeBodyEncoder {
    public let contentTypeHeader = "application/json; charset=utf-8"
    private let keyEncodingStrategy: JSONEncoder.KeyEncodingStrategy
    private let dateEncodingStrategy: JSONEncoder.DateEncodingStrategy
    public let sortKeys: Bool

    public init(
        keyEncodingStrategy: JSONEncoder.KeyEncodingStrategy = .useDefaultKeys,
        dateEncodingStrategy: JSONEncoder.DateEncodingStrategy = .iso8601,
        sortKeys: Bool = false
    ) {
        self.keyEncodingStrategy = keyEncodingStrategy
        self.dateEncodingStrategy = dateEncodingStrategy
        self.sortKeys = sortKeys
    }

    public func encode(_ body: BlazeRequestBody) throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = keyEncodingStrategy
        encoder.dateEncodingStrategy = dateEncodingStrategy

        switch body {
        case .encodable(let encodable):
            if sortKeys {
                encoder.outputFormatting = [.sortedKeys]
            }
            return try encoder.encode(AnyEncodableBox(encodable))
        case .jsonObject(let object):
            encoder.outputFormatting = [.sortedKeys]
            return try encoder.encode(object)
        case .formFields(let fields):
            encoder.outputFormatting = [.sortedKeys]
            let dict = Dictionary(fields.map { ($0.name, $0.value) }, uniquingKeysWith: { _, new in new })
            return try encoder.encode(dict)
        case .text(let string):
            return Data(string.utf8)
        case .data(let raw):
            return raw
        case .fileURL(let url):
            return try Data(contentsOf: url)
        case .multipartParts:
            throw BlazeError.encodingFailed("Multipart parts cannot be encoded with JSON encoder.")
        }
    }
}

public struct BlazeFormURLEncodedBodyEncoder: BlazeBodyEncoder {
    public let contentTypeHeader = "application/x-www-form-urlencoded; charset=utf-8"
    private static let asciiFormUnreservedBytes = Set(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._*".utf8
    )

    public let dropEmptyValues: Bool
    public let sortKeys: Bool
    private let keyEncodingStrategy: JSONEncoder.KeyEncodingStrategy
    private let dateEncodingStrategy: JSONEncoder.DateEncodingStrategy

    public init() {
        self.dropEmptyValues = true
        self.sortKeys = true
        self.keyEncodingStrategy = .useDefaultKeys
        self.dateEncodingStrategy = .iso8601
    }

    public init(
        dropEmptyValues: Bool = true,
        sortKeys: Bool = true,
        keyEncodingStrategy: JSONEncoder.KeyEncodingStrategy = .useDefaultKeys,
        dateEncodingStrategy: JSONEncoder.DateEncodingStrategy = .iso8601
    ) {
        self.dropEmptyValues = dropEmptyValues
        self.sortKeys = sortKeys
        self.keyEncodingStrategy = keyEncodingStrategy
        self.dateEncodingStrategy = dateEncodingStrategy
    }

    public func encode(_ body: BlazeRequestBody) throws -> Data {
        let pairs: [(String, String)]
        switch body {
        case .formFields(let fields):
            pairs = fields.filter { field in
                guard !field.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
                if dropEmptyValues {
                    return !field.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                return true
            }
        case .jsonObject(let obj):
            let nestedEncoder = JSONEncoder()
            nestedEncoder.outputFormatting = [.sortedKeys]
            pairs = try obj.compactMap { key, val -> (String, String)? in
                guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                let resolved: String?
                switch val {
                case .string(let s):
                    resolved = s
                case .int(let i):
                    resolved = String(i)
                case .double(let d):
                    resolved = String(d)
                case .bool(let b):
                    resolved = b ? "true" : "false"
                case .array, .object:
                    let json = try nestedEncoder.encode(val)
                    resolved = String(decoding: json, as: UTF8.self)
                case .null:
                    resolved = nil
                }
                guard let valueString = resolved else { return nil }
                if dropEmptyValues && valueString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return nil
                }
                return (key, valueString)
            }
        case .encodable(let value):
            let jsonEncoder = JSONEncoder()
            jsonEncoder.keyEncodingStrategy = keyEncodingStrategy
            jsonEncoder.dateEncodingStrategy = dateEncodingStrategy
            let jsonData = try jsonEncoder.encode(AnyEncodableBox(value))
            let object = try JSONSerialization.jsonObject(with: jsonData)
            guard let dict = object as? [String: Any] else {
                throw BlazeError.encodingFailed("Encodable value did not serialize to a top-level dictionary for form encoding.")
            }
            pairs = try dict.compactMap { key, raw in
                let stringVal: String?
                switch raw {
                case let s as String:
                    stringVal = s
                case let b as NSNumber where CFGetTypeID(b) == CFBooleanGetTypeID():
                    stringVal = b.boolValue ? "true" : "false"
                case let d as NSDecimalNumber:
                    stringVal = d.stringValue
                case let n as NSNumber:
                    stringVal = n.stringValue
                case is NSNull:
                    stringVal = nil
                default:
                    let nested = try JSONSerialization.data(withJSONObject: raw, options: [.sortedKeys])
                    stringVal = String(decoding: nested, as: UTF8.self)
                }
                guard let resolved = stringVal,
                      !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return nil
                }
                if dropEmptyValues && resolved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return nil
                }
                return (key, resolved)
            }
        case .text(let string):
            return Data(string.utf8)
        case .data(let raw):
            return raw
        case .fileURL(let url):
            return try Data(contentsOf: url)
        case .multipartParts:
            throw BlazeError.encodingFailed("Multipart parts cannot be encoded as form-urlencoded.")
        }

        let orderedPairs = sortKeys
            ? pairs.sorted { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0 }
            : pairs
        let encoded = orderedPairs.map { key, value in
            "\(Self.formEscape(key))=\(Self.formEscape(value))"
        }.joined(separator: "&")
        return Data(encoded.utf8)
    }

    private static func formEscape(_ string: String) -> String {
        var result = ""
        result.reserveCapacity(string.utf8.count)
        for byte in string.utf8 {
            if byte == 0x20 {
                result.append("+")
            } else if asciiFormUnreservedBytes.contains(byte) {
                result.append(Character(UnicodeScalar(byte)))
            } else {
                result.append(String(format: "%%%02X", byte))
            }
        }
        return result
    }
}

public struct BlazeMultipartBodyEncoder: BlazeMultipartBodyEncoding {
    public let boundary: String
    public var contentTypeHeader: String { "multipart/form-data; boundary=\(boundary)" }

    public init(boundary: String = "Blaze-\(UUID().uuidString)") {
        self.boundary = boundary
    }

    public func encode(_ body: BlazeRequestBody) throws -> Data {
        let parts = try extractParts(from: body)
        var output = Data()
        let lineBreak = "\r\n"
        for part in parts {
            output.append(headerData(for: part))
            switch part.source {
            case .data(let raw):
                output.append(raw)
            case .fileURL(let url):
                do {
                    output.append(try Data(contentsOf: url))
                } catch {
                    throw BlazeError.encodingFailed("Failed to read multipart file '\(url.lastPathComponent)': \(error.localizedDescription)")
                }
            }
            output.append(Data(lineBreak.utf8))
        }
        output.append(Data("--\(boundary)--\(lineBreak)".utf8))
        return output
    }

    /// Streams multipart sections and `.fileURL` contents in 64 KB chunks directly to a temporary file
    /// for memory-safe `URLSession.uploadTask(with:fromFile:)` uploads.
    public func encodeToTemporaryFile(_ body: BlazeRequestBody) throws -> URL {
        try encodeToTemporaryFile(body, filenamePrefix: "blaze-upload-")
    }

    public func encodeToTemporaryFile(_ body: BlazeRequestBody, filenamePrefix: String) throws -> URL {
        let parts = try extractParts(from: body)
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(filenamePrefix)\(UUID().uuidString).multipart")
        FileManager.default.createFile(atPath: tempURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: tempURL)
        var completed = false
        defer {
            try? handle.close()
            if !completed {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }

        let lineBreakData = Data("\r\n".utf8)
        let chunkSize = 64 * 1024
        for part in parts {
            try Task.checkCancellation()
            try handle.write(contentsOf: headerData(for: part))
            switch part.source {
            case .data(let raw):
                try handle.write(contentsOf: raw)
            case .fileURL(let url):
                let sourceHandle: FileHandle
                do {
                    sourceHandle = try FileHandle(forReadingFrom: url)
                } catch {
                    throw BlazeError.encodingFailed("Unable to open multipart file '\(url.lastPathComponent)': \(error.localizedDescription)")
                }
                defer { try? sourceHandle.close() }
                while true {
                    try Task.checkCancellation()
                    let chunk: Data?
                    do {
                        chunk = try sourceHandle.read(upToCount: chunkSize)
                    } catch {
                        throw BlazeError.encodingFailed("Error streaming multipart file '\(url.lastPathComponent)': \(error.localizedDescription)")
                    }
                    guard let chunk, !chunk.isEmpty else {
                        break
                    }
                    try handle.write(contentsOf: chunk)
                }
            }
            try handle.write(contentsOf: lineBreakData)
        }
        try handle.write(contentsOf: Data("--\(boundary)--\r\n".utf8))
        completed = true
        return tempURL
    }

    private func extractParts(from body: BlazeRequestBody) throws -> [BlazeMultipartPart] {
        switch body {
        case .multipartParts(let array):
            return array
        case .formFields(let fields):
            return fields.map { BlazeMultipartPart(name: $0.name, data: Data($0.value.utf8)) }
        case .fileURL(let url):
            return [BlazeMultipartPart(name: "file", fileURL: url)]
        default:
            throw BlazeError.encodingFailed("Multipart encoder requires `.multipartParts`, `.formFields`, or `.fileURL`.")
        }
    }

    private func headerData(for part: BlazeMultipartPart) -> Data {
        let lineBreak = "\r\n"
        var result = Data("--\(boundary)\(lineBreak)".utf8)
        let safeName = Self.sanitizeHeaderParam(part.name)
        var disposition = "Content-Disposition: form-data; name=\"\(safeName)\""
        if let filename = part.filename {
            disposition += "; filename=\"\(Self.sanitizeHeaderParam(filename))\""
        }
        result.append(Data("\(disposition)\(lineBreak)".utf8))
        if let mimeType = part.mimeType {
            let safeMime = mimeType
                .replacingOccurrences(of: "\r", with: "")
                .replacingOccurrences(of: "\n", with: "")
            result.append(Data("Content-Type: \(safeMime)\(lineBreak)".utf8))
        }
        if !part.additionalHeaders.isEmpty {
            for (headerName, headerValue) in part.additionalHeaders.sortedPairs {
                let lower = headerName.lowercased()
                if lower == "content-disposition" || (lower == "content-type" && part.mimeType != nil) {
                    continue
                }
                result.append(Data("\(headerName): \(headerValue)\(lineBreak)".utf8))
            }
        }
        result.append(Data(lineBreak.utf8))
        return result
    }

    private static func sanitizeHeaderParam(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}

public struct BlazePlainTextBodyEncoder: BlazeBodyEncoder {
    public let contentTypeHeader = "text/plain; charset=utf-8"

    public init() {}

    public func encode(_ body: BlazeRequestBody) throws -> Data {
        switch body {
        case .text(let string):
            return Data(string.utf8)
        case .data(let raw):
            return raw
        case .fileURL(let url):
            return try Data(contentsOf: url)
        default:
            throw BlazeError.encodingFailed("Plain text encoder requires `.text`, `.data`, or `.fileURL`.")
        }
    }
}

public struct BlazeRawDataBodyEncoder: BlazeBodyEncoder {
    public let contentTypeHeader = "application/octet-stream"

    public init() {}

    public func encode(_ body: BlazeRequestBody) throws -> Data {
        switch body {
        case .data(let raw):
            return raw
        case .text(let string):
            return Data(string.utf8)
        case .fileURL(let url):
            return try Data(contentsOf: url)
        default:
            throw BlazeError.encodingFailed("Raw data encoder requires `.data`, `.text`, or `.fileURL`.")
        }
    }
}

private struct AnyEncodableBox: Encodable {
    private let encodeBlock: (Encoder) throws -> Void

    init(_ wrapped: any Encodable) {
        self.encodeBlock = { encoder in
            try wrapped.encode(to: encoder)
        }
    }

    func encode(to encoder: any Encoder) throws {
        try encodeBlock(encoder)
    }
}
