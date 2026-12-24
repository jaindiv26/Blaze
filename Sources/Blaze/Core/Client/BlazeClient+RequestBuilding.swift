import Foundation

internal extension BlazeClient {
    struct PreparedExecutionPayload: Sendable {
        let baseURLRequest: URLRequest
        let diskUploadFileURL: URL?
        let tempFileToDelete: URL?
    }

    static func registerActiveTempUpload(_ url: URL) {
        activeTempUploadPaths.withLock { _ = $0.insert(url.path) }
    }

    static func unregisterAndDeleteTempUpload(_ url: URL?) {
        guard let url else { return }
        DispatchQueue.global(qos: .utility).async {
            try? FileManager.default.removeItem(at: url)
            activeTempUploadPaths.withLock { _ = $0.remove(url.path) }
        }
    }

    static func isMultipartContentType(_ contentType: BlazeContentType) -> Bool {
        if case .multipartFormData = contentType {
            return true
        }
        return false
    }

    func resolveURL<R: BlazeRequest>(for request: R) throws -> URL {
        if let url = request.absoluteURL {
            let emptyQueryWithSameOptions = BlazeQueryBuilder(
                dropEmptyValues: request.query.dropEmptyValues,
                sortKeys: request.query.sortKeys
            )
            guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
                  let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
                  request.path.isEmpty, request.baseURLOverride == nil, request.hostOverride == nil,
                  request.query == emptyQueryWithSameOptions else {
                throw BlazeError.invalidURL("absoluteURL requires an HTTP(S) URL without credentials and no path, host, base URL or query overrides.")
            }
            return url
        }
        let resolvedBaseURL = try hostManager.resolveBaseURL(
            baseURLOverride: request.baseURLOverride,
            hostOverride: request.hostOverride
        )
        return try request.query.buildURL(baseURL: resolvedBaseURL, relativePath: request.path)
    }

    func createSpilledUploadFile<R: BlazeRequest>(
        for request: R,
        into baseURLRequest: inout URLRequest
    ) async throws -> (uploadFileURL: URL, tempFileToDelete: URL?) {
        guard let body = request.body else {
            throw BlazeError.encodingFailed("Upload preparation requires a non-nil request body.")
        }
        let shouldCompress = request.compressBody ?? configuration.enableBrotliRequestBodyCompression
        let contentType = request.contentType
        let hasExplicitContentType = request.headers["Content-Type"] != nil
        let instancePrefix = "blaze-upload-\(instanceID.uuidString)-"
        let activeCompressor = compressor

        let prepared: (uploadFileURL: URL, tempFileToDelete: URL?, contentTypeHeader: String?, contentEncodingHeader: String?) = try await BlazeRuntimeSupport.offloadIO {
            switch body {
            case .fileURL(let url):
                if shouldCompress {
                    let generated = FileManager.default.temporaryDirectory
                        .appendingPathComponent("\(instancePrefix)\(UUID().uuidString).br")
                    Self.registerActiveTempUpload(generated)
                    do {
                        try BlazeBrotliCodec.compressFile(at: url, to: generated)
                    } catch {
                        Self.unregisterAndDeleteTempUpload(generated)
                        throw error
                    }
                    return (generated, generated, nil, "br")
                } else {
                    return (url, nil, nil, nil)
                }

            case .multipartParts:
                fallthrough
            case .formFields where Self.isMultipartContentType(contentType):
                let encoder = contentType.makeEncoder()
                let multipartEncoder = (encoder as? any BlazeMultipartBodyEncoding) ?? BlazeMultipartBodyEncoder()
                let ctHeader = hasExplicitContentType ? nil : encoder.contentTypeHeader
                let rawFileURL = try multipartEncoder.encodeToTemporaryFile(body, filenamePrefix: instancePrefix)
                Self.registerActiveTempUpload(rawFileURL)
                if shouldCompress {
                    defer { Self.unregisterAndDeleteTempUpload(rawFileURL) }
                    let compressedFileURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent("\(instancePrefix)\(UUID().uuidString).multipart.br")
                    Self.registerActiveTempUpload(compressedFileURL)
                    do {
                        try BlazeBrotliCodec.compressFile(at: rawFileURL, to: compressedFileURL)
                    } catch {
                        Self.unregisterAndDeleteTempUpload(compressedFileURL)
                        throw error
                    }
                    return (compressedFileURL, compressedFileURL, ctHeader, "br")
                } else {
                    return (rawFileURL, rawFileURL, ctHeader, nil)
                }

            default:
                let encoder = contentType.makeEncoder()
                let ctHeader = hasExplicitContentType ? nil : encoder.contentTypeHeader
                let rawEncoded = try encoder.encode(body)
                let finalData: Data
                let ceHeader: String?
                if shouldCompress && !rawEncoded.isEmpty {
                    finalData = try activeCompressor.compress(rawEncoded)
                    ceHeader = activeCompressor.contentEncodingToken
                } else {
                    finalData = rawEncoded
                    ceHeader = nil
                }
                let generated = FileManager.default.temporaryDirectory
                    .appendingPathComponent("\(instancePrefix)\(UUID().uuidString).bin")
                Self.registerActiveTempUpload(generated)
                do {
                    try finalData.write(to: generated, options: [.atomic])
                } catch {
                    Self.unregisterAndDeleteTempUpload(generated)
                    throw error
                }
                return (generated, generated, ctHeader, ceHeader)
            }
        }

        if let ctHeader = prepared.contentTypeHeader {
            baseURLRequest.setValue(ctHeader, forHTTPHeaderField: "Content-Type")
        }
        if let ceHeader = prepared.contentEncodingHeader {
            baseURLRequest.setValue(ceHeader, forHTTPHeaderField: "Content-Encoding")
        }
        return (prepared.uploadFileURL, prepared.tempFileToDelete)
    }

    func prepareRequestForExecution<R: BlazeRequest>(
        _ request: R,
        canSpillToDisk: Bool
    ) async throws -> PreparedExecutionPayload {
        guard let body = request.body else {
            return PreparedExecutionPayload(
                baseURLRequest: try buildURLRequest(request),
                diskUploadFileURL: nil,
                tempFileToDelete: nil
            )
        }

        let threshold = max(0, configuration.encodingMemoryThreshold)
        let shouldStreamToDisk: Bool
        if canSpillToDisk {
            switch body {
            case .fileURL:
                shouldStreamToDisk = true
            case .multipartParts:
                shouldStreamToDisk = (body.estimatedDiskPayloadSize() ?? 0) >= threshold
            case .formFields where Self.isMultipartContentType(request.contentType):
                shouldStreamToDisk = (body.estimatedDiskPayloadSize() ?? 0) >= threshold
            default:
                shouldStreamToDisk = false
            }
        } else {
            shouldStreamToDisk = false
        }

        if shouldStreamToDisk {
            var baseReq = try buildURLRequest(request, includeEncodedBody: false)
            let prepared = try await createSpilledUploadFile(for: request, into: &baseReq)
            return PreparedExecutionPayload(
                baseURLRequest: baseReq,
                diskUploadFileURL: prepared.uploadFileURL,
                tempFileToDelete: prepared.tempFileToDelete
            )
        }

        var builtRequest: URLRequest
        switch body {
        case .fileURL, .multipartParts:
            builtRequest = try await BlazeRuntimeSupport.offloadIO {
                try self.buildURLRequest(request)
            }
        default:
            builtRequest = try await BlazeRuntimeSupport.offloadCPU {
                try self.buildURLRequest(request)
            }
        }

        if canSpillToDisk, let encodedData = builtRequest.httpBody, encodedData.count >= threshold {
            let instancePrefix = "blaze-upload-\(instanceID.uuidString)-"
            let tempFile = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(instancePrefix)\(UUID().uuidString).bin")
            try await BlazeRuntimeSupport.offloadIO {
                Self.registerActiveTempUpload(tempFile)
                do {
                    try encodedData.write(to: tempFile, options: [.atomic])
                } catch {
                    Self.unregisterAndDeleteTempUpload(tempFile)
                    throw error
                }
            }
            builtRequest.httpBody = nil
            return PreparedExecutionPayload(
                baseURLRequest: builtRequest,
                diskUploadFileURL: tempFile,
                tempFileToDelete: tempFile
            )
        }

        return PreparedExecutionPayload(
            baseURLRequest: builtRequest,
            diskUploadFileURL: nil,
            tempFileToDelete: nil
        )
    }
}

public extension BlazeClient {
    /// Builds an isolated `URLRequest` for inspection or execution (headers are strictly scoped to this request).
    func buildURLRequest<R: BlazeRequest>(
        _ request: R,
        includeEncodedBody: Bool = true,
        defaultAcceptHeader: String = "application/json"
    ) throws -> URLRequest {
        if !request.method.allowsRequestBody && request.body != nil {
            throw BlazeError.encodingFailed("HTTP \(request.method.rawValue) requests must not carry a request body.")
        }

        let targetURL = try resolveURL(for: request)

        var urlRequest = URLRequest(
            url: targetURL,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: request.timeoutInterval ?? configuration.requestTimeout
        )
        urlRequest.httpMethod = request.method.rawValue
        let runtimeHTTP3Enabled = BlazeRuntimeSupport.resolvesHTTP3Capable(
            enableHTTP3: configuration.enableHTTP3,
            disableHTTP3OnSimulator: configuration.disableHTTP3OnSimulator,
            protocolClasses: configuration.protocolClasses
        )
        urlRequest.assumesHTTP3Capable = runtimeHTTP3Enabled && http3CooldownStore.isHTTP3Allowed(forHost: targetURL.host)

        // Strict per-request header isolation: merge defaults -> common -> request headers into a fresh value-type copy.
        var isolatedHeaders = configuration.commonHeaders
        if configuration.enableBrotliResponseDecompression, isolatedHeaders["Accept-Encoding"] == nil {
            isolatedHeaders.set("Accept-Encoding", value: "\(compressor.contentEncodingToken), gzip, deflate")
        }
        if let userAgentProvider, isolatedHeaders["User-Agent"] == nil {
            isolatedHeaders.set("User-Agent", value: userAgentProvider.userAgentString())
        }
        if isolatedHeaders["Accept"] == nil {
            isolatedHeaders.set("Accept", value: defaultAcceptHeader)
        }

        if let idempotencyKey = request.idempotencyKey, !idempotencyKey.isEmpty {
            isolatedHeaders.set("Idempotency-Key", value: idempotencyKey)
        }

        // Request-specific headers take highest precedence without touching configuration.commonHeaders.
        isolatedHeaders = isolatedHeaders.merging(request.headers)

        if let body = request.body {
            let encoder = request.contentType.makeEncoder()
            if includeEncodedBody {
                let rawEncoded = try encoder.encode(body)
                let shouldCompress = request.compressBody ?? configuration.enableBrotliRequestBodyCompression
                if shouldCompress && !rawEncoded.isEmpty {
                    urlRequest.httpBody = try compressor.compress(rawEncoded)
                    if isolatedHeaders["Content-Encoding"] == nil {
                        isolatedHeaders.set("Content-Encoding", value: compressor.contentEncodingToken)
                    }
                } else {
                    urlRequest.httpBody = rawEncoded
                }
            }
            if request.headers["Content-Type"] == nil {
                isolatedHeaders.set("Content-Type", value: encoder.contentTypeHeader)
            }
        }

        isolatedHeaders.apply(to: &urlRequest)
        return urlRequest
    }
}
