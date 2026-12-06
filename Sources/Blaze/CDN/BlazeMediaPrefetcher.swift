import Foundation
import Nuke

/// Prefetch cache destination controlling whether prefetched images decode into RAM
/// or remain stored compressed on disk until displayed.
public enum BlazePrefetchDestination: Sendable, Equatable {
    case diskCache
    case memoryCache
}

/// Asset descriptor unified across images, GIFs, MP4 videos, MP3 audio, and documents for prefetching.
public enum BlazePrefetchAsset: Sendable, Equatable {
    case image(BlazeCDNImageRequest)
    case gif(path: String, query: BlazeQueryBuilder = BlazeQueryBuilder(), hostOverride: String? = nil)
    case mp4(BlazeMP4AssetRequest)
    case mp3(BlazeMP3AssetRequest)
    case document(BlazeDocumentRequest)
}

/// Logical app-action identifiers used to trigger context-specific asset prefetching.
public struct BlazePrefetchAction: Sendable, Hashable, RawRepresentable, ExpressibleByStringLiteral {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(stringLiteral value: String) {
        self.rawValue = value
    }

    public static let appLaunch = BlazePrefetchAction(rawValue: "blaze.action.appLaunch")
}

/// Summary report of a completed prefetch batch.
public struct BlazePrefetchReport: Sendable, Equatable {
    public let totalRequested: Int
    public let succeeded: Int
    public let failed: Int

    public init(totalRequested: Int, succeeded: Int, failed: Int) {
        self.totalRequested = totalRequested
        self.succeeded = succeeded
        self.failed = failed
    }
}

/// Global CDN asset prefetch handler supporting:
/// - **App launch prefetching** (`registerAppLaunchAssets` + `runAppLaunchPrefetch`)
/// - **Action-driven prefetching** (`registerAction` + `triggerActionPrefetch`)
/// - Single-flight deduplicated prefetching for images (Nuke `ImagePipeline`), GIFs, MP4s, MP3s, and PDFs/documents.
public actor BlazeMediaPrefetchManager {
    public static let shared = BlazeMediaPrefetchManager()

    private var client: BlazeCDNClient?
    private var actionRegistry: [BlazePrefetchAction: [BlazePrefetchAsset]] = [:]
    private var didRunLaunchPrefetch = false

    public init(client: BlazeCDNClient? = nil) {
        self.client = client
    }

    /// Attaches the `BlazeCDNClient` instance used for executing prefetches.
    public func configure(with client: BlazeCDNClient) {
        self.client = client
    }

    /// Registers CDN assets to be prefetched during app launch.
    public func registerAppLaunchAssets(_ assets: [BlazePrefetchAsset]) {
        actionRegistry[.appLaunch] = assets
    }

    /// Registers CDN assets associated with a user/navigation action (e.g., `"open_chat_list"`).
    public func registerAction(_ action: BlazePrefetchAction, assets: [BlazePrefetchAsset]) {
        actionRegistry[action] = assets
    }

    /// Executes app-launch prefetching once (or re-runs if `force == true`) on background priority.
    /// Defaults to `.diskCache` so launch does not spike bitmap decoding memory.
    @discardableResult
    public func runAppLaunchPrefetch(
        force: Bool = false,
        destination: BlazePrefetchDestination = .diskCache,
        priority: BlazeExecutionPriority = .background
    ) async -> BlazePrefetchReport {
        let assets = actionRegistry[.appLaunch] ?? []
        guard let client else {
            return BlazePrefetchReport(
                totalRequested: assets.count,
                succeeded: 0,
                failed: assets.isEmpty ? 0 : assets.count
            )
        }
        if didRunLaunchPrefetch && !force {
            return BlazePrefetchReport(totalRequested: assets.count, succeeded: 0, failed: 0)
        }
        didRunLaunchPrefetch = true
        return await executePrefetch(assets, using: client, destination: destination, priority: priority)
    }

    /// Triggers prefetching for all assets registered under `action`.
    @discardableResult
    public func triggerActionPrefetch(
        for action: BlazePrefetchAction,
        destination: BlazePrefetchDestination = .memoryCache,
        priority: BlazeExecutionPriority = .utility
    ) async -> BlazePrefetchReport {
        let assets = actionRegistry[action] ?? []
        return await prefetch(assets, destination: destination, priority: priority)
    }

    /// Prefetches a concrete batch of `BlazePrefetchAsset` items concurrently on background threads
    /// without duplicate pipeline requests.
    @discardableResult
    public func prefetch(
        _ assets: [BlazePrefetchAsset],
        destination: BlazePrefetchDestination = .memoryCache,
        priority: BlazeExecutionPriority = .background
    ) async -> BlazePrefetchReport {
        guard let client, !assets.isEmpty else {
            return BlazePrefetchReport(
                totalRequested: assets.count,
                succeeded: 0,
                failed: assets.isEmpty ? 0 : assets.count
            )
        }
        return await executePrefetch(assets, using: client, destination: destination, priority: priority)
    }

    private func executePrefetch(
        _ assets: [BlazePrefetchAsset],
        using client: BlazeCDNClient,
        destination: BlazePrefetchDestination,
        priority: BlazeExecutionPriority
    ) async -> BlazePrefetchReport {
        guard !assets.isEmpty else {
            return BlazePrefetchReport(totalRequested: 0, succeeded: 0, failed: 0)
        }

        return await Task.detached(priority: priority.taskPriority) {
            var nukeRequests: [ImageRequest] = []
            var nonImageAssets: [BlazePrefetchAsset] = []

            for asset in assets {
                switch asset {
                case .image(let imgRequest):
                    if let prepared = try? client.makeNukeImageRequest(for: imgRequest) {
                        nukeRequests.append(prepared.nukeRequest)
                    }
                case .gif(let path, let query, let hostOverride):
                    if let baseURL = try? client.hostManager.resolveBaseURL(baseURLOverride: nil, hostOverride: hostOverride),
                       let url = try? query.buildURL(baseURL: baseURL, relativePath: path) {
                        let req = client.buildCDNURLRequest(url: url, acceptHeader: "image/gif,image/*;q=0.8")
                        nukeRequests.append(ImageRequest(urlRequest: req, priority: priority.nukePriority))
                    }
                case .mp4, .mp3, .document:
                    nonImageAssets.append(asset)
                }
            }

            var succeeded = 0
            var failed = 0

            await withTaskGroup(of: Bool.self) { group in
                for req in nukeRequests {
                    group.addTask(priority: priority.taskPriority) {
                        do {
                            switch destination {
                            case .diskCache:
                                _ = try await client.imagePipeline.data(for: req)
                            case .memoryCache:
                                _ = try await client.imagePipeline.imageTask(with: req).response
                            }
                            return true
                        } catch {
                            return false
                        }
                    }
                }

                for asset in nonImageAssets {
                    group.addTask(priority: priority.taskPriority) {
                        do {
                            switch asset {
                            case .mp4(let mp4):
                                _ = try await client.loadMP4(mp4, downloadToDisk: true)
                            case .mp3(let mp3):
                                _ = try await client.loadMP3(mp3)
                            case .document(let doc):
                                _ = try await client.loadDocument(doc)
                            case .image, .gif:
                                break
                            }
                            return true
                        } catch {
                            return false
                        }
                    }
                }

                for await ok in group {
                    if ok {
                        succeeded += 1
                    } else {
                        failed += 1
                    }
                }
            }

            return BlazePrefetchReport(
                totalRequested: assets.count,
                succeeded: succeeded,
                failed: failed
            )
        }.value
    }

    public func registeredAssets(for action: BlazePrefetchAction) -> [BlazePrefetchAsset] {
        actionRegistry[action] ?? []
    }

    public func reset() {
        actionRegistry.removeAll()
        didRunLaunchPrefetch = false
    }

    /// Fire-and-forget nonisolated helper suitable for app launch hooks (`App.init` / `.task`).
    @discardableResult
    nonisolated public func scheduleAppLaunchPrefetch(
        force: Bool = false,
        destination: BlazePrefetchDestination = .diskCache,
        priority: BlazeExecutionPriority = .background
    ) -> Task<BlazePrefetchReport, Never> {
        Task.detached(priority: priority.taskPriority) {
            await self.runAppLaunchPrefetch(force: force, destination: destination, priority: priority)
        }
    }

    /// Fire-and-forget nonisolated helper triggered by UI/navigation actions.
    @discardableResult
    nonisolated public func scheduleActionPrefetch(
        for action: BlazePrefetchAction,
        destination: BlazePrefetchDestination = .memoryCache,
        priority: BlazeExecutionPriority = .utility
    ) -> Task<BlazePrefetchReport, Never> {
        Task.detached(priority: priority.taskPriority) {
            await self.triggerActionPrefetch(for: action, destination: destination, priority: priority)
        }
    }
}
