import Foundation

/// Manages OS-scheduled background `URLSession` uploads & downloads with persistent `Codable`
/// disk manifests, durable upload staging files, App Group container support, and relaunch event recovery.
public final class BlazeBackgroundTransferManager: @unchecked Sendable {
    public let configuration: BlazeBackgroundTransferConfiguration
    public let storageDirectory: URL
    public let manifestURL: URL
    public let stagingDirectory: URL
    public let session: URLSession

    internal let fileManager = FileManager.default
    internal let store: BlazeBackgroundManifestStore

    internal static let maxUploadResponseBufferBytes = 16 * 1024 * 1024
    internal static let maxReplayedTerminalEvents = 64

    internal let recordsLock = BlazeLock<[Int: BlazeBackgroundTransferRecord]>([:])
    private let initialLoadGroup = DispatchGroup()
    internal let downloadOutcomesByTaskID = BlazeLock<[Int: Result<BlazeBackgroundTransferCompletion, BlazeError>]>([:])
    internal let uploadBuffersByTaskID = BlazeLock<[Int: Data]>([:])
    internal let uploadOverflowTaskIDs = BlazeLock<Set<Int>>([])
    internal let backgroundHandlersLock = BlazeLock<[(@Sendable () -> Void)]>([])
    private let eventContinuations = BlazeLock<[UUID: AsyncStream<BlazeBackgroundTransferEvent>.Continuation]>([:])
    private let pendingTerminalEvents = BlazeLock<[BlazeBackgroundTransferEvent]>([])
    private let onEventLock = BlazeLock<(@Sendable (BlazeBackgroundTransferEvent) -> Void)?>(nil)
    private let sessionDelegate: DelegateBridge

    /// Non-blocking initializer: offloads initial manifest loading to a background I/O queue so creating
    /// a `BlazeBackgroundTransferManager` on `@MainActor` never stalls the main thread.
    /// Any query (`pendingRecords()`, `reconcileActiveTasks()`) waits only if initial load is still in flight.
    public convenience init(
        configuration: BlazeBackgroundTransferConfiguration,
        onEvent: (@Sendable (BlazeBackgroundTransferEvent) -> Void)? = nil
    ) {
        let resolvedDir = BlazeBackgroundManifestStore.resolveStorageDirectory(
            configuration: configuration,
            fileManager: .default
        )
        let store = BlazeBackgroundManifestStore(storageDirectory: resolvedDir)
        self.init(
            configuration: configuration,
            store: store,
            initialRecords: nil,
            onEvent: onEvent
        )
        initialLoadGroup.enter()
        Task.detached(priority: .utility) { [weak self] in
            defer { self?.initialLoadGroup.leave() }
            let loaded = await store.prepareAndLoadAsync()
            guard let self else { return }
            self.recordsLock.withLock { map in
                for record in loaded where map[record.taskIdentifier] == nil {
                    map[record.taskIdentifier] = record
                }
            }
        }
    }

    /// Creates a `BlazeBackgroundTransferManager` while loading the persisted manifest off MainActor and
    /// Swift Concurrency's cooperative thread pool.
    public static func makeAsync(
        configuration: BlazeBackgroundTransferConfiguration,
        onEvent: (@Sendable (BlazeBackgroundTransferEvent) -> Void)? = nil
    ) async -> BlazeBackgroundTransferManager {
        let resolvedDir = BlazeBackgroundManifestStore.resolveStorageDirectory(
            configuration: configuration,
            fileManager: .default
        )
        let store = BlazeBackgroundManifestStore(storageDirectory: resolvedDir)
        let loadedRecords = await store.prepareAndLoadAsync()
        return BlazeBackgroundTransferManager(
            configuration: configuration,
            store: store,
            initialRecords: loadedRecords,
            onEvent: onEvent
        )
    }

    private init(
        configuration: BlazeBackgroundTransferConfiguration,
        store: BlazeBackgroundManifestStore,
        initialRecords: [BlazeBackgroundTransferRecord]?,
        onEvent: (@Sendable (BlazeBackgroundTransferEvent) -> Void)?
    ) {
        self.configuration = configuration
        self.store = store
        self.storageDirectory = store.storageDirectory
        self.manifestURL = store.manifestURL
        self.stagingDirectory = store.stagingDirectory
        self.onEventLock.setValue(onEvent)

        if let initialRecords {
            var initialMap: [Int: BlazeBackgroundTransferRecord] = [:]
            for record in initialRecords {
                initialMap[record.taskIdentifier] = record
            }
            self.recordsLock.setValue(initialMap)
        }

        let sessionConfig = BlazeURLSessionFactory.makeConfiguration(
            backgroundIdentifier: configuration.useEphemeralSessionForTesting ? nil : configuration.sessionIdentifier,
            sharedContainerIdentifier: configuration.sharedContainerIdentifier,
            requestTimeout: 60,
            resourceTimeout: configuration.timeoutIntervalForResource,
            waitsForConnectivity: true,
            allowsConstrainedNetworkAccess: configuration.allowsConstrainedNetworkAccess,
            allowsExpensiveNetworkAccess: configuration.allowsExpensiveNetworkAccess,
            allowsCellularAccess: configuration.allowsCellularAccess,
            httpMaximumConnectionsPerHost: configuration.httpMaximumConnectionsPerHost,
            protocolClasses: configuration.protocolClasses,
            isDiscretionary: configuration.isDiscretionary,
            sessionSendsLaunchEvents: configuration.sessionSendsLaunchEvents
        ) { config in
            config.httpAdditionalHeaders = nil
            config.httpCookieStorage = nil
            config.httpShouldSetCookies = false
        }

        let bridge = DelegateBridge(
            redirectPolicy: configuration.redirectPolicy,
            additionalSensitiveRedirectHeaders: configuration.additionalSensitiveRedirectHeaders,
            authenticationChallengeHandler: configuration.authenticationChallengeHandler
        )
        self.sessionDelegate = bridge

        let queue = OperationQueue()
        queue.name = "com.blaze.background.urlsession.\(BlazeFileOperations.sanitizeNamespace(configuration.sessionIdentifier))"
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
        await waitForInitialLoadAsync()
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
        initialLoadGroup.wait()

        let task = session.downloadTask(with: request)
        task.taskDescription = destinationURL.absoluteString
        let record = makeDownloadRecord(
            requestID: requestID,
            taskIdentifier: task.taskIdentifier,
            sourceURL: sourceURL,
            destinationURL: destinationURL
        )
        persistInsertQueued(record)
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
        await waitForInitialLoadAsync()
        let activeStore = store
        let prepared = try await BlazeRuntimeSupport.offloadIO {
            try activeStore.stageUploadFileIfNeeded(
                sourceFileURL: sourceFileURL,
                copyToStaging: copyToStaging,
                requestID: requestID,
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
        initialLoadGroup.wait()
        let prepared = try store.stageUploadFileIfNeeded(
            sourceFileURL: sourceFileURL,
            copyToStaging: copyToStaging,
            requestID: requestID,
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
        persistInsertQueued(record)
        task.resume()
        return record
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
        initialLoadGroup.wait()
        return Array(recordsLock.value.values).sorted { $0.createdAt < $1.createdAt }
    }

    /// Reconciles the disk manifest against `session.allTasks` (e.g., on app relaunch),
    /// pruning orphaned entries whose underlying system task no longer exists and deleting stale staging files.
    @discardableResult
    public func reconcileActiveTasks() async -> [BlazeBackgroundTransferRecord] {
        await waitForInitialLoadAsync()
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

        if !orphans.isEmpty {
            let stagingDir = stagingDirectory
            _ = try? await BlazeRuntimeSupport.offloadIO {
                let fm = FileManager.default
                for orphan in orphans {
                    if let staging = orphan.resolvedStagingFileURL(stagingDirectory: stagingDir) {
                        try? fm.removeItem(at: staging)
                    }
                }
            }
            await store.persistAsync(currentSnapshot())
        }
        return Array(recordsLock.value.values).sorted { $0.createdAt < $1.createdAt }
    }

    /// Cancels a single tracked transfer by `requestID`.
    public func cancelTransfer(requestID: UUID) async {
        await waitForInitialLoadAsync()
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

    // MARK: - Internal Coordination & Events

    private func waitForInitialLoadAsync() async {
        await withCheckedContinuation { continuation in
            initialLoadGroup.notify(queue: DispatchQueue.global(qos: .utility)) {
                continuation.resume()
            }
        }
    }

    internal func currentSnapshot() -> [BlazeBackgroundTransferRecord] {
        Array(recordsLock.value.values).sorted { $0.createdAt < $1.createdAt }
    }

    private func persistInsertQueued(_ record: BlazeBackgroundTransferRecord) {
        let snapshot = recordsLock.withLock { map -> [BlazeBackgroundTransferRecord] in
            map[record.taskIdentifier] = record
            return Array(map.values).sorted { $0.createdAt < $1.createdAt }
        }
        store.enqueuePersist(snapshot)
    }

    private func persistInsertAsync(_ record: BlazeBackgroundTransferRecord) async {
        let snapshot = recordsLock.withLock { map -> [BlazeBackgroundTransferRecord] in
            map[record.taskIdentifier] = record
            return Array(map.values).sorted { $0.createdAt < $1.createdAt }
        }
        await store.persistAsync(snapshot)
    }

    internal func removeRecordQueued(forTaskIdentifier taskIdentifier: Int) -> BlazeBackgroundTransferRecord? {
        let (removed, snapshot) = recordsLock.withLock { map -> (BlazeBackgroundTransferRecord?, [BlazeBackgroundTransferRecord]?) in
            guard let entry = map.removeValue(forKey: taskIdentifier) else {
                return (nil, nil)
            }
            return (entry, Array(map.values).sorted { $0.createdAt < $1.createdAt })
        }
        if let snapshot {
            store.enqueuePersist(snapshot)
        }
        return removed
    }

    internal func emit(_ event: BlazeBackgroundTransferEvent) {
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
}
