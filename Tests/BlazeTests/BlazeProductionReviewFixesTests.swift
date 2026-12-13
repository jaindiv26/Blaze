import AVFoundation
import Compression
import CryptoKit
import Foundation
import Security
import Testing
@testable import Blaze

// MARK: - Local Test Helpers

private struct ReviewDTO: Codable, Sendable, Equatable {
    let value: String
    let revision: Int
}

private struct ReviewRequest<Response: Decodable & Sendable>: BlazeRequest {
    let method: BlazeHTTPMethod
    let path: String
    let headers: BlazeHeaders
    let query: BlazeQueryBuilder
    let body: BlazeRequestBody?
    let cachePolicy: BlazeAPICachePolicy?
    let timeoutInterval: TimeInterval?

    init(
        method: BlazeHTTPMethod = .get,
        path: String,
        headers: BlazeHeaders = BlazeHeaders(),
        query: BlazeQueryBuilder = BlazeQueryBuilder(),
        body: BlazeRequestBody? = nil,
        cachePolicy: BlazeAPICachePolicy? = nil,
        timeoutInterval: TimeInterval? = nil
    ) {
        self.method = method
        self.path = path
        self.headers = headers
        self.query = query
        self.body = body
        self.cachePolicy = cachePolicy
        self.timeoutInterval = timeoutInterval
    }
}

private final class NeverFinishingTransport: BlazeNetworkTransport, @unchecked Sendable {
    func executeDataTask(
        _ request: URLRequest,
        priority: BlazeExecutionPriority,
        progressHandler: @escaping @Sendable (BlazeTransferProgress) -> Void
    ) async throws -> (data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?) {
        // Intentionally ignores Swift Task cancellation to prove performWithDeadline fails fast.
        try await Task.sleep(for: .seconds(5))
        let res = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (Data(), res, nil)
    }
}

private struct FailingAuthRefresher: BlazeAuthRefreshHandler {
    let attempts = BlazeLock(0)

    func refreshCredentials() async throws {
        attempts.withLock { $0 += 1 }
        throw BlazeError.backendFailure(statusCode: 401, headers: BlazeHeaders(), bodyData: nil)
    }
}

private enum ReviewCertHelper {
    private static func derLength(_ length: Int) -> [UInt8] {
        if length < 0x80 {
            return [UInt8(length)]
        }
        var bytes: [UInt8] = []
        var value = length
        while value > 0 {
            bytes.insert(UInt8(value & 0xFF), at: 0)
            value >>= 8
        }
        return [0x80 | UInt8(bytes.count)] + bytes
    }

    private static func tlv(_ tag: UInt8, _ payload: Data) -> Data {
        var out = Data([tag])
        out.append(contentsOf: derLength(payload.count))
        out.append(payload)
        return out
    }

    static func makeSelfSignedCertificateChainPair(
        host: String
    ) throws -> (leafCert: SecCertificate, leafSPKI: String, caCert: SecCertificate, caSPKI: String) {
        func makeKeyPair() throws -> (priv: SecKey, pub: SecKey, spkiDER: Data, spkiHash: String) {
            var err: Unmanaged<CFError>?
            guard let priv = SecKeyCreateRandomKey([
                kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
                kSecAttrKeySizeInBits: 256
            ] as CFDictionary, &err),
                  let pub = SecKeyCopyPublicKey(priv),
                  let spkiDER = BlazeCertificatePinning.spkiData(for: pub),
                  let spkiHash = BlazeCertificatePinning.spkiSHA256Base64(for: pub) else {
                throw BlazeError.encodingFailed("Unable to generate test EC key pair")
            }
            return (priv, pub, spkiDER, spkiHash)
        }

        let caKeys = try makeKeyPair()
        let leafKeys = try makeKeyPair()
        let ecdsaSHA256Alg = Data([0x30, 0x0A, 0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02])
        let cnOID = Data([0x06, 0x03, 0x55, 0x04, 0x03])
        let caName = tlv(0x30, tlv(0x31, tlv(0x30, cnOID + tlv(0x0C, Data("BlazeTestCA".utf8)))))
        let leafName = tlv(0x30, tlv(0x31, tlv(0x30, cnOID + tlv(0x0C, Data(host.utf8)))))
        let validity = tlv(0x30, tlv(0x17, Data("261201000000Z".utf8)) + tlv(0x17, Data("270601000000Z".utf8)))

        func signCert(issuer: Data, subject: Data, spki: Data, extensions: Data, serial: UInt8, signerKey: SecKey) throws -> SecCertificate {
            var tbsPayload = Data()
            tbsPayload.append(tlv(0xA0, tlv(0x02, Data([0x02]))))
            tbsPayload.append(tlv(0x02, Data([serial])))
            tbsPayload.append(ecdsaSHA256Alg)
            tbsPayload.append(issuer)
            tbsPayload.append(validity)
            tbsPayload.append(subject)
            tbsPayload.append(spki)
            tbsPayload.append(extensions)
            let tbs = tlv(0x30, tbsPayload)
            var signErr: Unmanaged<CFError>?
            guard let signature = SecKeyCreateSignature(signerKey, .ecdsaSignatureMessageX962SHA256, tbs as CFData, &signErr) as Data? else {
                throw BlazeError.encodingFailed("Failed to sign DER cert")
            }
            let derCert = tlv(0x30, tbs + ecdsaSHA256Alg + tlv(0x03, Data([0x00]) + signature))
            guard let cert = SecCertificateCreateWithData(nil, derCert as CFData) else {
                throw BlazeError.invalidResponse
            }
            return cert
        }

        // BasicConstraints CA:TRUE (OID 2.5.29.19), critical: TRUE
        let bcExt = tlv(0x30, Data([0x06, 0x03, 0x55, 0x1D, 0x13, 0x01, 0x01, 0xFF]) + tlv(0x04, tlv(0x30, Data([0x01, 0x01, 0xFF]))))
        let caCert = try signCert(
            issuer: caName,
            subject: caName,
            spki: caKeys.spkiDER,
            extensions: tlv(0xA3, tlv(0x30, bcExt)),
            serial: 1,
            signerKey: caKeys.priv
        )

        let sanValue = tlv(0x30, tlv(0x82, Data(host.utf8)))
        let sanExt = tlv(0x30, Data([0x06, 0x03, 0x55, 0x1D, 0x11]) + tlv(0x04, sanValue))
        let ekuExt = tlv(0x30, Data([0x06, 0x03, 0x55, 0x1D, 0x25]) + tlv(0x04, tlv(0x30, Data([0x06, 0x08, 0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01]))))
        let leafCert = try signCert(
            issuer: caName,
            subject: leafName,
            spki: leafKeys.spkiDER,
            extensions: tlv(0xA3, tlv(0x30, sanExt + ekuExt)),
            serial: 2,
            signerKey: caKeys.priv
        )

        return (leafCert, leafKeys.spkiHash, caCert, caKeys.spkiHash)
    }

    static func makeValidGzip(_ payload: Data) throws -> Data {
        var rawDeflate = Data()
        let filter = try OutputFilter(.compress, using: .zlib) { chunk in
            if let chunk {
                rawDeflate.append(chunk)
            }
        }
        try filter.write(payload)
        try filter.finalize()

        var gzip = Data([0x1F, 0x8B, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xFF])
        gzip.append(rawDeflate)
        let crc = BlazeBrotliCodec.crc32(payload)
        let isize = UInt32(payload.count & 0xFFFF_FFFF)
        var crcLE = crc.littleEndian
        var isizeLE = isize.littleEndian
        withUnsafeBytes(of: &crcLE) { gzip.append(contentsOf: $0) }
        withUnsafeBytes(of: &isizeLE) { gzip.append(contentsOf: $0) }
        return gzip
    }
}

// MARK: - Production Review Fixes Regression Suite

@Suite("Blaze Production Review Fixes Regression Suite", .serialized)
struct BlazeProductionReviewFixesTests {

    @Test("BlazeCertificatePinning enforces leafOnly scope vs anyCertificateInChain and failClosed expiration")
    func certificatePinningFailClosedAndLeafOnly() throws {
        let host = "leaf-pin.blaze.local"
        let pair = try ReviewCertHelper.makeSelfSignedCertificateChainPair(host: host)

        var trustOpt: SecTrust?
        let status = SecTrustCreateWithCertificates(
            [pair.leafCert, pair.caCert] as CFArray,
            SecPolicyCreateSSL(true, host as CFString),
            &trustOpt
        )
        #expect(status == errSecSuccess)
        let trust = try #require(trustOpt)
        #expect(SecTrustSetAnchorCertificates(trust, [pair.caCert] as CFArray) == errSecSuccess)
        #expect(SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess)

        // Pinning only the CA hash passes with `.anyCertificateInChain`, fails with `.leafOnly`
        let caPinnedAny = BlazeCertificatePinning(
            spkiSHA256Pins: [pair.caSPKI],
            pinnedHosts: [host],
            pinningScope: .anyCertificateInChain
        )
        #expect(caPinnedAny.evaluateTrust(trust, host: host).0 == .useCredential)

        let caPinnedLeafOnly = BlazeCertificatePinning(
            spkiSHA256Pins: [pair.caSPKI],
            pinnedHosts: [host],
            pinningScope: .leafOnly
        )
        #expect(caPinnedLeafOnly.evaluateTrust(trust, host: host).0 == .cancelAuthenticationChallenge)

        let leafPinnedLeafOnly = BlazeCertificatePinning(
            spkiSHA256Pins: [pair.leafSPKI],
            pinnedHosts: [host],
            pinningScope: .leafOnly
        )
        #expect(leafPinnedLeafOnly.evaluateTrust(trust, host: host).0 == .useCredential)

        // Expired pinning fails closed when `.failClosed` is configured
        let expiredFailClosed = BlazeCertificatePinning(
            spkiSHA256Pins: [pair.leafSPKI],
            pinnedHosts: [host],
            expirationDate: Date().addingTimeInterval(-30),
            expirationBehavior: .failClosed
        )
        #expect(expiredFailClosed.evaluateTrust(trust, host: host).0 == .cancelAuthenticationChallenge)

        let expiredFailOpen = BlazeCertificatePinning(
            spkiSHA256Pins: [pair.leafSPKI],
            pinnedHosts: [host],
            expirationDate: Date().addingTimeInterval(-30),
            expirationBehavior: .performDefaultHandling
        )
        #expect(expiredFailOpen.evaluateTrust(trust, host: host).0 == .performDefaultHandling)
    }

    @Test("Gzip streaming and buffered decompression reject truncation, incomplete headers, CRC32 mismatch, and ISIZE mismatch")
    func gzipTruncationAndIntegrityValidation() throws {
        let original = Data(repeating: 0x41, count: 4096) + Data("Blaze-Gzip-Validation-Payload".utf8)
        let validGzip = try ReviewCertHelper.makeValidGzip(original)

        // Complete gzip works for both buffered and chunked streaming
        #expect(try BlazeBrotliCodec.decompressGzip(validGzip) == original)

        let streamOK = try BlazeStreamingDecompressor(algorithm: .gzip)
        var decoded = try streamOK.feed(validGzip.prefix(validGzip.count / 2))
        decoded.append(try streamOK.feed(validGzip.dropFirst(validGzip.count / 2)))
        decoded.append(try streamOK.finalize())
        #expect(decoded == original)

        // Truncated trailer (missing last 3 bytes of 8-byte trailer)
        let truncatedTrailer = validGzip.dropLast(3)
        #expect(throws: BlazeError.self) {
            _ = try BlazeBrotliCodec.decompressGzip(truncatedTrailer)
        }
        let streamTruncTrailer = try BlazeStreamingDecompressor(algorithm: .gzip)
        _ = try streamTruncTrailer.feed(truncatedTrailer)
        #expect(throws: BlazeError.self) {
            _ = try streamTruncTrailer.finalize()
        }

        // Corrupted CRC32 byte
        var corruptedCRC = validGzip
        corruptedCRC[corruptedCRC.count - 7] ^= 0xFF
        #expect(throws: BlazeError.self) {
            _ = try BlazeBrotliCodec.decompressGzip(corruptedCRC)
        }
        let streamBadCRC = try BlazeStreamingDecompressor(algorithm: .gzip)
        _ = try streamBadCRC.feed(corruptedCRC)
        #expect(throws: BlazeError.self) {
            _ = try streamBadCRC.finalize()
        }

        // Corrupted ISIZE byte
        var corruptedISize = validGzip
        corruptedISize[corruptedISize.count - 1] ^= 0x01
        #expect(throws: BlazeError.self) {
            _ = try BlazeBrotliCodec.decompressGzip(corruptedISize)
        }
        let streamBadISize = try BlazeStreamingDecompressor(algorithm: .gzip)
        _ = try streamBadISize.feed(corruptedISize)
        #expect(throws: BlazeError.self) {
            _ = try streamBadISize.finalize()
        }

        // Truncated gzip header only
        let streamBadHeader = try BlazeStreamingDecompressor(algorithm: .gzip)
        _ = try streamBadHeader.feed(Data([0x1F, 0x8B, 0x08]))
        #expect(throws: BlazeError.self) {
            _ = try streamBadHeader.finalize()
        }
    }

    @Test("Download cancellation synchronizes atomically with file move and CDN download cancellation resumes without leak")
    func downloadCancelAtomicityAndCDNCancel() async throws {
        // 1. Cancelled DownloadRegistration prevents performMoveIfNotCancelled from publishing a result
        let sentinelURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("blaze-atomic-cancel-\(UUID().uuidString).bin")
        do {
            _ = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<BlazeDownloadResult, Error>) in
                let reg = BlazeDefaultTrustDelegate.DownloadRegistration(
                    requestID: UUID(),
                    destinationURL: sentinelURL,
                    progress: { _ in },
                    continuation: continuation
                )
                #expect(reg.cancelAndResume() == true)
                reg.performMoveIfNotCancelled {
                    Issue.record("performMoveIfNotCancelled must not execute after cancellation")
                    return .success(
                        BlazeDownloadResult(
                            requestID: reg.requestID,
                            fileURL: sentinelURL,
                            statusCode: 200,
                            headers: BlazeHeaders(),
                            sourceURL: nil
                        )
                    )
                }
            }
            Issue.record("Expected DownloadRegistration cancellation to throw")
        } catch let error as BlazeError {
            #expect(error == .cancelled)
        }

        // 2. Cancelling BlazeCDNClient binary download throws BlazeError.cancelled immediately without hanging
        let cdnHost = "cdn-cancel-\(UUID().uuidString.lowercased()).test"
        defer { MockURLProtocol.unregister(host: cdnHost) }

        MockURLProtocol.register(host: cdnHost) { req in
            Thread.sleep(forTimeInterval: 0.4)
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (res, Data("DELAYED".utf8))
        }

        let cdnClient = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://\(cdnHost)")!,
                diskCacheNamespace: "cancel-\(UUID().uuidString)",
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        defer { cdnClient.clearCaches() }

        let task = Task {
            try await cdnClient.loadDocument(
                BlazeDocumentRequest(path: "/slow.pdf", documentType: .pdf)
            )
        }
        try await Task.sleep(for: .milliseconds(30))
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected cancelled CDN download to throw")
        } catch let error as BlazeError {
            #expect(error == .cancelled)
        }
    }

    @Test("Deadline enforces timeout on slow custom transport and stream auth failure keeps circuit breaker closed")
    func deadlineCustomTransportAndStreamBreakerIsolation() async throws {
        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://slow-custom.test")!,
                resourceTimeout: 0.08
            ),
            transport: NeverFinishingTransport(),
            startNetworkMonitor: false
        )

        do {
            _ = try await client.send(ReviewRequest<BlazeEmptyResponse>(path: "/hang"))
            Issue.record("Expected timeout on hung custom transport")
        } catch let error as BlazeError {
            #expect(error.isNetworkError)
        }

        // Stream 401 with failing authRefreshHandler must NOT trip circuit breaker
        let host = "stream-auth-\(UUID().uuidString.lowercased()).test"
        defer { MockURLProtocol.unregister(host: host) }

        MockURLProtocol.register(host: host) { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
            return (res, Data())
        }

        let refresher = FailingAuthRefresher()
        let breaker = BlazeCircuitBreaker(
            policy: BlazeCircuitBreakerPolicy(failureThreshold: 1, cooldownDuration: 30)
        )
        let streamClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                protocolClasses: [MockURLProtocol.self],
                authRefreshHandler: refresher
            ),
            circuitBreaker: breaker,
            startNetworkMonitor: false
        )

        do {
            for try await _ in streamClient.streamBytes(ReviewRequest<BlazeEmptyResponse>(path: "/events")) {}
            Issue.record("Expected stream 401 auth failure to throw")
        } catch let error as BlazeError {
            #expect(error.statusCode == 401)
        }

        #expect(refresher.attempts.value == 1)
        #expect(await breaker.currentState(for: host) == .closed)
    }

    @Test("Coalesced followers record distinct metrics and API cache handles SWR, metadata-first failure, 301 max-age, and tokenRotationCacheIgnoredHeaders")
    func coalescedMetricsAndDiskCacheHardening() async throws {
        let host = "coalesce-swr-\(UUID().uuidString.lowercased()).test"
        defer { MockURLProtocol.unregister(host: host) }

        let networkCount = BlazeLock(0)
        MockURLProtocol.register(host: host) { req in
            let count = networkCount.withLock { n -> Int in
                n += 1
                return n
            }
            if req.url?.path == "/coalesce" {
                Thread.sleep(forTimeInterval: 0.06)
                let res = HTTPURLResponse(
                    url: req.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!
                let data = try JSONEncoder().encode(ReviewDTO(value: "shared", revision: count))
                return (res, data)
            }
            if req.url?.path == "/redirect-cache" {
                let res = HTTPURLResponse(
                    url: req.url!,
                    statusCode: 301,
                    httpVersion: nil,
                    headerFields: [
                        "Content-Type": "application/json",
                        "Cache-Control": "max-age=120"
                    ]
                )!
                let data = try JSONEncoder().encode(ReviewDTO(value: "moved", revision: count))
                return (res, data)
            }
            // /swr endpoint: max-age=0 with stale-while-revalidate=60
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: [
                    "Content-Type": "application/json",
                    "Cache-Control": "max-age=0, stale-while-revalidate=60"
                ]
            )!
            let data = try JSONEncoder().encode(ReviewDTO(value: "swr", revision: count))
            return (res, data)
        }

        let ns = "review-cache-\(UUID().uuidString)"
        let key = SymmetricKey(size: .bits256)
        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableMetricsTracking: true,
                enableRequestCoalescing: true,
                defaultCachePolicy: .returnCacheDataElseLoad(maxAge: nil),
                responseCacheMemoryLimitBytes: 2 * 1024 * 1024,
                enablePersistentResponseCache: true,
                responseCacheDiskLimitBytes: 4 * 1024 * 1024,
                responseCacheNamespace: ns,
                cacheEncryptionKey: key,
                protocolClasses: [MockURLProtocol.self],
                acceptableStatusCodes: 200...399,
                cacheIgnoredHeaders: BlazeConfiguration.tokenRotationCacheIgnoredHeaders
            ),
            startNetworkMonitor: false
        )
        defer { client.clearAllCaches() }

        // tokenRotationCacheIgnoredHeaders includes Authorization
        #expect(BlazeConfiguration.tokenRotationCacheIgnoredHeaders.contains("authorization"))

        // 1. Coalesced follower gets its own recorded BlazeAPIMetric
        let handle1 = client.enqueue(ReviewRequest<ReviewDTO>(path: "/coalesce", cachePolicy: .networkOnly))
        let handle2 = client.enqueue(ReviewRequest<ReviewDTO>(path: "/coalesce", cachePolicy: .networkOnly))
        let (r1, r2) = try await (handle1.value, handle2.value)
        #expect(r1.requestID != r2.requestID)
        #expect(r1.metric?.requestID == handle1.requestID)
        #expect(r2.metric?.requestID == handle2.requestID)
        #expect(await client.metrics.metric(for: handle1.requestID) != nil)
        #expect(await client.metrics.metric(for: handle2.requestID) != nil)

        // 2. Explicit Cache-Control: max-age caches 301 responses, whereas headerless 204 skips
        let moved1 = try await client.send(ReviewRequest<ReviewDTO>(path: "/redirect-cache"))
        let moved2 = try await client.send(ReviewRequest<ReviewDTO>(path: "/redirect-cache"))
        #expect(moved1.statusCode == 301)
        #expect(moved2.value.revision == moved1.value.revision)
        #expect(BlazeClient.shouldSkipCacheStorage(headers: BlazeHeaders(), statusCode: 204, policy: .returnCacheDataElseLoad(maxAge: nil)) == true)
        #expect(BlazeClient.shouldSkipCacheStorage(headers: ["Cache-Control": "max-age=60"], statusCode: 204, policy: .returnCacheDataElseLoad(maxAge: nil)) == false)

        // 3. stale-while-revalidate serves stale value immediately while refreshing in background
        let swrFirst = try await client.send(ReviewRequest<ReviewDTO>(path: "/swr"))
        try await Task.sleep(for: .milliseconds(30))
        let swrSecond = try await client.send(ReviewRequest<ReviewDTO>(path: "/swr"))
        #expect(swrSecond.value.revision == swrFirst.value.revision)
        // Wait briefly for background refresh to store updated revision
        for _ in 0..<25 {
            if networkCount.value >= swrFirst.value.revision + 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(30))
        let swrThird = try await client.send(ReviewRequest<ReviewDTO>(path: "/swr"))
        #expect(swrThird.value.revision > swrFirst.value.revision)

        // 4. Encrypted disk cache rejects corrupted metadata + updates mtime on hit + async cURL helper
        let corruptDiskCache = BlazeAPIDiskCache(namespace: "corrupt-\(ns)", maxBytes: 1024 * 1024, encryptionKey: key)
        defer { corruptDiskCache.clearAll() }
        let sampleEntry = BlazeCachedAPIResponse(
            data: Data("disk-payload".utf8),
            statusCode: 200,
            headers: BlazeHeaders(),
            url: URL(string: "https://\(host)/disk"),
            cachedAt: Date(),
            etag: nil,
            lastModified: nil
        )
        await corruptDiskCache.storeAsync(sampleEntry, for: "disk-key")
        let stem = BlazeAPIDiskCache.keyDigest(for: "disk-key")
        var dataFile = corruptDiskCache.directory.appendingPathComponent("\(stem).dat")
        let metaFile = corruptDiskCache.directory.appendingPathComponent("\(stem).meta")
        var oldValues = URLResourceValues()
        let pastDate = Date().addingTimeInterval(-120)
        oldValues.contentModificationDate = pastDate
        try dataFile.setResourceValues(oldValues)
        let hitBeforeCorrupt = await corruptDiskCache.entryAsync(for: "disk-key")
        #expect(hitBeforeCorrupt?.data == sampleEntry.data)
        dataFile.removeCachedResourceValue(forKey: .contentModificationDateKey)
        let touchedMtime = (try? dataFile.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        #expect((touchedMtime?.timeIntervalSince1970 ?? 0) > pastDate.addingTimeInterval(30).timeIntervalSince1970)

        try Data("corrupt-meta".utf8).write(to: metaFile, options: [.atomic])
        let missing = await corruptDiskCache.entryAsync(for: "disk-key")
        #expect(missing == nil)

        let curlText = try await client.cURLDescriptionAsync(for: ReviewRequest<ReviewDTO>(path: "/coalesce"))
        #expect(curlText.contains("curl"))
    }

    @Test("BackgroundTransferManager async helpers, terminal replay, Multipart additionalHeaders, and ordered QueryBuilder")
    func backgroundAsyncReplayMultipartAndOrderedQuery() async throws {
        let host = "bg-review-\(UUID().uuidString.lowercased()).test"
        defer { MockURLProtocol.unregister(host: host) }

        MockURLProtocol.register(host: host) { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (res, Data("BG_OK".utf8))
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("blaze-bg-review-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var bgConfig = BlazeBackgroundTransferConfiguration(
            sessionIdentifier: "com.blaze.review.\(UUID().uuidString)",
            storageDirectoryOverride: dir,
            protocolClasses: [MockURLProtocol.self]
        )
        bgConfig.useEphemeralSessionForTesting = true

        // makeAsync + enqueueDownloadAsync + terminal replay when events() attached after completion
        let manager = await BlazeBackgroundTransferManager.makeAsync(configuration: bgConfig)
        let destFile = dir.appendingPathComponent("existing.bin")
        try Data("OLD_DATA".utf8).write(to: destFile)

        let req = URLRequest(url: URL(string: "https://\(host)/download")!)
        let record = try await manager.enqueueDownloadAsync(req, to: destFile)

        // Allow MockURLProtocol download to complete BEFORE attaching events() stream
        for _ in 0..<40 {
            if (try? Data(contentsOf: destFile)) == Data("BG_OK".utf8) {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(try Data(contentsOf: destFile) == Data("BG_OK".utf8))

        // Attaching events() afterwards replays the buffered terminal completion event
        var replayedID: UUID?
        for await event in manager.events() {
            if case .downloadCompleted(let completion) = event {
                replayedID = completion.requestID
                break
            }
        }
        #expect(replayedID == record.id)

        // Upload async
        let uploadSource = dir.appendingPathComponent("upload.txt")
        try Data("UPLOAD_BODY".utf8).write(to: uploadSource)
        var uploadReq = URLRequest(url: URL(string: "https://\(host)/upload")!)
        uploadReq.httpMethod = "POST"
        let uploadRecord = try await manager.enqueueUploadAsync(uploadReq, fromFile: uploadSource)
        #expect(uploadRecord.kind == .upload)

        // Multipart custom additionalHeaders + streaming zero-copy temp file
        let tempPartFile = dir.appendingPathComponent("part.txt")
        try Data("STREAMED_PART_DATA".utf8).write(to: tempPartFile)
        var partHeaders = BlazeHeaders()
        partHeaders.set("Content-Transfer-Encoding", value: "binary\r\nEvil: injected")
        partHeaders.set("X-Part-Check", value: "abc")
        let part = BlazeMultipartPart(
            name: "asset",
            mimeType: "text/plain",
            fileURL: tempPartFile,
            additionalHeaders: partHeaders
        )
        let encoder = BlazeMultipartBodyEncoder(boundary: "B1")
        let streamedURL = try encoder.encodeToTemporaryFile(.multipartParts([part]))
        defer { try? FileManager.default.removeItem(at: streamedURL) }
        let encodedText = String(decoding: try Data(contentsOf: streamedURL), as: UTF8.self)
        #expect(encodedText.contains("X-Part-Check: abc"))
        #expect(encodedText.contains("Content-Transfer-Encoding: binaryEvil: injected"))
        #expect(!encodedText.contains("\r\nEvil:"))
        #expect(encodedText.contains("STREAMED_PART_DATA"))

        // BlazeQueryBuilder.ordered preserves insertion order
        let ordered = BlazeQueryBuilder.ordered()
            .adding("z_first", "1")
            .adding("a_second", "2")
        #expect(ordered.sortedQueryString == "z_first=1&a_second=2")
    }

    @Test("Custom BlazeRedirectHandler, pinning-aware MP4 AVURLAsset, and CircuitBreaker stale bucket pruning")
    func redirectHandlerPinningMP4AndBreakerPruning() async throws {
        let host = "redirect-review-\(UUID().uuidString.lowercased()).test"
        let originURL = URL(string: "https://\(host)/start")!
        let nextURL = URL(string: "https://\(host)/final")!
        let redirectResponse = HTTPURLResponse(
            url: originURL,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": nextURL.absoluteString]
        )!

        // Custom redirect handler injecting header on redirect via BlazeClient's trustDelegate
        let allowingClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                redirectPolicy: .followAll,
                redirectHandler: { _, proposed in
                    var updated = proposed
                    updated.setValue("injected", forHTTPHeaderField: "X-Redirect-Added")
                    return updated
                }
            ),
            startNetworkMonitor: false
        )
        let dummySession = URLSession(configuration: .ephemeral)
        defer { dummySession.invalidateAndCancel() }
        let dummyTask = dummySession.dataTask(with: URLRequest(url: originURL))
        let allowedResult = BlazeLock<URLRequest?>(nil)
        allowingClient.trustDelegate.urlSession(
            dummySession,
            task: dummyTask,
            willPerformHTTPRedirection: redirectResponse,
            newRequest: URLRequest(url: nextURL)
        ) { modified in
            allowedResult.setValue(modified)
        }
        #expect(allowedResult.value?.url == nextURL)
        #expect(allowedResult.value?.value(forHTTPHeaderField: "X-Redirect-Added") == "injected")

        // Custom redirect handler refusing redirect (returns nil) on BlazeClient's trustDelegate
        let blockingClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                redirectPolicy: .followAll,
                redirectHandler: { _, _ in nil }
            ),
            startNetworkMonitor: false
        )
        let blockedResult = BlazeLock<URLRequest?>(URLRequest(url: nextURL))
        blockingClient.trustDelegate.urlSession(
            dummySession,
            task: dummyTask,
            willPerformHTTPRedirection: redirectResponse,
            newRequest: URLRequest(url: nextURL)
        ) { req in
            blockedResult.setValue(req)
        }
        #expect(blockedResult.value == nil)

        // CDN client redirectHandler + makePinningAwareMP4Asset
        let cdnClient = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                diskCacheNamespace: "mp4-\(UUID().uuidString)",
                redirectHandler: { _, _ in nil }
            ),
            startNetworkMonitor: false
        )
        defer { cdnClient.clearCaches() }

        let cdnBlockedResult = BlazeLock<URLRequest?>(URLRequest(url: nextURL))
        cdnClient.trustDelegate.urlSession(
            dummySession,
            task: dummyTask,
            willPerformHTTPRedirection: redirectResponse,
            newRequest: URLRequest(url: nextURL)
        ) { req in
            cdnBlockedResult.setValue(req)
        }
        #expect(cdnBlockedResult.value == nil)

        let pinningMP4 = try cdnClient.makePinningAwareMP4Asset(
            for: BlazeMP4AssetRequest(path: "/videos/clip.mp4")
        )
        #expect(pinningMP4.resolvedURL.scheme == "https")
        #expect(pinningMP4.asset.url.scheme == "blaze-https")
        #expect(pinningMP4.asset.resourceLoader.delegate === pinningMP4.resourceLoaderDelegate)

        // Circuit breaker stale closed-bucket pruning when tracking > 256 hosts
        let breaker = BlazeCircuitBreaker(
            policy: BlazeCircuitBreakerPolicy(failureThreshold: 3, cooldownDuration: 10)
        )
        for i in 0..<280 {
            await breaker.recordSuccess(for: "host-\(i).blaze.test")
        }
        #expect(await breaker.trackedHostCount <= 256)
    }
}
