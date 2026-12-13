import Nuke
import SwiftUI
import UIKit

private struct BlazeImageIdentity: Equatable, Sendable {
    let path: String
    let pixelWidth: Int
    let pixelHeight: Int
    let formatOverride: BlazeImageFormat?
    let qualityOverride: Int?
    let downsampleToTargetSize: Bool
    let query: BlazeQueryBuilder
    let headers: BlazeHeaders
    let hostOverride: String?
    let priority: BlazeExecutionPriority?

    func hasSameRequestParameters(as other: BlazeImageIdentity) -> Bool {
        path == other.path &&
        formatOverride == other.formatOverride &&
        qualityOverride == other.qualityOverride &&
        downsampleToTargetSize == other.downsampleToTargetSize &&
        query == other.query &&
        headers == other.headers &&
        hostOverride == other.hostOverride &&
        priority == other.priority
    }
}

private struct BlazeImageLoadTrigger: Equatable, Sendable {
    let hasMeasuredBounds: Bool
    let identity: BlazeImageIdentity
    let reloadToken: Int
}

@MainActor
internal final class BlazeImagePurgeObserver {
    nonisolated(unsafe) private weak var observingClient: BlazeCDNClient?
    var onPurge: (() -> Void)?

    func configure(client: BlazeCDNClient, onPurge: @escaping () -> Void) {
        self.onPurge = onPurge
        if observingClient !== client {
            NotificationCenter.default.removeObserver(self)
            observingClient = client
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handlePurgeNotification),
                name: BlazeCDNClient.didPurgeMemoryNotification,
                object: client
            )
        }
    }

    @objc nonisolated private func handlePurgeNotification(_ notification: Notification) {
        Task { @MainActor [weak self] in
            self?.onPurge?()
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }
}

/// SwiftUI CDN image view powered by `BlazeCDNClient` and Nuke:
/// - Measures target bounds non-greedily via background geometry * `@Environment(\.displayScale)`
/// - Snaps dimensions into deterministic CDN buckets (`BlazeImageBucketPolicy`)
/// - Selects AVIF on iOS 18+ and WebP below iOS 18 with sorted query parameters & isolated CDN headers
/// - Reloads automatically when `path`, `query`, `headers`, `hostOverride`, `formatOverride`, `qualityOverride`,
///   `priority`, or target bucketed layout dimensions change
/// - Releases offscreen in-memory bitmaps on `BlazeCDNClient.didPurgeMemoryNotification` (OOM warnings)
///   and seamlessly reloads from disk cache when returning on screen
public struct BlazeImage<Placeholder: View>: View {
    private let client: BlazeCDNClient
    private let path: String
    private let formatOverride: BlazeImageFormat?
    private let qualityOverride: Int?
    internal let downsampleToTargetSize: Bool
    private let query: BlazeQueryBuilder
    private let headers: BlazeHeaders
    private let hostOverride: String?
    private let priority: BlazeExecutionPriority?
    private let contentMode: ContentMode
    private let onFailure: (@MainActor @Sendable (any Error) -> Void)?
    private let placeholder: () -> Placeholder

    @Environment(\.displayScale) private var displayScale
    @State private var measuredSize: CGSize = .zero
    @State private var hasMeasuredBounds = false
    @State private var loadedImage: PlatformImage?
    @State private var loadedIdentity: BlazeImageIdentity?
    @State private var isVisible = false
    @State private var needsReloadOnAppear = false
    @State private var reloadToken = 0
    @State private var purgeObserver = BlazeImagePurgeObserver()

    public init(
        client: BlazeCDNClient,
        path: String,
        formatOverride: BlazeImageFormat? = nil,
        qualityOverride: Int? = nil,
        downsampleToTargetSize: Bool = true,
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
        self.downsampleToTargetSize = downsampleToTargetSize
        self.query = query
        self.headers = headers
        self.hostOverride = hostOverride
        self.priority = priority
        self.contentMode = contentMode
        self.onFailure = onFailure
        self.placeholder = placeholder
    }

    public var body: some View {
        let pixelSize = CGSize(
            width: max(0, measuredSize.width * displayScale),
            height: max(0, measuredSize.height * displayScale)
        )
        let rawPixelWidth = Int(pixelSize.width)
        let rawPixelHeight = Int(pixelSize.height)
        let bucketPolicy = client.configuration.bucketPolicy
        let identity = BlazeImageIdentity(
            path: path,
            pixelWidth: bucketPolicy.bucketedDimension(for: pixelSize.width) ?? rawPixelWidth,
            pixelHeight: bucketPolicy.bucketedDimension(for: pixelSize.height) ?? rawPixelHeight,
            formatOverride: formatOverride,
            qualityOverride: qualityOverride,
            downsampleToTargetSize: downsampleToTargetSize,
            query: query,
            headers: headers,
            hostOverride: hostOverride,
            priority: priority
        )

        ZStack {
            if let loadedImage {
                Image(uiImage: loadedImage)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                placeholder()
            }
        }
        .clipped()
        .onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { newSize in
            updateMeasuredSize(newSize)
        }
        .onAppear {
            isVisible = true
            purgeObserver.configure(client: client) {
                if !isVisible {
                    loadedImage = nil
                    needsReloadOnAppear = true
                }
            }
            if needsReloadOnAppear {
                needsReloadOnAppear = false
                reloadToken &+= 1
            }
        }
        .onDisappear {
            isVisible = false
        }
        .task(id: BlazeImageLoadTrigger(hasMeasuredBounds: hasMeasuredBounds, identity: identity, reloadToken: reloadToken)) {
            guard hasMeasuredBounds, pixelSize.width > 0, pixelSize.height > 0 else { return }
            if loadedIdentity != identity {
                if loadedIdentity?.hasSameRequestParameters(as: identity) != true {
                    loadedImage = nil
                }
                loadedIdentity = identity
                needsReloadOnAppear = false
            }
            let request = BlazeCDNImageRequest(
                path: path,
                targetPixelSize: pixelSize,
                downsampleToTargetSize: downsampleToTargetSize,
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

    private func updateMeasuredSize(_ newSize: CGSize) {
        if !hasMeasuredBounds {
            hasMeasuredBounds = true
        }
        if measuredSize != newSize {
            measuredSize = newSize
        }
    }
}

public extension BlazeImage where Placeholder == Color {
    init(
        client: BlazeCDNClient,
        path: String,
        formatOverride: BlazeImageFormat? = nil,
        qualityOverride: Int? = nil,
        downsampleToTargetSize: Bool = true,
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
            downsampleToTargetSize: downsampleToTargetSize,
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
