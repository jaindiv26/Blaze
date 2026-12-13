import Foundation

/// Kind of persistent background transfer tracked by `BlazeBackgroundTransferManager`.
public enum BlazeBackgroundTransferKind: String, Codable, Sendable, Equatable {
    case download
    case upload
}

/// Logical sandbox base domain so persisted background transfer paths survive iOS container UUID rotations.
public enum BlazeSandboxBaseDomain: String, Codable, Sendable, Equatable {
    case documents
    case applicationSupport
    case caches
    case temporary
    case appGroup
}

/// Persistent metadata record saved to disk so background transfers survive app termination and relaunch.
public struct BlazeBackgroundTransferRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var taskIdentifier: Int
    public let kind: BlazeBackgroundTransferKind
    public let sourceURL: URL
    public let destinationURL: URL?
    public let stagingFileURL: URL?
    public let destinationBaseDomain: BlazeSandboxBaseDomain?
    public let destinationRelativePath: String?
    public let destinationAppGroupID: String?
    public let stagingFileName: String?
    public let createdAt: Date

    public init(
        id: UUID,
        taskIdentifier: Int,
        kind: BlazeBackgroundTransferKind,
        sourceURL: URL,
        destinationURL: URL?,
        stagingFileURL: URL?,
        destinationBaseDomain: BlazeSandboxBaseDomain? = nil,
        destinationRelativePath: String? = nil,
        destinationAppGroupID: String? = nil,
        stagingFileName: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.taskIdentifier = taskIdentifier
        self.kind = kind
        self.sourceURL = sourceURL
        self.destinationURL = destinationURL
        self.stagingFileURL = stagingFileURL
        self.destinationBaseDomain = destinationBaseDomain
        self.destinationRelativePath = destinationRelativePath
        self.destinationAppGroupID = destinationAppGroupID
        self.stagingFileName = stagingFileName
        self.createdAt = createdAt
    }

    internal func resolvedDestinationURL(fileManager: FileManager = .default) -> URL? {
        if let destinationBaseDomain, let destinationRelativePath {
            let root: URL?
            switch destinationBaseDomain {
            case .documents:
                root = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
            case .applicationSupport:
                root = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            case .caches:
                root = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            case .temporary:
                root = fileManager.temporaryDirectory
            case .appGroup:
                root = destinationAppGroupID.flatMap {
                    fileManager.containerURL(forSecurityApplicationGroupIdentifier: $0)
                }
            }
            if let root {
                return root.appendingPathComponent(destinationRelativePath)
            }
        }
        return destinationURL.map { BlazeRuntimeSupport.reresolvedContainerFileURL($0, fileManager: fileManager) }
    }

    internal func resolvedStagingFileURL(stagingDirectory: URL) -> URL? {
        if let stagingFileName, !stagingFileName.isEmpty {
            return stagingDirectory.appendingPathComponent(stagingFileName)
        }
        return stagingFileURL
    }

    internal static func decompose(
        url: URL,
        sharedContainerIdentifier: String?,
        fileManager: FileManager = .default
    ) -> (domain: BlazeSandboxBaseDomain?, relativePath: String?, appGroupID: String?) {
        guard url.isFileURL else { return (nil, nil, nil) }
        let standardizedPath = url.standardizedFileURL.path
        if let sharedContainerIdentifier,
           !sharedContainerIdentifier.isEmpty,
           let groupRoot = fileManager.containerURL(forSecurityApplicationGroupIdentifier: sharedContainerIdentifier)?.standardizedFileURL.path {
            let prefix = groupRoot.hasSuffix("/") ? groupRoot : (groupRoot + "/")
            if standardizedPath.hasPrefix(prefix) {
                return (.appGroup, String(standardizedPath.dropFirst(prefix.count)), sharedContainerIdentifier)
            }
        }
        let standardRoots: [(BlazeSandboxBaseDomain, URL?)] = [
            (.documents, fileManager.urls(for: .documentDirectory, in: .userDomainMask).first),
            (.applicationSupport, fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first),
            (.caches, fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first),
            (.temporary, fileManager.temporaryDirectory)
        ]
        for (domain, rootURL) in standardRoots {
            guard let rootPath = rootURL?.standardizedFileURL.path else { continue }
            let prefix = rootPath.hasSuffix("/") ? rootPath : (rootPath + "/")
            if standardizedPath.hasPrefix(prefix) {
                return (domain, String(standardizedPath.dropFirst(prefix.count)), nil)
            }
        }
        return (nil, nil, nil)
    }
}

/// Completion payload delivered when a background download or upload succeeds (including post-relaunch).
public struct BlazeBackgroundTransferCompletion: Sendable, Equatable {
    public let requestID: UUID
    public let taskIdentifier: Int
    public let kind: BlazeBackgroundTransferKind
    public let statusCode: Int
    public let headers: BlazeHeaders
    public let fileURL: URL?
    public let responseData: Data?
    public let sourceURL: URL?

    public init(
        requestID: UUID,
        taskIdentifier: Int,
        kind: BlazeBackgroundTransferKind,
        statusCode: Int,
        headers: BlazeHeaders,
        fileURL: URL?,
        responseData: Data?,
        sourceURL: URL?
    ) {
        self.requestID = requestID
        self.taskIdentifier = taskIdentifier
        self.kind = kind
        self.statusCode = statusCode
        self.headers = headers
        self.fileURL = fileURL
        self.responseData = responseData
        self.sourceURL = sourceURL
    }
}

/// Lifecycle event emitted by `BlazeBackgroundTransferManager`.
public enum BlazeBackgroundTransferEvent: Sendable {
    case progress(
        requestID: UUID,
        taskIdentifier: Int,
        kind: BlazeBackgroundTransferKind,
        progress: BlazeTransferProgress
    )
    case downloadCompleted(BlazeBackgroundTransferCompletion)
    case uploadCompleted(BlazeBackgroundTransferCompletion)
    case failed(
        requestID: UUID,
        taskIdentifier: Int,
        kind: BlazeBackgroundTransferKind,
        error: BlazeError
    )
}

/// Configuration for `BlazeBackgroundTransferManager`.
public struct BlazeBackgroundTransferConfiguration: Sendable {
    public var sessionIdentifier: String
    public var sharedContainerIdentifier: String?
    /// Optional explicit directory for manifest and upload staging storage (primarily for unit testing).
    public var storageDirectoryOverride: URL?
    public var isDiscretionary: Bool
    public var sessionSendsLaunchEvents: Bool
    public var allowsCellularAccess: Bool
    public var allowsExpensiveNetworkAccess: Bool
    public var allowsConstrainedNetworkAccess: Bool
    public var timeoutIntervalForResource: TimeInterval
    public var httpMaximumConnectionsPerHost: Int
    public var redirectPolicy: BlazeRedirectPolicy
    public var additionalSensitiveRedirectHeaders: Set<String>
    public var authenticationChallengeHandler: BlazeAuthenticationChallengeHandler?
    /// Custom `URLProtocol` classes or test-mode ephemeral fallback.
    public var protocolClasses: [AnyClass]?
    internal var useEphemeralSessionForTesting: Bool

    public init(
        sessionIdentifier: String,
        sharedContainerIdentifier: String? = nil,
        storageDirectoryOverride: URL? = nil,
        isDiscretionary: Bool = false,
        sessionSendsLaunchEvents: Bool = true,
        allowsCellularAccess: Bool = true,
        allowsExpensiveNetworkAccess: Bool = true,
        allowsConstrainedNetworkAccess: Bool = true,
        timeoutIntervalForResource: TimeInterval = 60 * 60 * 24,
        httpMaximumConnectionsPerHost: Int = 4,
        redirectPolicy: BlazeRedirectPolicy = .followAll,
        additionalSensitiveRedirectHeaders: Set<String> = [],
        authenticationChallengeHandler: BlazeAuthenticationChallengeHandler? = nil,
        protocolClasses: [AnyClass]? = nil
    ) {
        self.sessionIdentifier = sessionIdentifier
        self.sharedContainerIdentifier = sharedContainerIdentifier
        self.storageDirectoryOverride = storageDirectoryOverride
        self.isDiscretionary = isDiscretionary
        self.sessionSendsLaunchEvents = sessionSendsLaunchEvents
        self.allowsCellularAccess = allowsCellularAccess
        self.allowsExpensiveNetworkAccess = allowsExpensiveNetworkAccess
        self.allowsConstrainedNetworkAccess = allowsConstrainedNetworkAccess
        self.timeoutIntervalForResource = timeoutIntervalForResource
        self.httpMaximumConnectionsPerHost = max(1, httpMaximumConnectionsPerHost)
        self.redirectPolicy = redirectPolicy
        self.additionalSensitiveRedirectHeaders = additionalSensitiveRedirectHeaders
        self.authenticationChallengeHandler = authenticationChallengeHandler
        self.protocolClasses = protocolClasses
        self.useEphemeralSessionForTesting = false
    }
}

/// Manages OS-scheduled background `URLSession` uploads & downloads with persistent `Codable`
/// disk manifests, durable upload staging files, App Group container support, and relaunch event recovery.
public final class BlazeBackgroundTransferManager: @unchecked Sendable {
    public let configuration: BlazeBackgroundTransferConfiguration
    public let storageDirectory: URL
    public let manifestURL: URL
    public let stagingDirectory: URL
    public let session: URLSession

    private let fileManager = FileManager.default
    private let ioQueue = DispatchQueue(label: "com.blaze.background.manifest", qos: .utility)
    private let jsonEncoder: JSONEncoder

    private static let maxUploadResponseBufferBytes = 16 * 1024 * 1024
    private static let maxReplayedTerminalEvents = 64

    private let recordsLock: BlazeLock<[Int: BlazeBackgroundTransferRecord]>
    private let downloadOutcomesByTaskID = BlazeLock<[Int: Result<BlazeBackgroundTransferCompletion, BlazeError>]>([:])
    private let uploadBuffersByTaskID = BlazeLock<[Int: Data]>([:])
    private let uploadOverflowTaskIDs = BlazeLock<Set<Int>>([])
    private let backgroundHandlersLock = BlazeLock<[(@Sendable () -> Void)]>([])
    private let eventContinuations = BlazeLock<[UUID: AsyncStream<BlazeBackgroundTransferEvent>.Continuation]>([:])
    private let pendingTerminalEvents = BlazeLock<[BlazeBackgroundTransferEvent]>([])
    private let onEventLock = BlazeLock<(@Sendable (BlazeBackgroundTransferEvent) -> Void)?>(nil)
    private let sessionDelegate: DelegateBridge

    public convenience init(
        configuration: BlazeBackgroundTransferConfiguration,
        onEvent: (@Sendable (BlazeBackgroundTransferEvent) -> Void)? = nil
    ) {
        let resolvedDir = Self.resolveStorageDirectory(configuration: configuration, fileManager: .default)
        let loadedRecords = Self.prepareStorageAndLoadManifest(at: resolvedDir, fileManager: .default)
        self.init(
            configuration: configuration,
            resolvedDirectory: resolvedDir,
            initialRecords: loadedRecords,
            onEvent: onEvent
        )
    }

    /// Creates a `BlazeBackgroundTransferManager` while loading the persisted manifest off MainActor and
    /// Swift Concurrency's cooperative thread pool.
    public static func makeAsync(
        configuration: BlazeBackgroundTransferConfiguration,
        onEvent: (@Sendable (BlazeBackgroundTransferEvent) -> Void)? = nil
    ) async -> BlazeBackgroundTransferManager {
        let resolvedDir = Self.resolveStorageDirectory(configuration: configuration, fileManager: .default)
        let loadedRecords = (try? await BlazeRuntimeSupport.offloadIO {
            Self.prepareStorageAndLoadManifest(at: resolvedDir, fileManager: .default)
        }) ?? []
        return BlazeBackgroundTransferManager(
            configuration: configuration,
            resolvedDirectory: resolvedDir,
            initialRecords: loadedRecords,
            onEvent: onEvent
        )
    }

    private static func prepareStorageAndLoadManifest(
        at resolvedDir: URL,
        fileManager: FileManager
    ) -> [BlazeBackgroundTransferRecord] {
        let stagingDir = resolvedDir.appendingPathComponent("Staging", isDirectory: true)
        try? fileManager.createDirectory(at: resolvedDir, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        Self.excludeDirectoryFromBackup(resolvedDir)
        return Self.loadManifestFromDisk(at: resolvedDir.appendingPathComponent("manifest.json"), decoder: JSONDecoder())
    }

    private init(
        configuration: BlazeBackgroundTransferConfiguration,
        resolvedDirectory resolvedDir: URL,
        initialRecords loadedRecords: [BlazeBackgroundTransferRecord],
        onEvent: (@Sendable (BlazeBackgroundTransferEvent) -> Void)?
    ) {
        self.configuration = configuration
        self.onEventLock.setValue(onEvent)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        self.jsonEncoder = encoder

        self.storageDirectory = resolvedDir
        self.manifestURL = resolvedDir.appendingPathComponent("manifest.json")
        self.stagingDirectory = resolvedDir.appendingPathComponent("Staging", isDirectory: true)

        var initialMap: [Int: BlazeBackgroundTransferRecord] = [:]
        for record in loadedRecords {
            initialMap[record.taskIdentifier] = record
        }
        self.recordsLock = BlazeLock(initialMap)

        let sessionConfig: URLSessionConfiguration
        if configuration.useEphemeralSessionForTesting {
            sessionConfig = URLSessionConfiguration.ephemeral
            sessionConfig.protocolClasses = configuration.protocolClasses
        } else {
            let bgConfig = URLSessionConfiguration.background(withIdentifier: configuration.sessionIdentifier)
            bgConfig.sharedContainerIdentifier = configuration.sharedContainerIdentifier
            bgConfig.isDiscretionary = configuration.isDiscretionary
            bgConfig.sessionSendsLaunchEvents = configuration.sessionSendsLaunchEvents
            if let protocolClasses = configuration.protocolClasses {
                bgConfig.protocolClasses = protocolClasses
            }
            sessionConfig = bgConfig
        }
        sessionConfig.allowsCellularAccess = configuration.allowsCellularAccess
        sessionConfig.allowsExpensiveNetworkAccess = configuration.allowsExpensiveNetworkAccess
        sessionConfig.allowsConstrainedNetworkAccess = configuration.allowsConstrainedNetworkAccess
        sessionConfig.timeoutIntervalForResource = configuration.timeoutIntervalForResource
        sessionConfig.httpMaximumConnectionsPerHost = max(1, configuration.httpMaximumConnectionsPerHost)
        sessionConfig.httpAdditionalHeaders = nil
        sessionConfig.httpCookieStorage = nil
        sessionConfig.httpShouldSetCookies = false

        let bridge = DelegateBridge(
            redirectPolicy: configuration.redirectPolicy,
            additionalSensitiveRedirectHeaders: configuration.additionalSensitiveRedirectHeaders,
            authenticationChallengeHandler: configuration.authenticationChallengeHandler
        )
        self.sessionDelegate = bridge

        let queue = OperationQueue()
        queue.name = "com.blaze.background.urlsession.\(Self.sanitizedIdentifier(configuration.sessionIdentifier))"
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = 1

        self.session = URLSession(configuration: sessionConfig, delegate: bridge, delegateQueue: queue)
        bridge.attach(manager: self)
    }

    deinit {
        finishAllEventStreams()
        session.finishTasksAndInvalidate()
    }

    /// Sets or updates an optional callback invoked for every background transfer event.
    public func setEventHandler(_ handler: (@Sendable (BlazeBackgroundTransferEvent) -> Void)?) {
        onEventLock.setValue(handler)
    }

    /// Returns a multicast stream emitting progress, completion, and failure events.
    /// Any terminal events captured prior to subscription (e.g., immediately on app relaunch) are replayed once.
    public func events() -> AsyncStream<BlazeBackgroundTransferEvent> {
        let streamID = UUID()
        return AsyncStream<BlazeBackgroundTransferEvent>(bufferingPolicy: .bufferingNewest(128)) { continuation in
            let replayed = pendingTerminalEvents.withLock { pending -> [BlazeBackgroundTransferEvent] in
                let copy = pending
                pending.removeAll(keepingCapacity: false)
                return copy
            }
            for event in replayed {
                continuation.yield(event)
            }
            eventContinuations.withLock { $0[streamID] = continuation }
            continuation.onTermination = { [weak self] _ in
                self?.eventContinuations.withLock { _ = $0.removeValue(forKey: streamID) }
            }
        }
    }

    /// Schedules a persistent background download saved directly to `destinationURL` without blocking the caller's thread.
    @discardableResult
    public func enqueueDownloadAsync(
        _ request: URLRequest,
        to destinationURL: URL,
        requestID: UUID = UUID()
    ) async throws -> BlazeBackgroundTransferRecord {
        guard let sourceURL = request.url else {
            throw BlazeError.invalidURL("Missing request URL for background download.")
        }
        let task = session.downloadTask(with: request)
        task.taskDescription = destinationURL.absoluteString
        let record = makeDownloadRecord(
            requestID: requestID,
            taskIdentifier: task.taskIdentifier,
            sourceURL: sourceURL,
            destinationURL: destinationURL
        )
        await persistInsertAsync(record)
        task.resume()
        return record
    }

    /// Schedules a persistent background download saved directly to `destinationURL`.
    @discardableResult
    public func enqueueDownload(
        _ request: URLRequest,
        to destinationURL: URL,
        requestID: UUID = UUID()
    ) throws -> BlazeBackgroundTransferRecord {
        guard let sourceURL = request.url else {
            throw BlazeError.invalidURL("Missing request URL for background download.")
        }

        let task = session.downloadTask(with: request)
        task.taskDescription = destinationURL.absoluteString
        let record = makeDownloadRecord(
            requestID: requestID,
            taskIdentifier: task.taskIdentifier,
            sourceURL: sourceURL,
            destinationURL: destinationURL
        )
        persistInsert(record)
        task.resume()
        return record
    }

    private func makeDownloadRecord(
        requestID: UUID,
        taskIdentifier: Int,
        sourceURL: URL,
        destinationURL: URL
    ) -> BlazeBackgroundTransferRecord {
        let decomposed = BlazeBackgroundTransferRecord.decompose(
            url: destinationURL,
            sharedContainerIdentifier: configuration.sharedContainerIdentifier,
            fileManager: fileManager
        )
        return BlazeBackgroundTransferRecord(
            id: requestID,
            taskIdentifier: taskIdentifier,
            kind: .download,
            sourceURL: sourceURL,
            destinationURL: destinationURL,
            stagingFileURL: nil,
            destinationBaseDomain: decomposed.domain,
            destinationRelativePath: decomposed.relativePath,
            destinationAppGroupID: decomposed.appGroupID
        )
    }

    /// Schedules a persistent background upload from a file URL without blocking the caller's thread on staging copy or disk I/O.
    @discardableResult
    public func enqueueUploadAsync(
        _ request: URLRequest,
        fromFile sourceFileURL: URL,
        copyToStaging: Bool = true,
        requestID: UUID = UUID()
    ) async throws -> BlazeBackgroundTransferRecord {
        guard let sourceURL = request.url else {
            throw BlazeError.invalidURL("Missing request URL for background upload.")
        }
        let stagingDir = stagingDirectory
        let prepared = try await BlazeRuntimeSupport.offloadIO {
            try Self.stageUploadFileIfNeeded(
                sourceFileURL: sourceFileURL,
                copyToStaging: copyToStaging,
                requestID: requestID,
                stagingDirectory: stagingDir,
                fileManager: .default
            )
        }
        let task = session.uploadTask(with: request, fromFile: prepared.uploadURL)
        task.taskDescription = requestID.uuidString
        let record = BlazeBackgroundTransferRecord(
            id: requestID,
            taskIdentifier: task.taskIdentifier,
            kind: .upload,
            sourceURL: sourceURL,
            destinationURL: nil,
            stagingFileURL: prepared.ownedStagingURL,
            stagingFileName: prepared.ownedStagingName
        )
        await persistInsertAsync(record)
        task.resume()
        return record
    }

    /// Schedules a persistent background upload from a file URL.
    ///
    /// When `copyToStaging` is `true` (default), the file is copied into the manager's durable staging
    /// directory and only removed once `URLSession` finishes delivering `didCompleteWithError`.
    @discardableResult
    public func enqueueUpload(
        _ request: URLRequest,
        fromFile sourceFileURL: URL,
        copyToStaging: Bool = true,
        requestID: UUID = UUID()
    ) throws -> BlazeBackgroundTransferRecord {
        guard let sourceURL = request.url else {
            throw BlazeError.invalidURL("Missing request URL for background upload.")
        }
        let prepared = try Self.stageUploadFileIfNeeded(
            sourceFileURL: sourceFileURL,
            copyToStaging: copyToStaging,
            requestID: requestID,
            stagingDirectory: stagingDirectory,
            fileManager: fileManager
        )

        let task = session.uploadTask(with: request, fromFile: prepared.uploadURL)
        task.taskDescription = requestID.uuidString
        let record = BlazeBackgroundTransferRecord(
            id: requestID,
            taskIdentifier: task.taskIdentifier,
            kind: .upload,
            sourceURL: sourceURL,
            destinationURL: nil,
            stagingFileURL: prepared.ownedStagingURL,
            stagingFileName: prepared.ownedStagingName
        )
        persistInsert(record)
        task.resume()
        return record
    }

    private static func stageUploadFileIfNeeded(
        sourceFileURL: URL,
        copyToStaging: Bool,
        requestID: UUID,
        stagingDirectory: URL,
        fileManager: FileManager
    ) throws -> (uploadURL: URL, ownedStagingURL: URL?, ownedStagingName: String?) {
        guard fileManager.fileExists(atPath: sourceFileURL.path) else {
            throw BlazeError.encodingFailed("Upload source file does not exist: \(sourceFileURL.lastPathComponent)")
        }
        guard copyToStaging else {
            return (sourceFileURL, nil, nil)
        }
        try fileManager.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        let ext = sourceFileURL.pathExtension
        let name = ext.isEmpty ? requestID.uuidString : "\(requestID.uuidString).\(ext)"
        let staged = stagingDirectory.appendingPathComponent(name)
        if fileManager.fileExists(atPath: staged.path) {
            try? fileManager.removeItem(at: staged)
        }
        try fileManager.copyItem(at: sourceFileURL, to: staged)
        return (staged, staged, name)
    }

    /// Registers the OS completion handler provided to `UIApplicationDelegate` / SwiftUI
    /// `.onBackgroundURLSessionEvents(matching:)` when relaunched in the background.
    public func handleEventsForBackgroundURLSession(
        identifier: String,
        completionHandler: @escaping @Sendable () -> Void
    ) {
        guard identifier == configuration.sessionIdentifier else {
            DispatchQueue.main.async {
                completionHandler()
            }
            return
        }
        backgroundHandlersLock.withLock { $0.append(completionHandler) }
    }

    /// Snapshot of persisted transfers currently tracked on disk.
    public func pendingRecords() -> [BlazeBackgroundTransferRecord] {
        Array(recordsLock.value.values).sorted { $0.createdAt < $1.createdAt }
    }

    /// Reconciles the disk manifest against `session.allTasks` (e.g., on app relaunch),
    /// pruning orphaned entries whose underlying system task no longer exists and deleting stale staging files.
    @discardableResult
    public func reconcileActiveTasks() async -> [BlazeBackgroundTransferRecord] {
        let activeTasks = await session.allTasks
        let activeIDs = Set(activeTasks.map(\.taskIdentifier))

        let orphans: [BlazeBackgroundTransferRecord] = recordsLock.withLock { map in
            var removed: [BlazeBackgroundTransferRecord] = []
            for (taskID, record) in map where !activeIDs.contains(taskID) {
                map.removeValue(forKey: taskID)
                removed.append(record)
            }
            return removed
        }

        for orphan in orphans {
            if let staging = orphan.resolvedStagingFileURL(stagingDirectory: stagingDirectory) {
                try? fileManager.removeItem(at: staging)
            }
        }
        if !orphans.isEmpty {
            persistCurrentManifest()
        }
        return pendingRecords()
    }

    /// Cancels a single tracked transfer by `requestID`.
    public func cancelTransfer(requestID: UUID) async {
        let tasks = await session.allTasks
        let matchingTaskIDs = recordsLock.value.values
            .filter { $0.id == requestID }
            .map(\.taskIdentifier)
        for task in tasks where matchingTaskIDs.contains(task.taskIdentifier) {
            task.cancel()
        }
    }

    /// Cancels all tasks belonging to this background session.
    public func cancelAllTransfers() async {
        let tasks = await session.allTasks
        for task in tasks {
            task.cancel()
        }
    }

    /// Invalidates the underlying `URLSession` (finish pending tasks or cancel immediately).
    public func invalidate(cancelPendingTasks: Bool = false) {
        if cancelPendingTasks {
            session.invalidateAndCancel()
        } else {
            session.finishTasksAndInvalidate()
        }
    }

    // MARK: - Manifest Persistence

    private func persistInsert(_ record: BlazeBackgroundTransferRecord) {
        recordsLock.withLock { map in
            map[record.taskIdentifier] = record
        }
        persistCurrentManifest()
    }

    private func persistInsertAsync(_ record: BlazeBackgroundTransferRecord) async {
        recordsLock.withLock { map in
            map[record.taskIdentifier] = record
        }
        await persistCurrentManifestAsync()
    }

    private func removeRecord(forTaskIdentifier taskIdentifier: Int) -> BlazeBackgroundTransferRecord? {
        let removed = recordsLock.withLock { map in
            map.removeValue(forKey: taskIdentifier)
        }
        if removed != nil {
            persistCurrentManifest()
        }
        return removed
    }

    private func persistCurrentManifest() {
        let snapshot = Array(recordsLock.value.values).sorted { $0.createdAt < $1.createdAt }
        let targetURL = manifestURL
        let encoder = jsonEncoder
        let dir = storageDirectory
        ioQueue.sync {
            Self.writeManifestSnapshot(snapshot, encoder: encoder, directory: dir, targetURL: targetURL)
        }
    }

    private func persistCurrentManifestAsync() async {
        let snapshot = Array(recordsLock.value.values).sorted { $0.createdAt < $1.createdAt }
        let targetURL = manifestURL
        let encoder = jsonEncoder
        let dir = storageDirectory
        await withCheckedContinuation { continuation in
            ioQueue.async {
                Self.writeManifestSnapshot(snapshot, encoder: encoder, directory: dir, targetURL: targetURL)
                continuation.resume()
            }
        }
    }

    private static func writeManifestSnapshot(
        _ snapshot: [BlazeBackgroundTransferRecord],
        encoder: JSONEncoder,
        directory: URL,
        targetURL: URL
    ) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? encoder.encode(snapshot) {
            try? data.write(to: targetURL, options: [.atomic])
        }
    }

    private func emit(_ event: BlazeBackgroundTransferEvent) {
        let handler = onEventLock.value
        handler?(event)
        let targets = Array(eventContinuations.value.values)
        for continuation in targets {
            continuation.yield(event)
        }
        if targets.isEmpty && handler == nil {
            switch event {
            case .downloadCompleted, .uploadCompleted, .failed:
                pendingTerminalEvents.withLock { queue in
                    queue.append(event)
                    if queue.count > Self.maxReplayedTerminalEvents {
                        queue.removeFirst(queue.count - Self.maxReplayedTerminalEvents)
                    }
                }
            case .progress:
                break
            }
        }
    }

    private func finishAllEventStreams() {
        let targets = eventContinuations.withLock { map -> [AsyncStream<BlazeBackgroundTransferEvent>.Continuation] in
            let copy = Array(map.values)
            map.removeAll()
            return copy
        }
        for continuation in targets {
            continuation.finish()
        }
    }

    // MARK: - Delegate Callbacks

    fileprivate func handleDownloadProgress(taskIdentifier: Int, totalWritten: Int64, totalExpected: Int64) {
        guard let record = recordsLock.value[taskIdentifier] else { return }
        emit(
            .progress(
                requestID: record.id,
                taskIdentifier: taskIdentifier,
                kind: .download,
                progress: BlazeTransferProgress(
                    bytesTransferred: totalWritten,
                    totalBytesExpected: totalExpected
                )
            )
        )
    }

    fileprivate func handleUploadProgress(taskIdentifier: Int, totalSent: Int64, totalExpected: Int64) {
        guard let record = recordsLock.value[taskIdentifier] else { return }
        emit(
            .progress(
                requestID: record.id,
                taskIdentifier: taskIdentifier,
                kind: .upload,
                progress: BlazeTransferProgress(
                    bytesTransferred: totalSent,
                    totalBytesExpected: totalExpected
                )
            )
        )
    }

    fileprivate func handleUploadResponseData(task: URLSessionDataTask, data: Data) {
        let taskIdentifier = task.taskIdentifier
        let overflowed = uploadBuffersByTaskID.withLock { buffers -> Bool in
            var current = buffers[taskIdentifier] ?? Data()
            if current.count + data.count > Self.maxUploadResponseBufferBytes {
                buffers.removeValue(forKey: taskIdentifier)
                return true
            }
            current.append(data)
            buffers[taskIdentifier] = current
            return false
        }
        if overflowed {
            uploadOverflowTaskIDs.withLock { _ = $0.insert(taskIdentifier) }
            task.cancel()
        }
    }

    fileprivate func handleDownloadFinished(downloadTask: URLSessionDownloadTask, location: URL) {
        let taskID = downloadTask.taskIdentifier
        let record = recordsLock.value[taskID]
        let requestID = record?.id ?? UUID()

        let destinationURL: URL?
        if let configuredDest = record?.resolvedDestinationURL(fileManager: fileManager) {
            destinationURL = configuredDest
        } else if let desc = downloadTask.taskDescription,
                  let fallback = URL(string: desc),
                  fallback.isFileURL {
            destinationURL = BlazeRuntimeSupport.reresolvedContainerFileURL(fallback, fileManager: fileManager)
        } else {
            destinationURL = nil
        }

        guard let httpResponse = downloadTask.response as? HTTPURLResponse else {
            downloadOutcomesByTaskID.withLock { $0[taskID] = .failure(.invalidResponse) }
            return
        }

        let headers = BlazeHeaderExtractor.extract(from: httpResponse)
        guard (200..<300).contains(httpResponse.statusCode) else {
            downloadOutcomesByTaskID.withLock {
                $0[taskID] = .failure(.backendFailure(statusCode: httpResponse.statusCode, headers: headers))
            }
            return
        }

        guard let destinationURL else {
            downloadOutcomesByTaskID.withLock {
                $0[taskID] = .failure(.underlying("Missing destination URL for background download."))
            }
            return
        }

        do {
            try Self.moveDownloadedFile(from: location, to: destinationURL, fileManager: fileManager)
            let completion = BlazeBackgroundTransferCompletion(
                requestID: requestID,
                taskIdentifier: taskID,
                kind: .download,
                statusCode: httpResponse.statusCode,
                headers: headers,
                fileURL: destinationURL,
                responseData: nil,
                sourceURL: httpResponse.url ?? record?.sourceURL
            )
            downloadOutcomesByTaskID.withLock { $0[taskID] = .success(completion) }
        } catch {
            downloadOutcomesByTaskID.withLock { $0[taskID] = .failure(BlazeError.classify(error)) }
        }
    }

    private static func moveDownloadedFile(from location: URL, to destinationURL: URL, fileManager: FileManager) throws {
        let parent = destinationURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: destinationURL.path) {
            _ = try fileManager.replaceItemAt(destinationURL, withItemAt: location)
        } else {
            do {
                try fileManager.moveItem(at: location, to: destinationURL)
            } catch CocoaError.fileWriteFileExists {
                _ = try fileManager.replaceItemAt(destinationURL, withItemAt: location)
            }
        }
    }

    fileprivate func handleTaskCompleted(task: URLSessionTask, error: (any Error)?) {
        let taskID = task.taskIdentifier
        let record = removeRecord(forTaskIdentifier: taskID)
        let pendingDownload = downloadOutcomesByTaskID.withLock { $0.removeValue(forKey: taskID) }
        let uploadData = uploadBuffersByTaskID.withLock { $0.removeValue(forKey: taskID) }
        let uploadOverflowed = uploadOverflowTaskIDs.withLock { $0.remove(taskID) != nil }

        if let stagingURL = record?.resolvedStagingFileURL(stagingDirectory: stagingDirectory) {
            try? fileManager.removeItem(at: stagingURL)
        }

        let inferredKind: BlazeBackgroundTransferKind = record?.kind
            ?? (task is URLSessionDownloadTask ? .download : .upload)
        let requestID = record?.id ?? UUID()

        if uploadOverflowed {
            emit(
                .failed(
                    requestID: requestID,
                    taskIdentifier: taskID,
                    kind: inferredKind,
                    error: .decodingFailed("Background upload response exceeded limit of \(Self.maxUploadResponseBufferBytes) bytes.")
                )
            )
            return
        }

        if let error {
            emit(
                .failed(
                    requestID: requestID,
                    taskIdentifier: taskID,
                    kind: inferredKind,
                    error: BlazeError.classify(error)
                )
            )
            return
        }

        if let pendingDownload {
            switch pendingDownload {
            case .success(let completion):
                emit(.downloadCompleted(completion))
            case .failure(let failure):
                emit(.failed(requestID: requestID, taskIdentifier: taskID, kind: .download, error: failure))
            }
            return
        }

        guard let httpResponse = task.response as? HTTPURLResponse else {
            emit(.failed(requestID: requestID, taskIdentifier: taskID, kind: inferredKind, error: .invalidResponse))
            return
        }

        let headers = BlazeHeaderExtractor.extract(from: httpResponse)
        guard (200..<300).contains(httpResponse.statusCode) else {
            emit(
                .failed(
                    requestID: requestID,
                    taskIdentifier: taskID,
                    kind: inferredKind,
                    error: .backendFailure(
                        statusCode: httpResponse.statusCode,
                        headers: headers,
                        bodyData: uploadData
                    )
                )
            )
            return
        }

        let completion = BlazeBackgroundTransferCompletion(
            requestID: requestID,
            taskIdentifier: taskID,
            kind: inferredKind,
            statusCode: httpResponse.statusCode,
            headers: headers,
            fileURL: record?.destinationURL,
            responseData: uploadData,
            sourceURL: httpResponse.url ?? record?.sourceURL
        )
        switch inferredKind {
        case .download:
            emit(.downloadCompleted(completion))
        case .upload:
            emit(.uploadCompleted(completion))
        }
    }

    fileprivate func handleSessionFinishedEvents() {
        let handlers = backgroundHandlersLock.withLock { list -> [(@Sendable () -> Void)] in
            let copy = list
            list.removeAll()
            return copy
        }
        guard !handlers.isEmpty else { return }
        DispatchQueue.main.async {
            for handler in handlers {
                handler()
            }
        }
    }

    // MARK: - Helpers

    private static func resolveStorageDirectory(
        configuration: BlazeBackgroundTransferConfiguration,
        fileManager: FileManager
    ) -> URL {
        if let override = configuration.storageDirectoryOverride {
            return override
        }
        let root: URL
        if let sharedContainer = configuration.sharedContainerIdentifier,
           !sharedContainer.isEmpty,
           let groupURL = fileManager.containerURL(forSecurityApplicationGroupIdentifier: sharedContainer) {
            root = groupURL
        } else {
            root = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? fileManager.temporaryDirectory
        }
        return root
            .appendingPathComponent("BlazeBackgroundTransfers", isDirectory: true)
            .appendingPathComponent(sanitizedIdentifier(configuration.sessionIdentifier), isDirectory: true)
    }

    private static func sanitizedIdentifier(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let result = String(cleaned)
        return result.isEmpty ? "default" : result
    }

    private static func excludeDirectoryFromBackup(_ directory: URL) {
        var mutable = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutable.setResourceValues(values)
    }

    private static func loadManifestFromDisk(at url: URL, decoder: JSONDecoder) -> [BlazeBackgroundTransferRecord] {
        guard let data = try? Data(contentsOf: url),
              let records = try? decoder.decode([BlazeBackgroundTransferRecord].self, from: data) else {
            return []
        }
        return records
    }

    private static func encoderDecoder() -> JSONDecoder {
        JSONDecoder()
    }

    // MARK: - URLSessionDelegate Bridge

    private final class DelegateBridge: NSObject,
                                        URLSessionDelegate,
                                        URLSessionTaskDelegate,
                                        URLSessionDataDelegate,
                                        URLSessionDownloadDelegate,
                                        @unchecked Sendable {
        private weak var manager: BlazeBackgroundTransferManager?
        private let redirectPolicy: BlazeRedirectPolicy
        private let sensitiveRedirectHeaders: Set<String>
        private let authenticationChallengeHandler: BlazeAuthenticationChallengeHandler?
        private let taintedCrossOriginTaskIDs = BlazeLock<Set<Int>>([])
        private let challengeQueue = DispatchQueue(
            label: "com.blaze.background.challenge",
            qos: .userInitiated,
            attributes: .concurrent
        )

        private static let defaultSensitiveHeaders: Set<String> = [
            "authorization", "proxy-authorization", "cookie", "x-api-key"
        ]

        init(
            redirectPolicy: BlazeRedirectPolicy,
            additionalSensitiveRedirectHeaders: Set<String>,
            authenticationChallengeHandler: BlazeAuthenticationChallengeHandler?
        ) {
            self.redirectPolicy = redirectPolicy
            self.sensitiveRedirectHeaders = Self.defaultSensitiveHeaders.union(
                additionalSensitiveRedirectHeaders.map { $0.lowercased() }
            )
            self.authenticationChallengeHandler = authenticationChallengeHandler
        }

        func attach(manager: BlazeBackgroundTransferManager) {
            self.manager = manager
        }

        func urlSession(
            _ session: URLSession,
            didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            handleChallenge(challenge, completionHandler: completionHandler)
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            handleChallenge(challenge, completionHandler: completionHandler)
        }

        private func handleChallenge(
            _ challenge: URLAuthenticationChallenge,
            completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            guard let authenticationChallengeHandler else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            challengeQueue.async {
                let (disposition, credential) = authenticationChallengeHandler(challenge)
                completionHandler(disposition, credential)
            }
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            let taskID = task.taskIdentifier
            let hopSource = response.url ?? task.currentRequest?.url ?? task.originalRequest?.url
            let matchesOriginal = BlazeDefaultTrustDelegate.isSameOrigin(
                original: task.originalRequest?.url,
                redirected: request.url
            )
            let matchesCurrent = BlazeDefaultTrustDelegate.isSameOrigin(
                original: hopSource,
                redirected: request.url
            )
            let sameOrigin = matchesOriginal && matchesCurrent

            let isTainted = taintedCrossOriginTaskIDs.withLock { tainted -> Bool in
                if !sameOrigin {
                    tainted.insert(taskID)
                    return true
                }
                return tainted.contains(taskID)
            }

            switch redirectPolicy {
            case .followAll:
                if sameOrigin && !isTainted {
                    completionHandler(request)
                } else {
                    var sanitized = request
                    if let fields = sanitized.allHTTPHeaderFields {
                        for key in fields.keys where sensitiveRedirectHeaders.contains(key.lowercased()) {
                            sanitized.setValue(nil, forHTTPHeaderField: key)
                        }
                    }
                    if sanitized.httpBody != nil || sanitized.httpBodyStream != nil {
                        sanitized.httpBody = nil
                        sanitized.httpBodyStream = nil
                        sanitized.setValue(nil, forHTTPHeaderField: "Content-Length")
                        sanitized.setValue(nil, forHTTPHeaderField: "Content-Type")
                    }
                    completionHandler(sanitized)
                }
            case .deny:
                completionHandler(nil)
            case .followSameHostOnly:
                completionHandler((sameOrigin && !isTainted) ? request : nil)
            }
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didSendBodyData bytesSent: Int64,
            totalBytesSent: Int64,
            totalBytesExpectedToSend: Int64
        ) {
            manager?.handleUploadProgress(
                taskIdentifier: task.taskIdentifier,
                totalSent: totalBytesSent,
                totalExpected: totalBytesExpectedToSend
            )
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            manager?.handleUploadResponseData(task: dataTask, data: data)
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didWriteData bytesWritten: Int64,
            totalBytesWritten: Int64,
            totalBytesExpectedToWrite: Int64
        ) {
            manager?.handleDownloadProgress(
                taskIdentifier: downloadTask.taskIdentifier,
                totalWritten: totalBytesWritten,
                totalExpected: totalBytesExpectedToWrite
            )
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didFinishDownloadingTo location: URL
        ) {
            manager?.handleDownloadFinished(downloadTask: downloadTask, location: location)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            taintedCrossOriginTaskIDs.withLock { _ = $0.remove(task.taskIdentifier) }
            manager?.handleTaskCompleted(task: task, error: error)
        }

        func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
            manager?.handleSessionFinishedEvents()
        }

        func urlSession(_ session: URLSession, didBecomeInvalidWithError error: (any Error)?) {
            taintedCrossOriginTaskIDs.withLock { $0.removeAll() }
            manager?.handleSessionFinishedEvents()
        }
    }
}
