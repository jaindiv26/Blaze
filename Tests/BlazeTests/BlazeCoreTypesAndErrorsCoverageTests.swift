import Foundation
import Testing
@testable import Blaze

private struct MinimalAPIConfigOnlyBase: BlazeClientConfiguring {
    let baseURL: URL
}

private struct MinimalCDNConfigOnlyBase: BlazeCDNClientConfiguring {
    let baseURL: URL
}

private struct MinimalBlazeRequest: BlazeRequest {
    typealias Response = BlazeEmptyResponse
    let method: BlazeHTTPMethod = .get
    let path = "/minimal"
}

private struct SnakeCaseDTO: Codable, Sendable, Equatable {
    let firstName: String
    let createdAt: Date
}

private struct AnyCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int?
    init?(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }
    init?(intValue: Int) {
        self.stringValue = String(intValue)
        self.intValue = intValue
    }
}

private struct FormEncodableModel: Encodable, Sendable {
    let name: String
    let count: Int
    let active: Bool
    let score: Double
    let optionalMissing: String?
    let blank: String
}

private struct CustomStaticEncoder: BlazeBodyEncoder {
    let contentTypeHeader = "application/x-custom"
    func encode(_ body: BlazeRequestBody) throws -> Data {
        Data("custom".utf8)
    }
}

@Suite("Blaze Core Types, Errors, Headers, Query, Codecs & Parsing Coverage")
struct BlazeCoreTypesAndErrorsCoverageTests {

    // MARK: - BlazeError & BlazeErrorType

    @Test("BlazeError covers errorType, statusCode, backendErrorData, decodeBackendError, classify, and errorDescription")
    func blazeErrorFullCoverage() throws {
        struct Envelope: Codable, Equatable {
            let code: String
        }
        let jsonData = try JSONEncoder().encode(Envelope(code: "E42"))
        let headers: BlazeHeaders = ["X-Err": "1"]

        let backendErr = BlazeError.backendFailure(statusCode: 502, headers: headers, bodyData: jsonData)
        let backendEmpty = BlazeError.backendFailure(statusCode: 500, headers: BlazeHeaders(), bodyData: Data())
        let netTimeout = BlazeError.networkFailure(URLError(.timedOut))
        let netCancelled = BlazeError.networkFailure(URLError(.cancelled))
        let decodingErr = BlazeError.decodingFailed("bad json")
        let encodingErr = BlazeError.encodingFailed("bad body")
        let compressionErr = BlazeError.compressionFailed("bad brotli")
        let invalidURLErr = BlazeError.invalidURL(":::")
        let cancelledErr = BlazeError.cancelled
        let invalidRespErr = BlazeError.invalidResponse
        let breakerErr = BlazeError.circuitBreakerOpen(host: "api.test")
        let underlyingErr = BlazeError.underlying("boom")

        #expect(backendErr.errorType == .backend)
        #expect(netTimeout.errorType == .network)
        #expect(netCancelled.errorType == .cancelled)
        #expect(decodingErr.errorType == .decoding)
        #expect(encodingErr.errorType == .encoding)
        #expect(compressionErr.errorType == .compression)
        #expect(invalidURLErr.errorType == .invalidURL)
        #expect(cancelledErr.errorType == .cancelled)
        #expect(invalidRespErr.errorType == .invalidResponse)
        #expect(breakerErr.errorType == .circuitBreakerOpen)
        #expect(underlyingErr.errorType == .unknown)

        #expect(backendErr.statusCode == 502)
        #expect(netTimeout.statusCode == nil)
        #expect(backendErr.backendErrorData == jsonData)
        #expect(cancelledErr.backendErrorData == nil)

        #expect(backendErr.decodeBackendError(as: Envelope.self) == Envelope(code: "E42"))
        #expect(backendEmpty.decodeBackendError(as: Envelope.self) == nil)
        #expect(cancelledErr.decodeBackendError(as: Envelope.self) == nil)

        let allErrors: [BlazeError] = [
            backendErr, netTimeout, decodingErr, encodingErr, compressionErr,
            invalidURLErr, cancelledErr, invalidRespErr, breakerErr, underlyingErr
        ]
        for err in allErrors {
            #expect(err.errorDescription?.isEmpty == false)
        }

        // classify
        #expect(BlazeError.classify(backendErr) == backendErr)
        #expect(BlazeError.classify(CancellationError()) == .cancelled)
        #expect(BlazeError.classify(URLError(.cancelled)) == .cancelled)
        #expect(BlazeError.classify(URLError(.timedOut)) == .networkFailure(URLError(.timedOut)))

        let decErr = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "corrupt"))
        if case .decodingFailed = BlazeError.classify(decErr) {} else {
            Issue.record("Expected decodingFailed")
        }

        let encErr = EncodingError.invalidValue("x", .init(codingPath: [], debugDescription: "invalid"))
        if case .encodingFailed = BlazeError.classify(encErr) {} else {
            Issue.record("Expected encodingFailed")
        }

        let nsURLCancelled = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        #expect(BlazeError.classify(nsURLCancelled) == .cancelled)

        let nsURLTimedOut = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        if case .networkFailure(let ue) = BlazeError.classify(nsURLTimedOut) {
            #expect(ue.code == .timedOut)
        } else {
            Issue.record("Expected networkFailure")
        }

        let customNS = NSError(domain: "CustomDomain", code: 99, userInfo: [NSLocalizedDescriptionKey: "custom"])
        #expect(BlazeError.classify(customNS) == .underlying("custom"))
    }

    // MARK: - BlazeHeaders

    @Test("BlazeHeaders covers dict init, subscript set/get/remove, mergingDefaults, dictionary, and repeated apply")
    func blazeHeadersFullCoverage() {
        var headers = BlazeHeaders(["Accept": "application/json", "  ": "ignored"])
        #expect(!headers.isEmpty)
        #expect(headers.count == 1)
        #expect(headers["accept"] == "application/json")
        #expect(headers["Missing"] == nil)

        headers["X-Dynamic"] = "val1"
        #expect(headers["x-dynamic"] == "val1")
        headers["X-Dynamic"] = nil
        #expect(headers["x-dynamic"] == nil)

        headers.add("Link", value: "<a.png>; rel=preload")
        headers.add("LINK", value: "<b.png>; rel=preload")
        #expect(headers["link"] == "<a.png>; rel=preload, <b.png>; rel=preload")
        #expect(headers.values(for: "missing").isEmpty)

        let withDefaults = headers.mergingDefaults(BlazeHeaders(["Accept": "text/plain", "X-Default": "yes"]))
        #expect(withDefaults["Accept"] == "application/json")
        #expect(withDefaults["X-Default"] == "yes")

        let dict = withDefaults.dictionary
        #expect(dict["Accept"] == "application/json")
        #expect(dict["Link"] == "<a.png>; rel=preload, <b.png>; rel=preload")

        var urlRequest = URLRequest(url: URL(string: "https://example.com")!)
        withDefaults.apply(to: &urlRequest)
        #expect(urlRequest.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(urlRequest.value(forHTTPHeaderField: "Link")?.contains("<b.png>") == true)

        headers.remove("Accept")
        #expect(headers["Accept"] == nil)
    }

    // MARK: - BlazeQueryBuilder

    @Test("BlazeQueryBuilder covers pathSegments init, setting, adding contentsOf, merging, removing, sortedQueryString, and buildURL edges")
    func queryBuilderFullCoverage() throws {
        let initial = BlazeQueryBuilder(pathSegments: ["/v1/", "", "items"])
            .addingPathComponent("///")
            .addingPathComponents(["sub", ""])
            .adding(contentsOf: ["k1": "v1", "k2": nil, "": "skip", "k3": "  "])
            .setting("k1", "replaced")
            .setting("k1", nil) // removes k1
            .setting("   ", "ignored")
            .adding("nilInt", Int?.none)
            .adding("keep", "yes")
            .removing(key: "nonexistent")

        #expect(initial.builtPathExtension == "v1/items/sub")
        #expect(initial.sortedQueryString == "keep=yes")

        let other = BlazeQueryBuilder(pathSegments: ["extra"]).adding("alpha", "1")
        let merged = initial.merging(other)
        #expect(merged.builtPathExtension == "v1/items/sub/extra")
        #expect(merged.sortedQueryString == "alpha=1&keep=yes")

        // Relative path embedding query parameters directly merges with builder params
        let embeddedQueryURL = try BlazeQueryBuilder()
            .adding("b", "2")
            .buildURL(baseURL: URL(string: "https://api.test")!, relativePath: "/items?a=1")
        #expect(embeddedQueryURL.absoluteString == "https://api.test/items?a=1&b=2")

        let emptyBuilder = BlazeQueryBuilder()
        #expect(emptyBuilder.builtPathExtension.isEmpty)
        #expect(emptyBuilder.sortedQueryString == nil)

        let rootSlashURL = try emptyBuilder.buildURL(baseURL: URL(string: "https://api.test/")!, relativePath: "")
        #expect(rootSlashURL.absoluteString == "https://api.test/")

        let noSlashURL = try emptyBuilder.buildURL(baseURL: URL(string: "https://api.test")!, relativePath: "")
        #expect(noSlashURL.absoluteString == "https://api.test")

        #expect(throws: BlazeError.self) {
            _ = try emptyBuilder.buildURL(baseURL: URL(string: "https://api.test")!, relativePath: "http://[::1")
        }
    }

    // MARK: - BlazeContentType & Encoders

    @Test("BlazeContentType, BlazeTransferProgress, BlazeJSONValue, and all body encoders cover all branches")
    func contentTypeAndEncodersFullCoverage() throws {
        // BlazeTransferProgress
        let zeroExpected = BlazeTransferProgress(bytesTransferred: 50, totalBytesExpected: 0)
        #expect(zeroExpected.fractionCompleted == 0)
        let clampedHigh = BlazeTransferProgress(bytesTransferred: 200, totalBytesExpected: 100)
        #expect(clampedHigh.fractionCompleted == 1)
        let clampedLow = BlazeTransferProgress(bytesTransferred: -5, totalBytesExpected: 100)
        #expect(clampedLow.fractionCompleted == 0)

        let encodedBody = BlazeEncodedBody(data: Data("abc".utf8), contentTypeHeader: "text/plain")
        #expect(encodedBody.data == Data("abc".utf8))

        // BlazeContentType.headerValue & makeEncoder
        #expect(BlazeContentType.json.headerValue == "application/json; charset=utf-8")
        #expect(BlazeContentType.formURLEncoded.headerValue == "application/x-www-form-urlencoded; charset=utf-8")
        #expect(BlazeContentType.multipartFormData(boundary: "B1").headerValue == "multipart/form-data; boundary=B1")
        #expect(BlazeContentType.plainText.headerValue == "text/plain; charset=utf-8")
        #expect(BlazeContentType.octetStream.headerValue == "application/octet-stream")
        #expect(BlazeContentType.custom(encoder: CustomStaticEncoder()).headerValue == "application/x-custom")

        #expect(BlazeContentType.plainText.makeEncoder() is BlazePlainTextBodyEncoder)
        #expect(BlazeContentType.octetStream.makeEncoder() is BlazeRawDataBodyEncoder)

        // BlazeJSONValue all cases
        let jsonTree: [String: BlazeJSONValue] = [
            "s": .string("hi"),
            "i": .int(1),
            "d": .double(2.5),
            "b": .bool(true),
            "a": .array([.int(1), .null]),
            "o": .object(["nested": .bool(false)]),
            "n": .null
        ]
        let jsonEncoder = BlazeJSONBodyEncoder()
        let encodedTree = try jsonEncoder.encode(.jsonObject(jsonTree))
        #expect(!encodedTree.isEmpty)

        // Temp file & temp dir for .fileURL tests
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("blaze-enc-dir-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tempURL = tempDir.appendingPathComponent("sample.txt")
        try Data("hello-file".utf8).write(to: tempURL)

        let missingURL = tempDir.appendingPathComponent("does-not-exist.bin")

        // BlazeJSONBodyEncoder all body cases
        #expect(try jsonEncoder.encode(.encodable(SnakeCaseDTO(firstName: "A", createdAt: Date(timeIntervalSince1970: 0)))).count > 0)
        #expect(try jsonEncoder.encode(.formFields([("k", "v")])).count > 0)
        #expect(try jsonEncoder.encode(.text("{\"a\":1}")) == Data("{\"a\":1}".utf8))
        #expect(try jsonEncoder.encode(.data(Data([1, 2, 3]))) == Data([1, 2, 3]))
        #expect(try jsonEncoder.encode(.fileURL(tempURL)) == Data("hello-file".utf8))
        #expect(throws: BlazeError.self) {
            _ = try jsonEncoder.encode(.multipartParts([]))
        }

        // BlazeFormURLEncodedBodyEncoder all body cases
        let formEncoder = BlazeFormURLEncodedBodyEncoder()
        let formFromJSON = try formEncoder.encode(.jsonObject([
            "s": .string("x"),
            "empty": .string(""),
            "i": .int(4),
            "d": .double(1.5),
            "b": .bool(false),
            "skip": .null,
            " ": .string("ignored")
        ]))
        let formStr = String(data: formFromJSON, encoding: .utf8) ?? ""
        #expect(formStr == "b=false&d=1.5&i=4&s=x")

        let formModel = FormEncodableModel(name: "Bob", count: 3, active: true, score: 9.5, optionalMissing: nil, blank: "  ")
        let formFromEnc = try formEncoder.encode(.encodable(formModel))
        let formEncStr = String(data: formFromEnc, encoding: .utf8) ?? ""
        #expect(formEncStr.contains("active=true"))
        #expect(formEncStr.contains("name=Bob"))
        #expect(!formEncStr.contains("blank"))

        #expect(throws: BlazeError.self) {
            _ = try formEncoder.encode(.encodable(["arrayNotDict"]))
        }
        #expect(try formEncoder.encode(.text("a=1")) == Data("a=1".utf8))
        #expect(try formEncoder.encode(.data(Data("b=2".utf8))) == Data("b=2".utf8))
        #expect(try formEncoder.encode(.fileURL(tempURL)) == Data("hello-file".utf8))
        #expect(throws: BlazeError.self) {
            _ = try formEncoder.encode(.multipartParts([]))
        }

        // BlazeMultipartPart & BlazeMultipartBodyEncoder
        let dataPart = BlazeMultipartPart(name: "field", filename: "a\"b.txt", mimeType: "text/plain\r\n", data: Data("raw".utf8))
        #expect(dataPart.data == Data("raw".utf8))
        let filePart = BlazeMultipartPart(name: "f", fileURL: tempURL)
        #expect(filePart.data == nil)

        let mpEncoder = BlazeMultipartBodyEncoder(boundary: "TestBoundary")
        let mpData = try mpEncoder.encode(.multipartParts([dataPart, filePart]))
        #expect(String(data: mpData, encoding: .utf8)?.contains("raw") == true)

        let mpFromForm = try mpEncoder.encode(.formFields([("key", "val")]))
        #expect(String(data: mpFromForm, encoding: .utf8)?.contains("val") == true)

        let mpFromFileURL = try mpEncoder.encode(.fileURL(tempURL))
        #expect(String(data: mpFromFileURL, encoding: .utf8)?.contains("hello-file") == true)

        #expect(throws: BlazeError.self) {
            _ = try mpEncoder.encode(.multipartParts([BlazeMultipartPart(name: "bad", fileURL: missingURL)]))
        }
        #expect(throws: BlazeError.self) {
            _ = try mpEncoder.encode(.text("invalid"))
        }

        let tmpMultipartFile = try mpEncoder.encodeToTemporaryFile(.multipartParts([dataPart, filePart]))
        defer { try? FileManager.default.removeItem(at: tmpMultipartFile) }
        #expect(try Data(contentsOf: tmpMultipartFile).count > 0)

        #expect(throws: BlazeError.self) {
            _ = try mpEncoder.encodeToTemporaryFile(.multipartParts([BlazeMultipartPart(name: "bad", fileURL: missingURL)]))
        }
        // Directory URL hits InputStream.read returning < 0
        #expect(throws: BlazeError.self) {
            _ = try mpEncoder.encodeToTemporaryFile(.multipartParts([BlazeMultipartPart(name: "dir", fileURL: tempDir)]))
        }

        // BlazePlainTextBodyEncoder
        let textEncoder = BlazePlainTextBodyEncoder()
        #expect(try textEncoder.encode(.text("abc")) == Data("abc".utf8))
        #expect(try textEncoder.encode(.data(Data("xyz".utf8))) == Data("xyz".utf8))
        #expect(try textEncoder.encode(.fileURL(tempURL)) == Data("hello-file".utf8))
        #expect(throws: BlazeError.self) {
            _ = try textEncoder.encode(.formFields([]))
        }

        // BlazeRawDataBodyEncoder
        let rawEncoder = BlazeRawDataBodyEncoder()
        #expect(try rawEncoder.encode(.data(Data([9, 8]))) == Data([9, 8]))
        #expect(try rawEncoder.encode(.text("raw")) == Data("raw".utf8))
        #expect(try rawEncoder.encode(.fileURL(tempURL)) == Data("hello-file".utf8))
        #expect(throws: BlazeError.self) {
            _ = try rawEncoder.encode(.formFields([]))
        }
    }

    // MARK: - BlazeBrotliCodec

    @Test("BlazeBrotliCodec covers empty data, multi-chunk >64KB, invalid data errors, and decompressIfNeeded")
    func brotliCodecFullCoverage() throws {
        #expect(try BlazeBrotliCodec.compress(Data()).isEmpty)
        #expect(try BlazeBrotliCodec.decompress(Data()).isEmpty)

        // > 64KB multi-chunk compression + decompression
        let large = Data(repeating: 0x41, count: 150_000)
        let compressed = try BlazeBrotliCodec.compress(large)
        #expect(compressed.count < large.count)
        let decompressed = try BlazeBrotliCodec.decompress(compressed)
        #expect(decompressed == large)

        // decompressIfNeeded branches
        #expect(try BlazeBrotliCodec.decompressIfNeeded(compressed, contentEncoding: "br", wasDecodedByTransport: true) == compressed)
        #expect(try BlazeBrotliCodec.decompressIfNeeded(compressed, contentEncoding: nil, wasDecodedByTransport: false) == compressed)
        #expect(try BlazeBrotliCodec.decompressIfNeeded(compressed, contentEncoding: "gzip", wasDecodedByTransport: false) == compressed)
        #expect(try BlazeBrotliCodec.decompressIfNeeded(compressed, contentEncoding: "gzip, brotli", wasDecodedByTransport: false) == large)

        // Corrupt bytes -> compressionFailed
        #expect(throws: BlazeError.self) {
            _ = try BlazeBrotliCodec.decompress(Data([0xFF, 0xFE, 0xFD, 0x00, 0x11, 0x22]))
        }

        let compressor = BlazeBrotliCompressor()
        #expect(try compressor.decompress(compressor.compress(Data("hello".utf8))) == Data("hello".utf8))
    }

    // MARK: - BlazeJSONParser & BlazeDateFormatterBox

    @Test("BlazeJSONParser covers all key and date strategies for both ZippyJSON and JSONDecoder")
    func jsonParserAllStrategies() throws {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy/MM/dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        let formatterBox = BlazeDateFormatterBox(formatter)

        let keyStrategies: [BlazeKeyDecodingStrategy] = [
            .useDefaultKeys,
            .convertFromSnakeCase,
            .custom { keys in AnyCodingKey(stringValue: keys.last!.stringValue)! }
        ]

        let dateCases: [(BlazeDateDecodingStrategy, String)] = [
            (.deferredToDate, "0"),
            (.secondsSince1970, "1700000000"),
            (.millisecondsSince1970, "1700000000000"),
            (.iso8601, "\"2025-01-01T00:00:00Z\""),
            (.formatted(formatterBox), "\"2025/01/01\""),
            (.custom { _ in Date(timeIntervalSince1970: 123) }, "\"ignored\"")
        ]

        for useZippy in [false, true] {
            // Fast paths: BlazeEmptyResponse & Data
            let fastParser = BlazeJSONParser(useZippyJSON: useZippy)
            _ = try fastParser.decode(BlazeEmptyResponse.self, from: Data())
            let raw = Data("raw-bytes".utf8)
            #expect(try fastParser.decode(Data.self, from: raw) == raw)

            // Invalid JSON -> decodingFailed
            #expect(throws: BlazeError.self) {
                _ = try fastParser.decode(SnakeCaseDTO.self, from: Data("{bad".utf8))
            }

            for keyStrat in keyStrategies {
                for (dateStrat, dateLiteral) in dateCases {
                    let keyName: String
                    switch keyStrat {
                    case .convertFromSnakeCase:
                        keyName = "first_name"
                    default:
                        keyName = "firstName"
                    }
                    let dateKeyName: String
                    switch keyStrat {
                    case .convertFromSnakeCase:
                        dateKeyName = "created_at"
                    default:
                        dateKeyName = "createdAt"
                    }
                    let json = "{\"\(keyName)\":\"Ada\",\"\(dateKeyName)\":\(dateLiteral)}"
                    let parser = BlazeJSONParser(
                        useZippyJSON: useZippy,
                        options: BlazeJSONDecodingOptions(keyDecodingStrategy: keyStrat, dateDecodingStrategy: dateStrat)
                    )
                    let dto = try parser.decode(SnakeCaseDTO.self, from: Data(json.utf8))
                    #expect(dto.firstName == "Ada")
                }
            }
        }
    }

    // MARK: - Segregated Config & BlazeRequest Default Extensions

    @Test("Minimal BlazeClientConfiguring, BlazeCDNClientConfiguring, and BlazeRequest defaults cover all extension properties")
    func protocolDefaultExtensionsCoverage() {
        let apiConfig = MinimalAPIConfigOnlyBase(baseURL: URL(string: "https://api.test")!)
        #expect(apiConfig.commonHeaders.isEmpty)
        #expect(apiConfig.requestTimeout == 30)
        #expect(apiConfig.resourceTimeout == 60)
        #expect(apiConfig.defaultPriority == .utility)
        #expect(apiConfig.redirectPolicy == .followAll)
        #expect(apiConfig.protocolClasses == nil)
        #expect(apiConfig.defaultDebounceInterval == .milliseconds(300))
        #expect(apiConfig.redactedQueryParameters == BlazeInterceptorRequestContext.defaultRedactedQueryKeys)
        #expect(apiConfig.logOutputs.isEmpty)
        #expect(apiConfig.metricSinks.isEmpty)
        #expect(apiConfig.sharedContainerIdentifier == nil)
        #expect(apiConfig.responseCacheNamespace == "default")
        if case .useDefaultKeys = apiConfig.jsonDecodingOptions.keyDecodingStrategy {} else {
            Issue.record("Expected default keyDecodingStrategy")
        }

        let cdnConfig = MinimalCDNConfigOnlyBase(baseURL: URL(string: "https://cdn.test")!)
        #expect(cdnConfig.headers.isEmpty)
        #expect(cdnConfig.requestTimeout == 30)
        #expect(cdnConfig.resourceTimeout == 120)
        #expect(cdnConfig.defaultExecutionPriority == .utility)
        #expect(cdnConfig.protocolClasses == nil)
        #expect(cdnConfig.sslPinningEnabled == false)
        #expect(cdnConfig.bucketPolicy == .disabled)
        #expect(cdnConfig.diskCacheNamespace == "default")
        #expect(cdnConfig.maxConcurrentPrefetches == 4)
        #expect(cdnConfig.mp4CodecQueryKey == "codec")
        #expect(cdnConfig.mp4CodecQueryValue == "h264")
        #expect(cdnConfig.enableAutomaticMemoryWarningPurge == false)

        let req = MinimalBlazeRequest()
        #expect(req.hostOverride == nil)
        #expect(req.baseURLOverride == nil)
        #expect(req.headers.isEmpty)
        #expect(req.query.sortedQueryString == nil)
        #expect(req.contentType.headerValue == BlazeContentType.json.headerValue)
        #expect(req.body == nil)
        #expect(req.executionPriority == nil)
        #expect(req.timeoutInterval == nil)
        #expect(req.allowsRetry == true)
        #expect(req.cancellationKey == nil)
        #expect(req.debounceInterval == nil)
        #expect(req.cachePolicy == nil)
        #expect(req.compressBody == nil)
        #expect(req.idempotencyKey == nil)
    }
}
