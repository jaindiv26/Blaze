import AVFoundation
import CryptoKit
import Foundation
import Security
import SwiftUI
import Testing
@testable import Blaze

@Suite("Blaze Production Fixes & Ergonomics Tests")
struct BlazeProductionFixesAndErgonomicsTests {

    // MARK: - Helpers

    private struct ItemDTO: Codable, Sendable, Equatable {
        let id: String
        let count: Int
    }

    private struct SimpleGetRequest<Response: Decodable & Sendable>: BlazeRequest {
        let method: BlazeHTTPMethod = .get
        let path: String
        var headers: BlazeHeaders = BlazeHeaders()
        var query: BlazeQueryBuilder = BlazeQueryBuilder()
        var cachePolicy: BlazeAPICachePolicy? = nil
        var jsonDecodingOptions: BlazeJSONDecodingOptions? = nil
    }

    private func makeDummySecTrust() throws -> SecTrust {
        let privAttrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048
        ]
        var err: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(privAttrs as CFDictionary, &err),
              let certData = try? buildQuickSelfSignedX509(key: key),
              let cert = SecCertificateCreateWithData(nil, certData as CFData) else {
            throw BlazeError.underlying("Unable to construct test certificate")
        }
        var trust: SecTrust?
        SecTrustCreateWithCertificates([cert] as CFArray, SecPolicyCreateSSL(true, "api.secure.test" as CFString), &trust)
        return try #require(trust)
    }

    private func buildQuickSelfSignedX509(key: SecKey) throws -> Data {
        func derLen(_ count: Int) -> [UInt8] {
            if count < 0x80 { return [UInt8(count)] }
            var out: [UInt8] = []
            var v = count
            while v > 0 { out.insert(UInt8(v & 0xFF), at: 0); v >>= 8 }
            return [0x80 | UInt8(out.count)] + out
        }
        func seq(_ tag: UInt8 = 0x30, _ bytes: [UInt8]) -> [UInt8] {
            [tag] + derLen(bytes.count) + bytes
        }
        let pub = try #require(SecKeyCopyPublicKey(key))
        let spki = try #require(BlazeCertificatePinning.spkiData(for: pub))
        let name = seq(0x30, seq(0x31, seq(0x30, seq(0x06, [0x55, 0x04, 0x03]) + seq(0x0C, Array("test".utf8)))))
        let rsaSHA256 = seq(0x30, seq(0x06, [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B]) + [0x05, 0x00])
        let utc1 = seq(0x17, Array("240101000000Z".utf8))
        let utc2 = seq(0x17, Array("350101000000Z".utf8))
        var tbs = [UInt8]()
        tbs += seq(0xA0, seq(0x02, [0x02]))
        tbs += seq(0x02, [0x01])
        tbs += rsaSHA256
        tbs += name
        tbs += seq(0x30, utc1 + utc2)
        tbs += name
        tbs += [UInt8](spki)
        let tbsDER = seq(0x30, tbs)
        var signErr: Unmanaged<CFError>?
        let sig = try #require(SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data(tbsDER) as CFData, &signErr) as Data?)
        let sigBit = seq(0x03, [0x00] + [UInt8](sig))
        return Data(seq(0x30, tbsDER + rsaSHA256 + sigBit))
    }

    // MARK: - P0: Pinning Kill Switch

    @Test("BlazeCertificatePinning isEnabled == false short-circuits even when allHostsMustBeEvaluated is true or pins are empty")
    func certificatePinningKillSwitchPrecedence() throws {
        let trust = try makeDummySecTrust()

        let disabledWithPins = BlazeCertificatePinning(
            spkiSHA256Pins: ["invalid-pin"],
            pinnedHosts: ["api.secure.test"],
            isEnabled: false,
            pinningMode: .spki,
            allHostsMustBeEvaluated: true
        )
        #expect(disabledWithPins.evaluateTrust(trust, host: "api.secure.test").0 == .performDefaultHandling)

        let disabledEmptyPins = BlazeCertificatePinning(
            spkiSHA256Pins: [],
            pinnedHosts: ["api.secure.test"],
            isEnabled: false,
            pinningMode: .spki,
            allHostsMustBeEvaluated: true
        )
        #expect(disabledEmptyPins.evaluateTrust(trust, host: "api.secure.test").0 == .performDefaultHandling)
    }

    // MARK: - P0: DownloadRegistration Move State & Session Invalidation

    @Test("DownloadRegistration concurrent cancelAndResume surfaces BlazeError.cancelled and deletes moved file")
    func downloadRegistrationCancelDuringMoveThrowsCancelledAndCleansUp() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("blaze-dl-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dest = dir.appendingPathComponent("target.bin")
        let moveStarted = DispatchSemaphore(value: 0)
        let allowMoveFinish = DispatchSemaphore(value: 0)

        do {
            let _: BlazeDownloadResult = try await withCheckedThrowingContinuation { continuation in
                let reg = BlazeDefaultTrustDelegate.DownloadRegistration(
                    requestID: UUID(),
                    destinationURL: dest,
                    progress: { _ in },
                    continuation: continuation
                )

                DispatchQueue.global(qos: .userInitiated).async {
                    reg.performMoveIfNotCancelled {
                        moveStarted.signal()
                        _ = allowMoveFinish.wait(timeout: .now() + 2)
                        try? Data("TEMP-PAYLOAD".utf8).write(to: dest)
                        return .success(
                            BlazeDownloadResult(
                                requestID: reg.requestID,
                                fileURL: dest,
                                statusCode: 200,
                                headers: BlazeHeaders(),
                                sourceURL: nil
                            )
                        )
                    }
                }

                _ = moveStarted.wait(timeout: .now() + 2)
                reg.cancelAndResume()
                allowMoveFinish.signal()
            }
            Issue.record("Expected BlazeError.cancelled when download was cancelled mid-move")
        } catch let error as BlazeError {
            #expect(error == .cancelled)
        }

        // Brief wait for background move block cleanup to unlink `dest`.
        for _ in 0..<25 where FileManager.default.fileExists(atPath: dest.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!FileManager.default.fileExists(atPath: dest.path))
    }

    @Test("BlazeDefaultTrustDelegate didBecomeInvalidWithError fails all pending tasks and drains background handler")
    func delegateSessionInvalidationFailsPendingTasks() async throws {
        let delegate = BlazeDefaultTrustDelegate()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let bgCompleted = BlazeLock(false)
        delegate.setBackgroundCompletionHandler {
            bgCompleted.setValue(true)
        }

        let streamError = BlazeLock<Error?>(nil)
        let dummyURL = URL(string: "https://invalid-session.test/a")!
        let taskData = session.dataTask(with: dummyURL)
        let taskStream = session.dataTask(with: dummyURL)
        let taskDL = session.downloadTask(with: dummyURL)

        let stream = AsyncThrowingStream<Data, Error> { cont in
            delegate.registerStream(forTaskIdentifier: taskStream.taskIdentifier, continuation: cont)
        }

        let dataTaskResult = Task {
            try await withCheckedThrowingContinuation { cont in
                delegate.registerDataTask(
                    forTaskIdentifier: taskData.taskIdentifier,
                    registration: BlazeDefaultTrustDelegate.UploadRegistration(
                        continuation: cont
                    )
                )
            }
        }

        let dlTaskResult = Task {
            try await withCheckedThrowingContinuation { cont in
                delegate.registerDownload(
                    forTaskIdentifier: taskDL.taskIdentifier,
                    registration: BlazeDefaultTrustDelegate.DownloadRegistration(
                        requestID: UUID(),
                        destinationURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                        progress: { _ in },
                        continuation: cont
                    )
                )
            }
        }

        let streamTask = Task {
            do {
                for try await _ in stream {}
            } catch {
                streamError.setValue(error)
            }
        }

        try await Task.sleep(for: .milliseconds(20))
        delegate.urlSession(session, didBecomeInvalidWithError: URLError(.networkConnectionLost))

        do {
            _ = try await dataTaskResult.value
            Issue.record("Expected data task failure on invalidation")
        } catch let err as BlazeError {
            #expect(err != .cancelled)
        }

        do {
            _ = try await dlTaskResult.value
            Issue.record("Expected download task failure on invalidation")
        } catch let err as BlazeError {
            #expect(err != .cancelled)
        }

        await streamTask.value
        #expect(streamError.value != nil)

        await MainActor.run {}
        for _ in 0..<100 where !bgCompleted.value {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(bgCompleted.value == true)
    }

    // MARK: - P0: zlib CRC-32 & Deflate Validation

    @Test("BlazeBrotliCodec zlib crc32 and deflate validation distinguish UTF-8 passthrough from corrupt streams")
    func zlibCRC32AndDeflateValidation() throws {
        // Known IEEE 802.3 CRC-32 vector
        #expect(BlazeBrotliCodec.crc32(Data()) == 0)
        #expect(BlazeBrotliCodec.crc32(Data(), seed: 0x1234_5678) == 0x1234_5678)
        let standard = Data("123456789".utf8)
        #expect(BlazeBrotliCodec.crc32(standard) == 0xCBF4_3926)

        // Multi-chunk CRC consistency
        let partA = Data("1234".utf8)
        let partB = Data("56789".utf8)
        let seeded = BlazeBrotliCodec.crc32(partB, seed: BlazeBrotliCodec.crc32(partA))
        #expect(seeded == 0xCBF4_3926)

        // Gzip round-trip (RFC 1952 header + RFC 1951 stored DEFLATE block + IEEE CRC32 + ISIZE)
        let payload = Data(#"{"hello":"blaze","items":[1,2,3,4,5]}"#.utf8)
        let len = UInt16(payload.count)
        let nlen = ~len
        var gzipped = Data([0x1F, 0x8B, 0x08, 0x00, 0, 0, 0, 0, 0x00, 0xFF])
        gzipped.append(0x01) // BFINAL=1, BTYPE=00 (stored)
        var lenLE = len.littleEndian
        var nlenLE = nlen.littleEndian
        withUnsafeBytes(of: &lenLE) { gzipped.append(contentsOf: $0) }
        withUnsafeBytes(of: &nlenLE) { gzipped.append(contentsOf: $0) }
        gzipped.append(payload)
        var crc = BlazeBrotliCodec.crc32(payload).littleEndian
        withUnsafeBytes(of: &crc) { gzipped.append(contentsOf: $0) }
        var isize = UInt32(truncatingIfNeeded: payload.count).littleEndian
        withUnsafeBytes(of: &isize) { gzipped.append(contentsOf: $0) }

        let gunzipped = try BlazeBrotliCodec.decompressIfNeeded(gzipped, contentEncoding: "gzip", wasDecodedByTransport: false)
        #expect(gunzipped == payload)

        // Deflate already-decoded UTF-8 JSON passthrough
        let utf8JSON = Data(#"{"already":"decoded","count":42}"#.utf8)
        let passthrough = try BlazeBrotliCodec.decompressIfNeeded(utf8JSON, contentEncoding: "deflate", wasDecodedByTransport: false)
        #expect(passthrough == utf8JSON)

        // Deflate corrupt zlib-wrapped payload must throw
        let badZlib = Data([0x78, 0x9C, 0xFF, 0xFF, 0xFF, 0x00])
        #expect(throws: BlazeError.self) {
            _ = try BlazeBrotliCodec.decompressIfNeeded(badZlib, contentEncoding: "deflate", wasDecodedByTransport: false)
        }

        // Deflate binary corruption (invalid UTF-8 + invalid deflate) must throw
        let binaryGarbage = Data([0xFF, 0xFE, 0x00, 0x81, 0x82, 0x83, 0xC0, 0xC1])
        #expect(throws: BlazeError.self) {
            _ = try BlazeBrotliCodec.decompressIfNeeded(binaryGarbage, contentEncoding: "deflate", wasDecodedByTransport: false)
        }
    }

    // MARK: - P0: Chunked Stream Delegate Delivery & HTTP/3 CDN Helpers

    @Test("BlazeDefaultTrustDelegate streams incremental data chunks and Content-Type / status metadata")
    func incrementalStreamDelegateChunks() async throws {
        let delegate = BlazeDefaultTrustDelegate()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let task = session.dataTask(with: URL(string: "https://cdn-stream.test/video.mp4")!)
        let receivedResponse = BlazeLock<HTTPURLResponse?>(nil)
        let receivedChunks = BlazeLock<[Data]>([])

        let stream = AsyncThrowingStream<Data, Error> { cont in
            delegate.registerStream(
                forTaskIdentifier: task.taskIdentifier,
                acceptableStatusCodes: 200...299,
                onResponse: { res in
                    receivedResponse.setValue(res)
                },
                continuation: cont
            )
        }

        let consumeTask = Task {
            for try await chunk in stream {
                receivedChunks.withLock { $0.append(chunk) }
            }
        }

        let httpResponse = HTTPURLResponse(
            url: URL(string: "https://cdn-stream.test/video.mp4")!,
            statusCode: 206,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "video/mp4", "Content-Range": "bytes 0-9/100"]
        )!
        let decision = await withCheckedContinuation { cont in
            delegate.urlSession(session, dataTask: task, didReceive: httpResponse) { disposition in
                cont.resume(returning: disposition)
            }
        }
        #expect(decision == .allow)
        #expect(receivedResponse.value?.statusCode == 206)

        delegate.urlSession(session, dataTask: task, didReceive: Data("CHUNK1".utf8))
        delegate.urlSession(session, dataTask: task, didReceive: Data("CHUNK2".utf8))
        delegate.urlSession(session, task: task, didCompleteWithError: nil)

        try await consumeTask.value
        #expect(receivedChunks.value == [Data("CHUNK1".utf8), Data("CHUNK2".utf8)])

        // Verify CDN HTTP/3 cooldown helpers respect cooldown duration
        let lock = BlazeLock<[String: ContinuousClock.Instant]>([:])
        #expect(BlazeCDNClient.isHTTP3Allowed(forHost: "cdn.example.com", cooldownLock: lock) == true)
        BlazeCDNClient.recordHTTP3FallbackCooldown(forHost: "cdn.example.com", cooldownLock: lock, cooldownDuration: 60)
        #expect(BlazeCDNClient.isHTTP3Allowed(forHost: "cdn.example.com", cooldownLock: lock) == false)
    }

    // MARK: - P1: BlazeImage Downsampling Default & Coalescing Leader-Cancel Telemetry

    @Test("BlazeImage defaults downsampleToTargetSize to true and CDN downsamples oversized images by default")
    @MainActor
    func blazeImageDefaultDownsampling() async throws {
        let host = "img-ds-\(UUID().uuidString.lowercased()).test"
        defer { MockURLProtocol.unregister(host: host) }

        // Build a 200x200 PNG
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 200))
        let bigImage = renderer.image { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
        }
        let pngData = try #require(bigImage.pngData())

        MockURLProtocol.register(host: host) { req in
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "image/png", "Content-Length": "\(pngData.count)"]
            )!
            return (res, pngData)
        }

        let cdn = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        defer { cdn.clearCaches() }

        // Verify BlazeImage defaults downsampleToTargetSize to true
        let defaultView = BlazeImage(client: cdn, path: "/avatar.png")
        let customPlaceholderView = BlazeImage(client: cdn, path: "/avatar.png") { Color.clear }
        #expect(defaultView.downsampleToTargetSize == true)
        #expect(customPlaceholderView.downsampleToTargetSize == true)

        // BlazeCDNImageRequest keeps downsampleToTargetSize == false for backwards compat and downsamples when enabled
        let defaultReq = BlazeCDNImageRequest(path: "/avatar.png", targetPixelSize: CGSize(width: 40, height: 40))
        #expect(defaultReq.downsampleToTargetSize == false)

        let downsampledReq = BlazeCDNImageRequest(
            path: "/avatar.png",
            targetPixelSize: CGSize(width: 40, height: 40),
            downsampleToTargetSize: true
        )
        let loaded = try await cdn.loadImage(downsampledReq)
        #expect(loaded.image.size.width <= 41)
    }

    @Test("Cancelling coalesced leader keeps follower alive, preserves follower telemetry, and does not overwrite leader cancel metric")
    func coalescingLeaderCancellationAndFollowerTelemetry() async throws {
        let host = "coalesce-cancel-\(UUID().uuidString.lowercased()).test"
        defer { MockURLProtocol.unregister(host: host) }

        let hitCount = BlazeLock(0)
        MockURLProtocol.register(host: host, delay: 0.12) { req in
            hitCount.withLock { $0 += 1 }
            let body = Data(#"{"id":"shared","count":7}"#.utf8)
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (res, body)
        }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableMetricsTracking: true,
                enableRequestCoalescing: true,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        let h1 = client.enqueue(SimpleGetRequest<ItemDTO>(path: "/slow"))
        let h2 = client.enqueue(SimpleGetRequest<ItemDTO>(path: "/slow"))

        try await Task.sleep(for: .milliseconds(25))
        h1.cancel()

        do {
            _ = try await h1.value
            Issue.record("Leader h1 should have failed with cancellation")
        } catch let err as BlazeError {
            #expect(err == .cancelled)
        }

        let followerResponse = try await h2.value
        #expect(followerResponse.requestID == h2.requestID)
        #expect(followerResponse.value == ItemDTO(id: "shared", count: 7))
        #expect(hitCount.value == 1)

        let leaderMetric = await client.metrics.metric(for: h1.requestID)
        #expect(leaderMetric?.outcome == .failure(.cancelled))

        let followerMetric = await client.metrics.metric(for: h2.requestID)
        #expect(followerMetric?.outcome == .success)
        #expect((followerMetric?.networkTimeMs ?? 0) > 10)
    }

    // MARK: - P1: Mtime Touch Throttling, Connectivity Monitor & Prefetch Guard

    @Test("Disk cache throttles mtime touch writes under 60s and updates when >= 60s")
    func diskCacheMtimeTouchThrottling() async throws {
        let ns = "mtime-\(UUID().uuidString)"
        let diskCache = BlazeAPIDiskCache(namespace: ns, maxBytes: 1024 * 1024)
        defer { diskCache.clearAll() }

        let entry = BlazeCachedAPIResponse(
            data: Data("mtime-payload".utf8),
            statusCode: 200,
            headers: BlazeHeaders(),
            url: URL(string: "https://cache.test/item"),
            cachedAt: Date(),
            etag: nil,
            lastModified: nil
        )
        await diskCache.storeAsync(entry, for: "k1")

        let stem = BlazeAPIDiskCache.keyDigest(for: "k1")
        var dataFile = diskCache.directory.appendingPathComponent("\(stem).dat")

        // Backdate by 10 seconds -> hot read should NOT rewrite mtime (< 60s threshold)
        let recentPast = Date().addingTimeInterval(-10)
        var recentVals = URLResourceValues()
        recentVals.contentModificationDate = recentPast
        try dataFile.setResourceValues(recentVals)

        _ = await diskCache.entryAsync(for: "k1")
        try? await Task.sleep(for: .milliseconds(30))
        dataFile.removeCachedResourceValue(forKey: .contentModificationDateKey)
        let mtimeAfterHotRead = (try? dataFile.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        #expect((mtimeAfterHotRead?.timeIntervalSince1970 ?? 0) < Date().addingTimeInterval(-4).timeIntervalSince1970)

        // Backdate by 120 seconds -> read MUST refresh mtime (>= 60s threshold)
        let stalePast = Date().addingTimeInterval(-120)
        var staleVals = URLResourceValues()
        staleVals.contentModificationDate = stalePast
        try dataFile.setResourceValues(staleVals)

        _ = await diskCache.entryAsync(for: "k1")
        for _ in 0..<25 {
            dataFile.removeCachedResourceValue(forKey: .contentModificationDateKey)
            let updated = (try? dataFile.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if (updated?.timeIntervalSince1970 ?? 0) > stalePast.addingTimeInterval(30).timeIntervalSince1970 {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        dataFile.removeCachedResourceValue(forKey: .contentModificationDateKey)
        let finalMtime = (try? dataFile.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        #expect((finalMtime?.timeIntervalSince1970 ?? 0) > stalePast.addingTimeInterval(30).timeIntervalSince1970)
    }

    @Test("BlazeConnectivityMonitor updates() yields snapshot and terminates immediately after stop() without race hang")
    func connectivityMonitorAtomicStopAndUpdates() async {
        let monitor = BlazeConnectivityMonitor(startImmediately: false)
        monitor.stop()

        var count = 0
        for await _ in monitor.updates() {
            count += 1
        }
        #expect(count == 1)
    }

    @Test("BlazeMediaPrefetchManager resets launch flag when cancelled and prevents concurrent launch stampede")
    func mediaPrefetchCancellationAndStampedeGuard() async throws {
        let host = "prefetch-fix-\(UUID().uuidString.lowercased()).test"
        defer { MockURLProtocol.unregister(host: host) }

        let requestCount = BlazeLock(0)
        MockURLProtocol.register(host: host, delay: 0.15) { req in
            requestCount.withLock { $0 += 1 }
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/pdf"]
            )!
            return (res, Data("%PDF-1.4\n%%EOF".utf8))
        }

        let cdn = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                diskCacheNamespace: "pf-\(UUID().uuidString)",
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        defer { cdn.clearCaches() }

        let manager = BlazeMediaPrefetchManager(client: cdn)
        await manager.registerAppLaunchAssets([
            .document(BlazeDocumentRequest(path: "/guide.pdf", documentType: .pdf, loadDataIntoMemory: false))
        ])

        // 1. Cancelled app-launch prefetch must allow a subsequent non-forced retry
        let cancelledTask = Task {
            await manager.runAppLaunchPrefetch()
        }
        try await Task.sleep(for: .milliseconds(25))
        cancelledTask.cancel()
        _ = await cancelledTask.value

        // 2. Concurrent non-forced runs must stampede-guard to a single execution
        async let firstRun = manager.runAppLaunchPrefetch()
        try await Task.sleep(for: .milliseconds(20))
        async let secondRun = manager.runAppLaunchPrefetch()
        let (r1, r2) = await (firstRun, secondRun)

        #expect(r1.succeeded + r2.succeeded == 1)
        #expect(r1.failed == 0 && r2.failed == 0)

        // 3. Subsequent non-forced call returns no-op once completed
        let r3 = await manager.runAppLaunchPrefetch()
        #expect(r3.succeeded == 0 && r3.failed == 0)
    }

    // MARK: - P2: urlSessionConfigurationModifier, JSON Options & QueryBuilder Helpers

    @Test("urlSessionConfigurationModifier customizes URLSessionConfiguration on BlazeClient and BlazeCDNClient")
    func urlSessionConfigurationModifierHooks() {
        let apiModified = BlazeLock(false)
        let apiClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://cfg-api.test")!,
                urlSessionConfigurationModifier: { config in
                    config.allowsCellularAccess = false
                    config.httpMaximumConnectionsPerHost = 12
                    apiModified.setValue(true)
                }
            ),
            startNetworkMonitor: false
        )
        #expect(apiModified.value == true)
        #expect(apiClient.session.configuration.allowsCellularAccess == false)
        #expect(apiClient.session.configuration.httpMaximumConnectionsPerHost == 12)

        let cdnModified = BlazeLock(false)
        let cdnClient = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://cfg-cdn.test")!,
                diskCacheNamespace: "cfg-\(UUID().uuidString)",
                urlSessionConfigurationModifier: { config in
                    config.allowsExpensiveNetworkAccess = false
                    cdnModified.setValue(true)
                }
            ),
            startNetworkMonitor: false
        )
        defer { cdnClient.clearCaches() }
        #expect(cdnModified.value == true)
        #expect(cdnClient.session.configuration.allowsExpensiveNetworkAccess == false)
    }

    @Test("BlazeJSONDecodingOptions supports JSON5, nonConformingFloats, dataDecodingStrategy, and userInfo on both engines")
    func extendedJSONDecodingOptions() throws {
        struct ExtendedModel: Decodable, Equatable {
            let value: Double
            let payload: Data
            let tagged: String

            enum CodingKeys: String, CodingKey { case value, payload }

            init(from decoder: any Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                value = try c.decode(Double.self, forKey: .value)
                payload = try c.decode(Data.self, forKey: .payload)
                let key = CodingUserInfoKey(rawValue: "tag")!
                tagged = (decoder.userInfo[key] as? String) ?? "missing"
            }
        }

        let userInfoKey = CodingUserInfoKey(rawValue: "tag")!
        let floatAndUserInfoOptions = BlazeJSONDecodingOptions(
            dataDecodingStrategy: .custom { decoder in
                let raw = try decoder.singleValueContainer().decode(String.self)
                return Data(raw.reversed().map { UInt8($0.asciiValue ?? 0) })
            },
            nonConformingFloatDecodingStrategy: .convertFromString(
                positiveInfinity: "INF",
                negativeInfinity: "-INF",
                nan: "NaN"
            ),
            userInfo: [userInfoKey: "custom-tag"]
        )
        let jsonData = Data(#"{"value":"INF","payload":"cba"}"#.utf8)

        for useZippy in [false, true] {
            let parser = BlazeJSONParser(useZippyJSON: useZippy, options: floatAndUserInfoOptions)
            let decoded = try parser.decode(ExtendedModel.self, from: jsonData)
            #expect(decoded.value == .infinity)
            #expect(String(decoding: decoded.payload, as: UTF8.self) == "abc")
            #expect(decoded.tagged == "custom-tag")
        }

        // JSON5 comments & trailing commas must work cleanly even when useZippyJSON == true
        let json5Options = BlazeJSONDecodingOptions(allowsJSON5: true)
        let json5Payload = Data("""
        {
          // JSON5 comment
          id: "j5",
          count: 9,
        }
        """.utf8)
        for useZippy in [false, true] {
            let parser = BlazeJSONParser(useZippyJSON: useZippy, options: json5Options)
            let item = try parser.decode(ItemDTO.self, from: json5Payload)
            #expect(item == ItemDTO(id: "j5", count: 9))
        }
        #expect(json5Options.cacheKeyToken != BlazeJSONDecodingOptions.default.cacheKeyToken)
    }

    @Test("BlazeQueryBuilder addingArray and adding(contentsOf pairs:) preserve clean query encoding")
    func queryBuilderArrayAndPairsHelpers() throws {
        let base = URL(string: "https://api.example.com")!
        let url = try BlazeQueryBuilder.ordered()
            .addingArray("tag", ["swift", "", "ios"])
            .addingArray("id", [10, 20])
            .adding(contentsOf: [("page", "1"), ("empty", nil), ("filter", "active")])
            .buildURL(baseURL: base, relativePath: "/search")

        #expect(url.absoluteString == "https://api.example.com/search?tag=swift&tag=ios&id=10&id=20&page=1&filter=active")
    }
}
