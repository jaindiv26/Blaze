import CryptoKit
import Foundation

// MARK: - Binary Disk Cache, LRU Pruning & Resilient Downloads

extension BlazeCDNClient {
    public func clearCaches() {
        purgeInMemoryAssets(reason: .manual)
        imagePipeline.cache.removeAll()
        binaryIndexLock.withLock { state in
            state.entries.removeAll()
            state.totalBytes = 0
            state.isPopulated = true
            state.generation &+= 1
        }
        ioQueue.async {
            self.performClearBinaryCacheOnIOQueue()
        }
    }

    public func clearCachesAsync() async {
        purgeInMemoryAssets(reason: .manual)
        imagePipeline.cache.removeAll()
        binaryIndexLock.withLock { state in
            state.entries.removeAll()
            state.totalBytes = 0
            state.isPopulated = true
            state.generation &+= 1
        }
        await withCheckedContinuation { continuation in
            ioQueue.async {
                self.performClearBinaryCacheOnIOQueue()
                continuation.resume()
            }
        }
    }

    internal func performClearBinaryCacheOnIOQueue() {
        BlazeFileOperations.trashDirectoryReplacingWithEmpty(
            diskCacheDirectory,
            excludingFromBackup: true,
            fileManager: fileManager
        )
    }

    public func binaryDiskCacheUsageBytes() -> Int {
        guard fileManager.fileExists(atPath: diskCacheDirectory.path) else {
            binaryIndexLock.withLock { state in
                state.entries.removeAll()
                state.totalBytes = 0
                state.isPopulated = true
            }
            return 0
        }
        let snapshot = binaryIndexLock.value
        if snapshot.isPopulated {
            return snapshot.totalBytes
        }
        return ioQueue.sync {
            let gen = binaryIndexLock.value.generation
            if !binaryIndexLock.value.isPopulated {
                populateBinaryIndexFromDisk(expectedGeneration: gen)
            }
            return binaryIndexLock.value.totalBytes
        }
    }

    public func binaryDiskCacheUsageBytesAsync() async -> Int {
        let snapshot = binaryIndexLock.value
        if snapshot.isPopulated {
            return snapshot.totalBytes
        }
        return await withCheckedContinuation { continuation in
            ioQueue.async {
                guard self.fileManager.fileExists(atPath: self.diskCacheDirectory.path) else {
                    self.binaryIndexLock.withLock { state in
                        state.entries.removeAll()
                        state.totalBytes = 0
                        state.isPopulated = true
                    }
                    continuation.resume(returning: 0)
                    return
                }
                let gen = self.binaryIndexLock.value.generation
                if !self.binaryIndexLock.value.isPopulated {
                    self.populateBinaryIndexFromDisk(expectedGeneration: gen)
                }
                continuation.resume(returning: self.binaryIndexLock.value.totalBytes)
            }
        }
    }

    internal func populateBinaryIndexFromDisk(expectedGeneration: UInt64) {
        let items = diskCacheEntries(includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])
        var grouped: [String: (fileURL: URL?, size: Int, modifiedAt: Date)] = [:]
        for item in items {
            let name = item.lastPathComponent
            if name.hasPrefix(".staging-") || name.hasPrefix(".trash-") { continue }
            let attrs = BlazeRuntimeSupport.diskEntryAttributes(for: item)
            if item.pathExtension == "meta" {
                let assetKey = item.deletingPathExtension().lastPathComponent
                var current = grouped[assetKey] ?? (nil, 0, .distantPast)
                current.size += attrs.size
                grouped[assetKey] = current
            } else {
                let assetKey = name
                var current = grouped[assetKey] ?? (item, 0, attrs.modifiedAt)
                current.fileURL = item
                current.size += attrs.size
                current.modifiedAt = attrs.modifiedAt
                grouped[assetKey] = current
            }
        }

        var built: [String: BinaryIndexEntry] = [:]
        for (key, info) in grouped {
            guard let fileURL = info.fileURL else { continue }
            built[key] = BinaryIndexEntry(fileURL: fileURL, totalSize: info.size, modifiedAt: info.modifiedAt)
        }

        binaryIndexLock.withLock { state in
            guard state.generation == expectedGeneration else { return }
            for (key, entry) in built where state.entries[key] == nil {
                state.entries[key] = entry
                state.totalBytes += entry.totalSize
            }
            state.isPopulated = true
        }
    }

    private func diskCacheEntries(includingPropertiesForKeys keys: [URLResourceKey]?) -> [URL] {
        (try? fileManager.contentsOfDirectory(
            at: diskCacheDirectory,
            includingPropertiesForKeys: keys
        )) ?? []
    }

    internal func cachedFileURL(
        for url: URL,
        headers: BlazeHeaders = BlazeHeaders(),
        fileExtension: String
    ) -> URL {
        var keySource = configuration.cacheKeyProvider?(url) ?? url.absoluteString
        let pairs = headers.sortedPairs
        if !pairs.isEmpty {
            let serialized = pairs
                .map { "\($0.name.lowercased())=\($0.value)" }
                .joined(separator: "\n")
            keySource += "|headers:\(serialized)"
        }
        let digest = SHA256.hash(data: Data(keySource.utf8))
        let hex = BlazeRuntimeSupport.sha256Hex(digest)
        return diskCacheDirectory.appendingPathComponent("\(hex).\(fileExtension)")
    }

    private func metadataFileURL(for assetURL: URL) -> URL {
        assetURL.appendingPathExtension("meta")
    }

    private func readMetadata(for assetURL: URL) -> CacheMetadata? {
        guard let data = try? Data(contentsOf: metadataFileURL(for: assetURL)) else { return nil }
        return try? JSONDecoder().decode(CacheMetadata.self, from: data)
    }

    private func writeMetadata(_ metadata: CacheMetadata, for assetURL: URL) {
        if let data = try? JSONEncoder().encode(metadata) {
            try? data.write(to: metadataFileURL(for: assetURL), options: [.atomic])
        }
    }

    private func touchFile(_ url: URL) {
        try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    private func performIO<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            ioQueue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    internal static func cleanupOrphanedEntries(
        in directory: URL,
        parentDirectory: URL,
        fileManager: FileManager
    ) {
        if let dirItems = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for item in dirItems {
                let name = item.lastPathComponent
                if name.hasPrefix(".staging-") || name.hasPrefix(".trash-") {
                    try? fileManager.removeItem(at: item)
                }
            }
        }
        if let parentItems = try? fileManager.contentsOfDirectory(at: parentDirectory, includingPropertiesForKeys: nil) {
            for item in parentItems where item.lastPathComponent.hasPrefix(".trash-") {
                try? fileManager.removeItem(at: item)
            }
        }
    }

    /// Evicts least-recently-used binary files and `.meta` sidecars so disk usage stays within `diskCacheSizeLimitBytes`.
    internal func pruneBinaryDiskCacheIfNeeded(excluding keepFile: URL) {
        let limit = configuration.diskCacheSizeLimitBytes
        guard limit > 0 else { return }

        if !binaryIndexLock.value.isPopulated {
            populateBinaryIndexFromDisk(expectedGeneration: binaryIndexLock.value.generation)
        }

        let snapshot: (totalBytes: Int, candidates: [BinaryIndexEntry])? = binaryIndexLock.withLock { state in
            guard state.totalBytes > limit else { return nil }
            return (state.totalBytes, state.entries.values.sorted { $0.modifiedAt < $1.modifiedAt })
        }
        guard let snapshot else { return }

        var remainingBytes = snapshot.totalBytes
        var evictedKeys: [String] = []
        for entry in snapshot.candidates where remainingBytes > limit {
            if entry.fileURL == keepFile { continue }
            let metaURL = metadataFileURL(for: entry.fileURL)
            try? fileManager.removeItem(at: entry.fileURL)
            try? fileManager.removeItem(at: metaURL)
            remainingBytes = max(0, remainingBytes - entry.totalSize)
            evictedKeys.append(entry.fileURL.lastPathComponent)
        }

        if !evictedKeys.isEmpty {
            binaryIndexLock.withLock { state in
                for key in evictedKeys {
                    if let removed = state.entries.removeValue(forKey: key) {
                        state.totalBytes = max(0, state.totalBytes - removed.totalSize)
                    }
                }
            }
        }
    }

    private func recordBinaryIndexUpdate(for targetFile: URL, modifiedAt: Date) {
        let key = targetFile.lastPathComponent
        let fileSize = BlazeRuntimeSupport.diskEntrySize(for: targetFile)
        let metaSize = BlazeRuntimeSupport.diskEntrySize(for: metadataFileURL(for: targetFile))
        let combined = fileSize + metaSize
        binaryIndexLock.withLock { state in
            if let existing = state.entries[key] {
                state.totalBytes = max(0, state.totalBytes - existing.totalSize)
            }
            state.entries[key] = BinaryIndexEntry(fileURL: targetFile, totalSize: combined, modifiedAt: modifiedAt)
            state.totalBytes += combined
            state.isPopulated = true
        }
    }

    internal func fetchAndCacheBinaryToDisk(
        urlRequest: URLRequest,
        isolationHeaders: BlazeHeaders = BlazeHeaders(),
        fileExtension: String,
        cachePolicy: BlazeCDNCachePolicy,
        priority: BlazeExecutionPriority
    ) async throws -> (URL, Bool) {
        guard let url = urlRequest.url else {
            throw BlazeError.invalidURL("Missing CDN request URL")
        }

        let cachingEnabled = configuration.diskCacheSizeLimitBytes > 0
        let targetFile = cachedFileURL(for: url, headers: isolationHeaders, fileExtension: fileExtension)
        let cachedMetadata: CacheMetadata?
        if cachingEnabled {
            let key = targetFile.lastPathComponent
            let fastMiss = binaryIndexLock.withLock { state in
                state.isPopulated && state.entries[key] == nil
            }
            if fastMiss {
                cachedMetadata = nil
            } else {
                cachedMetadata = try await performIO { [self] in
                    guard self.fileManager.fileExists(atPath: targetFile.path) else {
                        return nil
                    }
                    let meta = self.readMetadata(for: targetFile) ?? CacheMetadata(cachedAt: Date.distantPast, etag: nil)
                    guard meta.isCacheable != false else {
                        return nil
                    }
                    let touchDate = Date()
                    let shouldTouchDisk = self.binaryIndexLock.withLock { state -> Bool in
                        let previous = state.entries[key]?.modifiedAt
                        state.entries[key]?.modifiedAt = touchDate
                        return previous.map { touchDate.timeIntervalSince($0) >= 60 } ?? true
                    }
                    if shouldTouchDisk {
                        self.ioQueue.async {
                            self.touchFile(targetFile)
                        }
                    }
                    return meta
                }
            }
        } else {
            cachedMetadata = nil
        }

        var outboundRequest = urlRequest
        if cachingEnabled {
            switch cachePolicy {
            case .returnCacheDataElseLoad(let maxAge):
                if let metadata = cachedMetadata, metadata.isFresh(clientMaxAge: maxAge) {
                    return (targetFile, true)
                }
            case .reloadIgnoringCache:
                break
            case .revalidateETag:
                if let metadata = cachedMetadata,
                   let etag = metadata.etag,
                   !etag.isEmpty {
                    outboundRequest.setValue(etag, forHTTPHeaderField: "If-None-Match")
                }
            }
        }

        let isReloadIgnoringCache = (cachePolicy == .reloadIgnoringCache)
        let requestSnapshot = outboundRequest
        let allow304 = cachingEnabled && cachePolicy == .revalidateETag && cachedMetadata != nil
        let performDownload: @Sendable () async throws -> (URL, Bool) = { [self] in
            let targetKey = targetFile.path
            let startEpoch = self.binaryWriteEpochLock.withLock { epochs -> UInt64 in
                if isReloadIgnoringCache {
                    let next = (epochs[targetKey] ?? 0) &+ 1
                    epochs[targetKey] = next
                    return next
                }
                return epochs[targetKey] ?? 0
            }

            let stagingURL = self.diskCacheDirectory.appendingPathComponent(
                ".staging-\(self.instanceID.uuidString)-\(UUID().uuidString).\(fileExtension)"
            )
            defer {
                if self.fileManager.fileExists(atPath: stagingURL.path) {
                    try? self.fileManager.removeItem(at: stagingURL)
                }
            }

            let downloadOutcome = try await self.executeResilientDownload(
                requestSnapshot,
                destinationURL: stagingURL,
                priority: priority,
                allow304: allow304
            )

            if downloadOutcome.wasNotModified, let previous = cachedMetadata {
                let revalidatedAt = Date()
                let has304Directives = downloadOutcome.headers["Cache-Control"] != nil
                    || downloadOutcome.headers["Expires"] != nil
                    || downloadOutcome.headers["Age"] != nil
                    || downloadOutcome.headers["Pragma"] != nil
                let refreshedPolicy = has304Directives
                    ? BlazeHTTPCacheEvaluator.evaluateStoragePolicy(
                        headers: downloadOutcome.headers,
                        statusCode: 200,
                        allowConditionalRevalidation: true,
                        now: revalidatedAt
                    )
                    : nil
                try await self.performIO { [self] in
                    let latestEpoch = self.binaryWriteEpochLock.value[targetKey] ?? 0
                    if !isReloadIgnoringCache,
                       latestEpoch != startEpoch,
                       self.fileManager.fileExists(atPath: targetFile.path) {
                        return
                    }
                    let newETag = downloadOutcome.headers["ETag"] ?? previous.etag
                    let meta = CacheMetadata(
                        cachedAt: revalidatedAt,
                        etag: newETag,
                        isCacheable: nil,
                        mustRevalidate: (refreshedPolicy?.mustRevalidate ?? previous.mustRevalidate) == true ? true : nil,
                        freshUntil: refreshedPolicy?.freshUntil ?? previous.freshUntil,
                        initialAge: refreshedPolicy?.initialAge
                    )
                    self.writeMetadata(meta, for: targetFile)
                    self.recordBinaryIndexUpdate(for: targetFile, modifiedAt: revalidatedAt)
                    self.ioQueue.async {
                        self.touchFile(targetFile)
                    }
                }
                return (targetFile, true)
            }

            let now = Date()
            let storagePolicy = BlazeHTTPCacheEvaluator.evaluateStoragePolicy(
                headers: downloadOutcome.headers,
                statusCode: downloadOutcome.statusCode,
                allowConditionalRevalidation: cachePolicy == .revalidateETag,
                now: now
            )

            try await self.performIO { [self] in
                let latestEpoch = self.binaryWriteEpochLock.value[targetKey] ?? 0
                if !isReloadIgnoringCache,
                   latestEpoch != startEpoch,
                   self.fileManager.fileExists(atPath: targetFile.path) {
                    return
                }
                try BlazeFileOperations.ensureDirectory(
                    self.diskCacheDirectory,
                    excludingFromBackup: true,
                    fileManager: self.fileManager
                )
                try BlazeDefaultTrustDelegate.moveDownloadedFile(from: stagingURL, to: targetFile)
                if cachingEnabled {
                    if !storagePolicy.isCacheable {
                        self.writeMetadata(
                            CacheMetadata(
                                cachedAt: Date.distantPast,
                                etag: nil,
                                isCacheable: false
                            ),
                            for: targetFile
                        )
                    } else {
                        let etag = downloadOutcome.headers["ETag"]
                        self.writeMetadata(
                            CacheMetadata(
                                cachedAt: now,
                                etag: etag,
                                isCacheable: nil,
                                mustRevalidate: storagePolicy.mustRevalidate ? true : nil,
                                freshUntil: storagePolicy.freshUntil,
                                initialAge: storagePolicy.initialAge
                            ),
                            for: targetFile
                        )
                    }
                    self.recordBinaryIndexUpdate(for: targetFile, modifiedAt: now)
                    self.pruneBinaryDiskCacheIfNeeded(excluding: targetFile)
                } else {
                    self.recordBinaryIndexUpdate(for: targetFile, modifiedAt: now)
                }
            }
            return (targetFile, false)
        }

        let coalescerKey = isReloadIgnoringCache ? "\(targetFile.path)#reload" : targetFile.path
        return try await binaryCoalescer.run(
            key: coalescerKey,
            priority: priority.taskPriority,
            operation: performDownload
        )
    }

    // MARK: - Resilient CDN Execution

    private func executeResilientDownload(
        _ baseRequest: URLRequest,
        destinationURL: URL,
        priority: BlazeExecutionPriority,
        allow304: Bool
    ) async throws -> DownloadOutcome {
        let requestID = UUID()
        let endpoint = BlazeRuntimeSupport.targetEndpoint(for: baseRequest, fallbackBaseURL: configuration.baseURL)
        let cdnSession = self.session
        let delegate = self.trustDelegate
        let cooldownStore = self.http3CooldownStore
        let allowedStatuses = configuration.acceptableStatusCodes

        do {
            let result = try await executor.execute(
                requestID: requestID,
                method: .get,
                baseRequest: baseRequest,
                allowsRetry: true,
                allow304: allow304,
                captureBackendErrorBody: false
            ) { adapted in
                do {
                    let dlResult = try await cooldownStore.performWithFallback(adapted) { wireRequest in
                        try await Self.executeSingleDownloadTask(
                            wireRequest,
                            requestID: requestID,
                            destinationURL: destinationURL,
                            acceptableStatusCodes: allowedStatuses,
                            priority: priority,
                            session: cdnSession,
                            delegate: delegate
                        )
                    }
                    return .success(
                        (headers: dlResult.headers, transport: dlResult.transport),
                        statusCode: dlResult.statusCode,
                        headers: dlResult.headers,
                        metrics: nil
                    )
                } catch BlazeError.backendFailure(let statusCode, let responseHeaders, let bodyData) {
                    return .httpStatus(
                        statusCode: statusCode,
                        headers: responseHeaders,
                        bodyData: bodyData,
                        metrics: nil
                    )
                }
            }

            let resolvedOutcome: (headers: BlazeHeaders, transport: BlazeTransportMetrics?)?
            switch result.resolution {
            case .notModified:
                resolvedOutcome = nil
            case .success(let pair):
                resolvedOutcome = pair
            }

            _ = await executor.recordSuccess(
                requestID: requestID,
                method: .get,
                host: endpoint.host,
                path: endpoint.path,
                statusCode: result.statusCode,
                initMs: 0,
                networkMs: result.networkTimeMs,
                backoffWaitMs: result.backoffWaitTimeMs,
                parsingMs: 0,
                retryCount: result.retryCount,
                transport: resolvedOutcome?.transport ?? result.transport,
                attemptMetrics: result.attemptMetrics,
                context: result.lastContext
            )

            if let resolvedOutcome {
                return DownloadOutcome(wasNotModified: false, statusCode: result.statusCode, headers: resolvedOutcome.headers)
            } else {
                return DownloadOutcome(wasNotModified: true, statusCode: result.statusCode, headers: result.headers)
            }
        } catch let failure as BlazeResilientFailure {
            await executor.recordFailure(
                context: failure.context,
                error: failure.error,
                underlyingErrorInfo: failure.underlyingErrorInfo,
                initMs: 0,
                networkMs: failure.networkTimeMs,
                backoffWaitMs: failure.backoffWaitTimeMs,
                parsingMs: 0,
                retryCount: failure.retryCount,
                transport: failure.transport,
                attemptMetrics: failure.attemptMetrics,
                host: failure.host,
                path: failure.path,
                method: .get
            )
            throw failure.error
        } catch {
            throw BlazeError.classify(error)
        }
    }

    private static func executeSingleDownloadTask(
        _ urlRequest: URLRequest,
        requestID: UUID,
        destinationURL: URL,
        acceptableStatusCodes: ClosedRange<Int>,
        priority: BlazeExecutionPriority,
        session: URLSession,
        delegate: BlazeDefaultTrustDelegate
    ) async throws -> BlazeDownloadResult {
        let taskHolder = BlazeTaskHolder<URLSessionDownloadTask>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let dlTask = session.downloadTask(with: urlRequest)
                dlTask.priority = priority.urlSessionTaskPriority
                let reg = BlazeDefaultTrustDelegate.DownloadRegistration(
                    requestID: requestID,
                    destinationURL: destinationURL,
                    acceptableStatusCodes: acceptableStatusCodes,
                    progress: { _ in },
                    continuation: continuation
                )
                delegate.registerDownload(forTaskIdentifier: dlTask.taskIdentifier, registration: reg)
                taskHolder.register(dlTask)
                delegate.notifyDidResumeTask(dlTask, requestID: requestID)
                dlTask.resume()
            }
        } onCancel: {
            if let dlTask = taskHolder.cancel() {
                delegate.notifyDidCancelTask(dlTask, requestID: requestID)
                _ = delegate.consumeMetrics(forTaskIdentifier: dlTask.taskIdentifier)
                if let reg = delegate.removeDownload(forTaskIdentifier: dlTask.taskIdentifier) {
                    reg.cancelAndResume()
                }
            }
        }
    }

    internal static func executeSingleDataTask(
        _ urlRequest: URLRequest,
        requestID: UUID? = nil,
        priority: BlazeExecutionPriority,
        session: URLSession,
        delegate: BlazeDefaultTrustDelegate
    ) async throws -> (data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?) {
        let taskHolder = BlazeTaskHolder<URLSessionDataTask>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: urlRequest)
                task.priority = priority.urlSessionTaskPriority
                let reg = BlazeDefaultTrustDelegate.UploadRegistration(continuation: continuation)
                delegate.registerDataTask(
                    forTaskIdentifier: task.taskIdentifier,
                    requestID: requestID,
                    registration: reg
                )
                taskHolder.register(task)
                delegate.notifyDidResumeTask(task, requestID: requestID)
                task.resume()
            }
        } onCancel: {
            if let task = taskHolder.cancel() {
                delegate.notifyDidCancelTask(task, requestID: requestID)
                let reg = delegate.removeDataTask(forTaskIdentifier: task.taskIdentifier)
                _ = delegate.consumeMetrics(forTaskIdentifier: task.taskIdentifier)
                reg?.resume(with: .failure(BlazeError.cancelled))
            }
        }
    }
}
