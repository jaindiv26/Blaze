#if canImport(SwiftUI)
import Nuke
import SwiftUI

/// SwiftUI CDN image view powered by `BlazeCDNClient` and Nuke:
/// - Automatically computes pixel size from layout geometry * `@Environment(\.displayScale)`
/// - Snaps dimensions into deterministic CDN buckets (`BlazeImageBucketPolicy`)
/// - Selects AVIF on iOS 18+ and WebP below iOS 18 with sorted query parameters & isolated CDN headers
/// - Releases offscreen in-memory bitmaps on `BlazeCDNClient.didPurgeMemoryNotification` (OOM warnings)
///   and seamlessly reloads from disk cache when returning on screen
public struct BlazeImage<Placeholder: View>: View {
    private let client: BlazeCDNClient
    private let path: String
    private let formatOverride: BlazeImageFormat?
    private let qualityOverride: Int?
    private let query: BlazeQueryBuilder
    private let headers: BlazeHeaders
    private let hostOverride: String?
    private let priority: BlazeExecutionPriority?
    private let contentMode: ContentMode
    private let onFailure: (@MainActor @Sendable (any Error) -> Void)?
    private let placeholder: () -> Placeholder

    @Environment(\.displayScale) private var displayScale
    @State private var loadedImage: PlatformImage?
    @State private var loadedIdentity = ""
    @State private var isVisible = false
    @State private var needsReloadOnAppear = false
    @State private var reloadToken = 0

    public init(
        client: BlazeCDNClient,
        path: String,
        formatOverride: BlazeImageFormat? = nil,
        qualityOverride: Int? = nil,
        query: BlazeQueryBuilder = BlazeQueryBuilder(),
        headers: BlazeHeaders = BlazeHeaders(),
        hostOverride: String? = nil,
        priority: BlazeExecutionPriority? = nil,
        contentMode: ContentMode = .fill,
        onFailure: (@MainActor @Sendable (any Error) -> Void)? = nil,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.client = client
        self.path = path
        self.formatOverride = formatOverride
        self.qualityOverride = qualityOverride
        self.query = query
        self.headers = headers
        self.hostOverride = hostOverride
        self.priority = priority
        self.contentMode = contentMode
        self.onFailure = onFailure
        self.placeholder = placeholder
    }

    public var body: some View {
        GeometryReader { proxy in
            let pixelSize = CGSize(
                width: max(0, proxy.size.width * displayScale),
                height: max(0, proxy.size.height * displayScale)
            )
            let assetIdentity = "\(path)|\(Int(pixelSize.width))x\(Int(pixelSize.height))"
            let loadKey = "\(assetIdentity)|\(reloadToken)"

            ZStack {
                if let loadedImage {
                    platformImageView(loadedImage)
                        .resizable()
                        .aspectRatio(contentMode: contentMode)
                } else {
                    placeholder()
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipped()
            .onAppear {
                isVisible = true
                if needsReloadOnAppear {
                    needsReloadOnAppear = false
                    reloadToken &+= 1
                }
            }
            .onDisappear {
                isVisible = false
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: BlazeCDNClient.didPurgeMemoryNotification,
                    object: client
                )
                .receive(on: DispatchQueue.main)
            ) { _ in
                if !isVisible {
                    loadedImage = nil
                    needsReloadOnAppear = true
                }
            }
            .task(id: loadKey) {
                if loadedIdentity != assetIdentity {
                    loadedImage = nil
                    loadedIdentity = assetIdentity
                    needsReloadOnAppear = false
                }
                let targetSize: CGSize? = (pixelSize.width > 0 && pixelSize.height > 0) ? pixelSize : nil
                let request = BlazeCDNImageRequest(
                    path: path,
                    targetPixelSize: targetSize,
                    formatOverride: formatOverride,
                    qualityOverride: qualityOverride,
                    query: query,
                    headers: headers,
                    hostOverride: hostOverride,
                    priority: priority
                )
                do {
                    let result = try await client.loadImage(request)
                    if !Task.isCancelled {
                        loadedImage = result.image
                    }
                } catch {
                    if !Task.isCancelled {
                        onFailure?(error)
                    }
                }
            }
        }
    }

    private func platformImageView(_ image: PlatformImage) -> Image {
        #if canImport(UIKit)
        Image(uiImage: image)
        #elseif canImport(AppKit)
        Image(nsImage: image)
        #endif
    }
}

public extension BlazeImage where Placeholder == Color {
    init(
        client: BlazeCDNClient,
        path: String,
        formatOverride: BlazeImageFormat? = nil,
        qualityOverride: Int? = nil,
        query: BlazeQueryBuilder = BlazeQueryBuilder(),
        headers: BlazeHeaders = BlazeHeaders(),
        hostOverride: String? = nil,
        priority: BlazeExecutionPriority? = nil,
        contentMode: ContentMode = .fill,
        onFailure: (@MainActor @Sendable (any Error) -> Void)? = nil
    ) {
        self.init(
            client: client,
            path: path,
            formatOverride: formatOverride,
            qualityOverride: qualityOverride,
            query: query,
            headers: headers,
            hostOverride: hostOverride,
            priority: priority,
            contentMode: contentMode,
            onFailure: onFailure,
            placeholder: { Color.gray.opacity(0.15) }
        )
    }
}
#endif
