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

/// Controls network and device condition guards applied before starting background prefetch batches.
public struct BlazePrefetchPolicy: Sendable, Equatable {
    /// Skips prefetch execution when iOS Low Power Mode is active.
    public var respectLowPowerMode: Bool
    /// Skips prefetch execution when `BlazeConnectivityMonitor` reports Low Data Mode (`isConstrained`).
    public var respectConstrainedNetwork: Bool

    public init(
        respectLowPowerMode: Bool = false,
        respectConstrainedNetwork: Bool = false
    ) {
        self.respectLowPowerMode = respectLowPowerMode
        self.respectConstrainedNetwork = respectConstrainedNetwork
    }

    public static let `default` = BlazePrefetchPolicy()
}

/// Summary report of a completed prefetch batch.
public struct BlazePrefetchReport: Sendable, Equatable {
    public let totalRequested: Int
    public let succeeded: Int
    public let failed: Int
    public let skipped: Int

    public init(totalRequested: Int, succeeded: Int, failed: Int, skipped: Int = 0) {
        self.totalRequested = totalRequested
        self.succeeded = succeeded
        self.failed = failed
        self.skipped = skipped
    }
}

/// Global CDN asset prefetch handler supporting:
/// - **App launch prefetching** (`registerAppLaunchAssets` + `runAppLaunchPrefetch`)
/// - **Action-driven prefetching** (`registerAction` + `triggerActionPrefetch`)\n/// - Optional Low Power Mode & Low Data Mode gating (`BlazePrefetchPolicy`)
/// - Bounded, single-flight deduplicated prefetching for images (Nuke `ImagePipeline`), GIFs, MP4s, MP3s, and PDFs/documents.
public actor BlazeMediaPrefetchManager {
    public static let shared = BlazeMediaPrefetchManager()

    private enum ResolvedPrefetchItem: Sendable {
        case nuke(ImageRequest)
        case mp4(BlazeMP4AssetRequest)
        case mp3(BlazeMP3AssetRequest)
        case document(BlazeDocumentRequest)
    }

    private var client: BlazeCDNClient?
    private var policy: BlazePrefetchPolicy
    private var connectivityMonitor: BlazeConnectivityMonitor?
    private let isLowPowerModeProvider: @Sendable () -> Bool
    private var actionRegistry: [BlazePrefetchAction: [BlazePrefetchAsset]] = [:]
    private var didRunLaunchPrefetch = false
    private var isLaunchPrefetchInFlight = false
    private var activeTasks: [UUID: Task<BlazePrefetchReport, Never>] = [:]

    public init(
        client: BlazeCDNClient? = nil,
        policy: BlazePrefetchPolicy = .default,
        connectivityMonitor: BlazeConnectivityMonitor? = nil
    ) {
        self.init(
            client: client,
            policy: policy,
            connectivityMonitor: connectivityMonitor,
            isLowPowerModeProvider: { ProcessInfo.processInfo.isLowPowerModeEnabled }
        )
    }

    internal init(
        client: BlazeCDNClient? = nil,
        policy: BlazePrefetchPolicy = .default,
        connectivityMonitor: BlazeConnectivityMonitor? = nil,
        isLowPowerModeProvider: @escaping @Sendable () -> Bool
    ) {
        self.client = client
        self.policy = policy
        self.connectivityMonitor = connectivityMonitor
        self.isLowPowerModeProvider = isLowPowerModeProvider
    }

    /// Attaches the `BlazeCDNClient` instance used for executing prefetches.
    public func configure(with client: BlazeCDNClient) {
        self.client = client
    }

    /// Updates prefetch power/network constraint policies and optional connectivity monitor.
    public func updatePolicy(
        _ policy: BlazePrefetchPolicy,
        connectivityMonitor: BlazeConnectivityMonitor? = nil
    ) {
        self.policy = policy
        if let connectivityMonitor {
            self.connectivityMonitor = connectivityMonitor
        }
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
        if (didRunLaunchPrefetch || isLaunchPrefetchInFlight) && !force {
            return BlazePrefetchReport(totalRequested: assets.count, succeeded: 0, failed: 0)
        }
        if shouldSkipDueToPolicy() {
            return BlazePrefetchReport(totalRequested: assets.count, succeeded: 0, failed: 0, skipped: assets.count)
        }
        isLaunchPrefetchInFlight = true
        defer { isLaunchPrefetchInFlight = false }
        let (report, wasCancelled) = await executePrefetchWithCancellation(
            assets,
            using: client,
            destination: destination,
            priority: priority
        )
        if !wasCancelled && !Task.isCancelled {
            didRunLaunchPrefetch = true
        }
        return report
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

    /// Prefetches a concrete batch of `BlazePrefetchAsset` items with concurrency bounded by
    /// `client.configuration.maxConcurrentPrefetches` without duplicate pipeline requests.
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
        if shouldSkipDueToPolicy() {
            return BlazePrefetchReport(totalRequested: assets.count, succeeded: 0, failed: 0, skipped: assets.count)
        }
        return await executePrefetch(assets, using: client, destination: destination, priority: priority)
    }

    private func shouldSkipDueToPolicy() -> Bool {
        if policy.respectLowPowerMode && isLowPowerModeProvider() {
            return true
        }
        if policy.respectConstrainedNetwork {
            let status = connectivityMonitor?.currentStatus ?? BlazeSharedPathMonitor.shared.currentStatus
            if status.isConstrained {
                return true
            }
        }
        return false
    }

    private func executePrefetch(
        _ assets: [BlazePrefetchAsset],
        using client: BlazeCDNClient,
        destination: BlazePrefetchDestination,
        priority: BlazeExecutionPriority
    ) async -> BlazePrefetchReport {
        await executePrefetchWithCancellation(assets, using: client, destination: destination, priority: priority).report
    }

    private func executePrefetchWithCancellation(
        _ assets: [BlazePrefetchAsset],
        using client: BlazeCDNClient,
        destination: BlazePrefetchDestination,
        priority: BlazeExecutionPriority
    ) async -> (report: BlazePrefetchReport, wasCancelled: Bool) {
        let maxConcurrent = max(1, client.configuration.maxConcurrentPrefetches)
        let taskID = UUID()
        let task = Self.launchPrefetchTask(
            assets: assets,
            client: client,
            destination: destination,
            priority: priority,
            maxConcurrent: maxConcurrent
        )

        activeTasks[taskID] = task
        defer { activeTasks.removeValue(forKey: taskID) }

        let report = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        return (report, task.isCancelled || Task.isCancelled)
    }

    nonisolated private static func launchPrefetchTask(
        assets: [BlazePrefetchAsset],
        client: BlazeCDNClient,
        destination: BlazePrefetchDestination,
        priority: BlazeExecutionPriority,
        maxConcurrent: Int
    ) -> Task<BlazePrefetchReport, Never> {
        Task(priority: priority.taskPriority) {
            var workItems: [ResolvedPrefetchItem] = []

            for asset in assets {
                switch asset {
                case .image(let imgRequest):
                    if let prepared = try? client.makeNukeImageRequest(for: imgRequest) {
                        workItems.append(.nuke(prepared.nukeRequest))
                    }
                case .gif(let path, let query, let hostOverride):
                    if let baseURL = try? client.hostManager.resolveBaseURL(baseURLOverride: nil, hostOverride: hostOverride),
                       let url = try? query.buildURL(baseURL: baseURL, relativePath: path) {
                        let req = client.buildCDNURLRequest(url: url, acceptHeader: "image/gif,image/*;q=0.8")
                        workItems.append(.nuke(ImageRequest(urlRequest: req, priority: priority.nukePriority)))
                    }
                case .mp4(let mp4):
                    workItems.append(.mp4(mp4))
                case .mp3(let mp3):
                    workItems.append(.mp3(mp3))
                case .document(let doc):
                    workItems.append(.document(doc))
                }
            }

            var succeeded = 0
            var failed = 0

            await withTaskGroup(of: Bool.self) { group in
                var iterator = workItems.makeIterator()
                for _ in 0..<min(maxConcurrent, workItems.count) {
                    if let item = iterator.next() {
                        group.addTask(priority: priority.taskPriority) {
                            await Self.runPrefetchItem(item, using: client, destination: destination)
                        }
                    }
                }

                while let ok = await group.next() {
                    if ok {
                        succeeded += 1
                    } else {
                        failed += 1
                    }
                    if !Task.isCancelled, let nextItem = iterator.next() {
                        group.addTask(priority: priority.taskPriority) {
                            await Self.runPrefetchItem(nextItem, using: client, destination: destination)
                        }
                    }
                }
            }

            return BlazePrefetchReport(
                totalRequested: assets.count,
                succeeded: succeeded,
                failed: failed
            )
        }
    }

    private static func runPrefetchItem(
        _ item: ResolvedPrefetchItem,
        using client: BlazeCDNClient,
        destination: BlazePrefetchDestination
    ) async -> Bool {
        do {
            try Task.checkCancellation()
            switch item {
            case .nuke(let req):
                switch destination {
                case .diskCache:
                    _ = try await client.imagePipeline.data(for: req)
                case .memoryCache:
                    _ = try await client.imagePipeline.imageTask(with: req).response
                }
            case .mp4(let mp4):
                let prefetchMP4 = BlazeMP4AssetRequest(
                    path: mp4.path,
                    query: mp4.query,
                    headers: mp4.headers,
                    hostOverride: mp4.hostOverride,
                    codec: mp4.codec,
                    cachePolicy: mp4.cachePolicy,
                    priority: mp4.priority,
                    loadDataIntoMemory: false,
                    inspectCodec: false
                )
                _ = try await client.loadMP4(prefetchMP4, downloadToDisk: true)
            case .mp3(let mp3):
                let prefetchMP3 = BlazeMP3AssetRequest(
                    path: mp3.path,
                    query: mp3.query,
                    headers: mp3.headers,
                    hostOverride: mp3.hostOverride,
                    cachePolicy: mp3.cachePolicy,
                    priority: mp3.priority,
                    loadDataIntoMemory: false
                )
                _ = try await client.loadMP3(prefetchMP3)
            case .document(let doc):
                let prefetchDoc = BlazeDocumentRequest(
                    path: doc.path,
                    documentType: doc.documentType,
                    query: doc.query,
                    headers: doc.headers,
                    hostOverride: doc.hostOverride,
                    cachePolicy: doc.cachePolicy,
                    priority: doc.priority,
                    loadDataIntoMemory: false
                )
                _ = try await client.loadDocument(prefetchDoc)
            }
            return true
        } catch {
            return false
        }
    }

    /// Cancels all currently running prefetch batches managed by this instance.
    public func cancelAllPrefetches() {
        let tasks = Array(activeTasks.values)
        activeTasks.removeAll()
        for task in tasks {
            task.cancel()
        }
    }

    public func registeredAssets(for action: BlazePrefetchAction) -> [BlazePrefetchAsset] {
        actionRegistry[action] ?? []
    }

    public func reset() {
        cancelAllPrefetches()
        actionRegistry.removeAll()
        didRunLaunchPrefetch = false
        isLaunchPrefetchInFlight = false
        policy = .default
    }

    /// Fire-and-forget nonisolated helper suitable for app launch hooks (`App.init` / `.task`).
    @discardableResult
    nonisolated public func scheduleAppLaunchPrefetch(
        force: Bool = false,
        destination: BlazePrefetchDestination = .diskCache,
        priority: BlazeExecutionPriority = .background
    ) -> Task<BlazePrefetchReport, Never> {
        Task(priority: priority.taskPriority) {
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
        Task(priority: priority.taskPriority) {
            await self.triggerActionPrefetch(for: action, destination: destination, priority: priority)
        }
    }
}
