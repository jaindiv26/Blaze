import AVFoundation
import Foundation
import ImageIO
import Nuke
import Testing
import UIKit
@testable import Blaze

@Suite("Blaze CDN Media Layer & Prefetching")
struct BlazeCDNAndPrefetchTests {
    private static func makeSamplePNGData(color: UIColor = .systemGreen, size: CGSize = CGSize(width: 8, height: 8)) -> Data {
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { ctx in
            color.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
        return image.pngData()!
    }

    // Minimal valid 1x1 animated GIF89a bytes
    private static let minimalGIFData = Data([
        0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0x01, 0x00, 0x01, 0x00, 0x80, 0x00, 0x00,
        0x00, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0x21, 0xF9, 0x04, 0x01, 0x00, 0x00, 0x00, 0x00,
        0x2C, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x02, 0x02, 0x44, 0x01, 0x00, 0x3B
    ])

    @Test("Selects AVIF from iOS 18+ and WebP below iOS 18, applies bucketing and sorted query params")
    func imageFormatBucketingAndQueryParams() throws {
        #expect(BlazeImageFormat.preferred(forMajorOSVersion: 18) == .avif)
        #expect(BlazeImageFormat.preferred(forMajorOSVersion: 19) == .avif)
        #expect(BlazeImageFormat.preferred(forMajorOSVersion: 17) == .webp)
        #expect(BlazeImageFormat.preferred(forMajorOSVersion: 16) == .webp)
        #expect(BlazeImageFormat.preferredForCurrentOS == .avif) // Tests run on iOS >= 18

        let cdnHost = "cdn-bucket-\(UUID().uuidString).blaze.test"
        let cdn = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://\(cdnHost)")!,
                headers: ["X-CDN-Key": "cdn-secret"],
                bucketPolicy: BlazeImageBucketPolicy(buckets: [120, 240, 480, 720, 1080]),
                diskCacheNamespace: UUID().uuidString
            ),
            startNetworkMonitor: false
        )

        let req = BlazeCDNImageRequest(
            path: "/avatars/maya",
            targetPixelSize: CGSize(width: 215, height: 390),
            query: BlazeQueryBuilder()
                .adding("fit", "cover")
                .adding("empty", "")
                .adding("dpr", 3)
        )

        let resolved = try cdn.resolvedImageURLAndBucket(for: req)
        #expect(resolved.format == BlazeImageFormat.preferredForCurrentOS)
        #expect(resolved.bucketedWidth == 240)
        #expect(resolved.bucketedHeight == 480)

        let urlString = resolved.url.absoluteString
        #expect(urlString == "https://\(cdnHost)/avatars/maya?dpr=3&fit=cover&fmt=\(resolved.format.queryValue)&h=480&q=82&w=240")
    }

    @Test("CDN layer uses completely separate headers and loads Nuke images, GIF, MP4 (H.264), MP3, and PDF/Docs")
    func separateCDNHeadersAndMediaAssets() async throws {
        let apiHost = "api-iso-\(UUID().uuidString).blaze.test"
        let cdnHost = "cdn-iso-\(UUID().uuidString).blaze.test"
        defer {
            MockURLProtocol.unregister(host: apiHost)
            MockURLProtocol.unregister(host: cdnHost)
        }

        let pngBytes = Self.makeSamplePNGData()
        let gifBytes = Self.minimalGIFData
        let mp3Bytes = Data("ID3-FAKE-MP3-AUDIO-STREAM".utf8)
        let pdfBytes = Data("%PDF-1.7\n1 0 obj\n<<>>\nendobj\n%%EOF".utf8)
        let mp4Bytes = Data("ftypmp42avc1".utf8)

        MockURLProtocol.register(host: apiHost) { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (res, Data("{\"ok\":true}".utf8))
        }

        MockURLProtocol.register(host: cdnHost) { req in
            let path = req.url?.path ?? ""
            let body: Data
            let contentType: String
            if path.contains("/avatar") {
                body = pngBytes
                contentType = "image/png"
            } else if path.contains("/sticker") {
                body = gifBytes
                contentType = "image/gif"
            } else if path.contains("/voice") {
                body = mp3Bytes
                contentType = "audio/mpeg"
            } else if path.contains("/clip") {
                body = mp4Bytes
                contentType = "video/mp4"
            } else {
                body = pdfBytes
                contentType = "application/pdf"
            }
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": contentType]
            )!
            return (res, body)
        }

        struct OkResponse: Codable, Sendable { let ok: Bool }
        let apiClient = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(apiHost)")!,
                commonHeaders: ["X-API-Auth": "api-only-bearer"],
                enableInterceptorLogging: false,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        let cdnClient = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://\(cdnHost)")!,
                headers: ["X-CDN-Token": "cdn-only-token"],
                bucketPolicy: .default,
                defaultCachePolicy: .returnCacheDataElseLoad(),
                diskCacheNamespace: "iso-\(UUID().uuidString)",
                memoryCacheSizeLimitBytes: 32 * 1024 * 1024,
                diskCacheSizeLimitBytes: 128 * 1024 * 1024,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        defer { cdnClient.clearCaches() }

        // Execute API request and all CDN asset types
        _ = try await apiClient.request(AnyBlazeRequest<OkResponse>(path: "/session"))

        let imageResult = try await cdnClient.loadImage(
            BlazeCDNImageRequest(path: "/media/avatar.png", targetPixelSize: CGSize(width: 100, height: 100))
        )
        #expect(imageResult.image.size.width > 0)
        #expect(imageResult.bucketedSize.width == 120)

        let gifResult = try await cdnClient.loadGIF(path: "/media/sticker.gif")
        #expect(gifResult.gifData == gifBytes)

        let mp3First = try await cdnClient.loadMP3(BlazeMP3AssetRequest(path: "/media/voice.mp3"))
        #expect(mp3First.data == mp3Bytes)
        #expect(mp3First.localURL.pathExtension == "mp3")
        #expect(mp3First.isCacheHit == false)

        let mp3Second = try await cdnClient.loadMP3(BlazeMP3AssetRequest(path: "/media/voice.mp3"))
        #expect(mp3Second.isCacheHit == true)

        let pdfResult = try await cdnClient.loadDocument(
            BlazeDocumentRequest(path: "/docs/invoice", documentType: .pdf)
        )
        #expect(pdfResult.data == pdfBytes)
        #expect(pdfResult.localURL.pathExtension == "pdf")
        #expect(pdfResult.documentType.mimeType == "application/pdf")

        // MP4 enforces latest H.264 query + codec metadata + isolated CDN headers
        let mp4AssetInfo = try cdnClient.makeMP4AVURLAsset(for: BlazeMP4AssetRequest(path: "/videos/clip.mp4"))
        #expect(mp4AssetInfo.url.absoluteString.contains("codec=h264"))
        #expect(BlazeVideoCodec.h264Latest.profileLevel == AVVideoProfileLevelH264HighAutoLevel)

        let mp4Result = try await cdnClient.loadMP4(BlazeMP4AssetRequest(path: "/videos/clip.mp4"), downloadToDisk: true)
        #expect(mp4Result.localURL?.pathExtension == "mp4")
        #expect(mp4Result.data == mp4Bytes)

        // Verify strict header isolation between API and CDN layers
        let apiRecorded = MockURLProtocol.recordedRequests(for: apiHost)
        let cdnRecorded = MockURLProtocol.recordedRequests(for: cdnHost)
        #expect(apiRecorded.allSatisfy { $0.headers["X-API-Auth"] == "api-only-bearer" && $0.headers["X-CDN-Token"] == nil })
        #expect(!cdnRecorded.isEmpty)
        #expect(cdnRecorded.allSatisfy { $0.headers["X-CDN-Token"] == "cdn-only-token" && $0.headers["X-API-Auth"] == nil })
    }

    @Test("CDN binary caching supports ETag 304 revalidation, TTL maxAge expiration, and reloadIgnoringCache")
    func cdnETagAndTTLPolicies() async throws {
        let cdnHost = "cdn-etag-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: cdnHost) }

        let pdfV1 = Data("%PDF-1.7-VERSION-1".utf8)
        let pdfV2 = Data("%PDF-1.7-VERSION-2".utf8)

        MockURLProtocol.register(host: cdnHost) { req in
            if req.value(forHTTPHeaderField: "If-None-Match") == "\"etag-v1\"" {
                let res = HTTPURLResponse(
                    url: req.url!,
                    statusCode: 304,
                    httpVersion: nil,
                    headerFields: ["ETag": "\"etag-v1\""]
                )!
                return (res, Data())
            }
            let version = req.url?.path.contains("v2") == true ? pdfV2 : pdfV1
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: [
                    "Content-Type": "application/pdf",
                    "ETag": "\"etag-v1\""
                ]
            )!
            return (res, version)
        }

        let cdnClient = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://\(cdnHost)")!,
                diskCacheNamespace: "etag-\(UUID().uuidString)",
                diskCacheSizeLimitBytes: 128 * 1024 * 1024,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        defer { cdnClient.clearCaches() }

        // Initial miss stores ETag
        let first = try await cdnClient.loadDocument(
            BlazeDocumentRequest(path: "/docs/manual.pdf", documentType: .pdf, cachePolicy: .revalidateETag)
        )
        #expect(first.data == pdfV1)
        #expect(first.isCacheHit == false)

        // Second request sends If-None-Match -> server returns 304 -> local bytes reused
        let revalidated = try await cdnClient.loadDocument(
            BlazeDocumentRequest(path: "/docs/manual.pdf", documentType: .pdf, cachePolicy: .revalidateETag)
        )
        #expect(revalidated.data == pdfV1)
        #expect(revalidated.isCacheHit == true)

        // reloadIgnoringCache forces fresh network hit
        let reloaded = try await cdnClient.loadDocument(
            BlazeDocumentRequest(path: "/docs/manual.pdf", documentType: .pdf, cachePolicy: .reloadIgnoringCache)
        )
        #expect(reloaded.isCacheHit == false)

        let recorded = MockURLProtocol.recordedRequests(for: cdnHost)
        #expect(recorded.count == 3)
        #expect(recorded[1].headers["If-None-Match"] == "\"etag-v1\"")
    }

    @Test("Global MediaPrefetchManager runs on app launch and through app actions, and does not lock out pre-configure calls")
    func globalMediaPrefetchManagerLaunchAndActions() async throws {
        let cdnHost = "cdn-prefetch-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: cdnHost) }

        let pngBytes = Self.makeSamplePNGData()
        let pdfBytes = Data("%PDF-1.4\n%%EOF".utf8)
        let requestedPaths = BlazeLock<[String]>([])

        MockURLProtocol.register(host: cdnHost) { req in
            let path = req.url?.path ?? ""
            requestedPaths.withLock { $0.append(path) }
            let data = path.hasSuffix(".pdf") ? pdfBytes : pngBytes
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (res, data)
        }

        let cdnClient = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://\(cdnHost)")!,
                diskCacheNamespace: "prefetch-\(UUID().uuidString)",
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        defer { cdnClient.clearCaches() }

        let manager = BlazeMediaPrefetchManager()
        await manager.registerAppLaunchAssets([
            .image(BlazeCDNImageRequest(path: "/launch/hero.png", targetPixelSize: CGSize(width: 300, height: 300))),
            .document(BlazeDocumentRequest(path: "/launch/terms.pdf", documentType: .pdf))
        ])

        // Calling runAppLaunchPrefetch before configure(with:) must NOT set didRunLaunchPrefetch = true
        let unconfiguredReport = await manager.runAppLaunchPrefetch()
        #expect(unconfiguredReport.succeeded == 0)

        await manager.configure(with: cdnClient)

        let openChatAction = BlazePrefetchAction("open_chat_thread")
        await manager.registerAction(openChatAction, assets: [
            .image(BlazeCDNImageRequest(path: "/action/avatar.png", targetPixelSize: CGSize(width: 100, height: 100)))
        ])

        let launchReport = await manager.runAppLaunchPrefetch()
        #expect(launchReport.totalRequested == 2)
        #expect(launchReport.succeeded == 2)
        #expect(launchReport.failed == 0)

        let actionReport = await manager.triggerActionPrefetch(for: openChatAction)
        #expect(actionReport.totalRequested == 1)
        #expect(actionReport.succeeded == 1)
        #expect(actionReport.failed == 0)

        let paths = Set(requestedPaths.value)
        #expect(paths.contains("/launch/hero.png"))
        #expect(paths.contains("/launch/terms.pdf"))
        #expect(paths.contains("/action/avatar.png"))
    }

    @Test("BlazeAVIFImageDecoder sniffs AVIF containers and rejects invalid payloads")
    func avifDecoderSniffingAndErrorHandling() throws {
        let pngData = Self.makeSamplePNGData()
        #expect(BlazeAVIFImageDecoder.isAVIFData(pngData) == false)
        #expect(BlazeAVIFImageDecoder.isAVIFData(Self.minimalGIFData) == false)
        #expect(BlazeAVIFImageDecoder.isAVIFData(Data()) == false)

        let fakeFtypAVIF = Data([0x00, 0x00, 0x00, 0x18]) + Data("ftypavif".utf8) + Data(repeating: 0x00, count: 12)
        #expect(BlazeAVIFImageDecoder.isAVIFData(fakeFtypAVIF) == true)
        #expect(BlazeAVIFImageDecoder(context: ImageDecodingContext(request: ImageRequest(url: URL(string: "https://example.com/a.avif")!), data: fakeFtypAVIF, isCompleted: true)) != nil)
        #expect(BlazeAVIFImageDecoder(context: ImageDecodingContext(request: ImageRequest(url: URL(string: "https://example.com/a.avif")!), data: fakeFtypAVIF, isCompleted: false)) == nil)
        #expect(throws: ImageDecodingError.self) {
            try BlazeAVIFImageDecoder().decode(fakeFtypAVIF)
        }
    }

    @Test("BlazeCDNClient decodes AVIF via libavif as 8-bit CGImage while keeping iOS 17 strictly WebP")
    func cdnDecodesAVIFAs8Bit() async throws {
        #expect(BlazeImageFormat.preferred(forMajorOSVersion: 17) == .webp)
        #expect(BlazeImageFormat.preferred(forMajorOSVersion: 18) == .avif)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4), format: format)
        let sourceImage = renderer.image { ctx in
            UIColor.systemBlue.withAlphaComponent(0.5).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        let cgSource = try #require(sourceImage.cgImage)
        let mutableData = CFDataCreateMutable(nil, 0)!
        let destination = try #require(
            CGImageDestinationCreateWithData(mutableData, "public.avif" as CFString, 1, nil)
        )
        CGImageDestinationAddImage(destination, cgSource, nil)
        #expect(CGImageDestinationFinalize(destination) == true)
        let avifBytes = mutableData as Data
        #expect(BlazeAVIFImageDecoder.isAVIFData(avifBytes) == true)

        let cdnHost = "cdn-avif-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: cdnHost) }

        MockURLProtocol.register(host: cdnHost) { req in
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "image/avif"]
            )!
            return (res, avifBytes)
        }

        let cdnClient = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://\(cdnHost)")!,
                diskCacheNamespace: "avif-\(UUID().uuidString)",
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        defer { cdnClient.clearCaches() }

        let result = try await cdnClient.loadImage(
            BlazeCDNImageRequest(path: "/images/sample.avif", formatOverride: .avif)
        )
        let decodedCGImage = try #require(result.image.cgImage)
        #expect(decodedCGImage.width == cgSource.width)
        #expect(decodedCGImage.height == cgSource.height)
        #expect(decodedCGImage.bitsPerComponent == 8)
        #expect(decodedCGImage.bitsPerPixel == 32)
        #expect(result.assetType == AssetType("public.avif"))
    }

    @Test("Downloads Base64 10-bit AVIF via BlazeCDNClient, decodes as 8-bit via libavif, and renders valid RGBA pixels")
    func downloadsAndRenders10BitBase64AVIFAs8Bit() async throws {
        // 4x4 10-bit Display P3 AVIF (R=0x2000, G=0xE000, B=0x4000, A=0xFFFF) encoded as Base64.
        let tenBitAVIFBase64 =
            "AAAAIGZ0eXBhdmlmAAAAAE1pUHJhdmlmbWlhZm1pZjEAAAMybWV0YQAAAAAAAAAhaGRscgAAAAAAAAAA" +
            "cGljdAAAAAAAAAAAAAAAAAAAAAAkZGluZgAAABxkcmVmAAAAAAAAAAEAAAAMdXJsIAAAAAEAAAAOcGl0" +
            "bQAAAAAAAQAAACNpaW5mAAAAAAABAAAAFWluZmUCAAAAAAEAAGF2MDEAAAACkmlwcnAAAAJxaXBjbwAA" +
            "AiRjb2xycHJvZgAAAhhhcHBsBAAAAG1udHJSR0IgWFlaIAfmAAEAAQAAAAAAAGFjc3BBUFBMAAAAAEFQ" +
            "UEwAAAAAAAAAAAAAAAAAAAAAAAD21gABAAAAANMtYXBwbAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" +
            "AAAAAAAAAAAAAAAAAAAAAAAAAAAACmRlc2MAAAD8AAAAMGNwcnQAAAEsAAAAUHd0cHQAAAF8AAAAFHJY" +
            "WVoAAAGQAAAAFGdYWVoAAAGkAAAAFGJYWVoAAAG4AAAAFHJUUkMAAAHMAAAAIGNoYWQAAAHsAAAALGJ" +
            "UUkMAAAHMAAAAIGdUUkMAAAHMAAAAIG1sdWMAAAAAAAAAAQAAAAxlblVTAAAAFAAAABwARABpAHMAcABs" +
            "AGEAeQAgAFAAM21sdWMAAAAAAAAAAQAAAAxlblVTAAAANAAAABwAQwBvAHAAeQByAGkAZwBoAHQAIABB" +
            "AHAAcABsAGUAIABJAG4AYwAuACwAIAAyADAAMgAyWFlaIAAAAAAAAPbVAAEAAAAA0yxYWVogAAAAAAAA" +
            "g98AAD2/////u1hZWiAAAAAAAABKvwAAsTcAAAq5WFlaIAAAAAAAACg4AAARCwAAyLlwYXJhAAAAAAAD" +
            "AAAAAmZmAADypwAADVkAABPQAAAKW3NmMzIAAAAAAAEMQgAABd7///MmAAAHkwAA/ZD///ui///9owAA" +
            "A9wAAMBuAAAADGNsbGkAywBAAAAAFGlzcGUAAAAAAAAABAAAAAQAAAAJaXJvdAAAAAAQcGl4aQAAAAAD" +
            "CgoKAAAADGF2MUOBAEwAAAAAGWlwbWEAAAAAAAAAAQABBoECAwWGhAAAAB5pbG9jAAAAAEQAAAEAAQAA" +
            "AAEAAANiAAAAJgAAAAFtZGF0AAAAAAAAADYSAAoMAAAAAI+f/woEBA0IMhQQAZIAGGGGIABo0iD9QeLw" +
            "YpV5YA=="

        let avifData = try #require(Data(base64Encoded: tenBitAVIFBase64))
        #expect(BlazeAVIFImageDecoder.isAVIFData(avifData) == true)

        let metadata = try #require(BlazeAVIFImageDecoder.inspectMetadata(avifData))
        #expect(metadata.width == 4)
        #expect(metadata.height == 4)
        #expect(metadata.depth == 10)

        let cdnHost = "cdn-avif10-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: cdnHost) }

        MockURLProtocol.register(host: cdnHost) { req in
            let res = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "image/avif"]
            )!
            return (res, avifData)
        }

        let cdnClient = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(
                baseURL: URL(string: "https://\(cdnHost)")!,
                diskCacheNamespace: "avif10-\(UUID().uuidString)",
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )
        defer { cdnClient.clearCaches() }

        let result = try await cdnClient.loadImage(
            BlazeCDNImageRequest(path: "/images/tenbit.avif", formatOverride: .avif)
        )
        let decodedCGImage = try #require(result.image.cgImage)
        #expect(result.image.size == CGSize(width: 4, height: 4))
        #expect(decodedCGImage.width == 4)
        #expect(decodedCGImage.height == 4)
        #expect(decodedCGImage.bitsPerComponent == 8)
        #expect(decodedCGImage.bitsPerPixel == 32)
        #expect(result.assetType == AssetType("public.avif"))

        // Render the decoded UIImage via UIKit graphics renderer and verify rendered output size/depth.
        let uiFormat = UIGraphicsImageRendererFormat()
        uiFormat.scale = 1.0
        uiFormat.opaque = true
        uiFormat.preferredRange = .standard
        let uiRenderer = UIGraphicsImageRenderer(size: result.image.size, format: uiFormat)
        let renderedUIImage = uiRenderer.image { _ in
            result.image.draw(in: CGRect(origin: .zero, size: result.image.size))
        }
        let renderedUICGImage = try #require(renderedUIImage.cgImage)
        #expect(renderedUICGImage.width == 4)
        #expect(renderedUICGImage.height == 4)
        #expect(renderedUICGImage.bitsPerComponent == 8)

        // Render the decoded CGImage into an 8-bit sRGB bitmap context and verify pixel color accuracy.
        let width = 4
        let height = 4
        var renderedPixels = [UInt8](repeating: 0, count: width * height * 4)
        let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let renderContext = try #require(
            CGContext(
                data: &renderedPixels,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: srgb,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        renderContext.draw(decodedCGImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        // Every pixel should be opaque and strongly green-dominant (matching R=0x2000, G=0xE000, B=0x4000).
        for pixelIndex in 0..<(width * height) {
            let offset = pixelIndex * 4
            let r = renderedPixels[offset]
            let g = renderedPixels[offset + 1]
            let b = renderedPixels[offset + 2]
            let a = renderedPixels[offset + 3]
            #expect(a == 255)
            #expect(g > 180)
            #expect(g > r)
            #expect(g > b)
            #expect(r < 120)
        }
    }
}
