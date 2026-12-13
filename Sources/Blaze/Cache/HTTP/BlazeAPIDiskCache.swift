import CryptoKit
import Foundation

// MARK: - Persistent Disk API Response Cache (Survives OOM Purge)

internal final class BlazeAPIDiskCache: @unchecked Sendable {
    private struct Metadata: Codable {
        let statusCode: Int
        let headers: BlazeHeaders
        let url: URL?
        let cachedAt: Date
        let etag: String?
        let lastModified: String?
        let varyHeaders: [String: String]?
    }

    private struct IndexEntry: Sendable {
        let stem: String
        var totalSize: Int
        var lastAccess: Date
    }

    private struct IndexState: Sendable {
        var isPopulated = false
        var entries: [String: IndexEntry] = [:]
        var totalBytes: Int = 0
        var generation: UInt64 = 0
    }

    private let maxBytes: Int
    internal let directory: URL
    private let fileManager = FileManager.default
    private let ioQueue = DispatchQueue(label: "com.blaze.api.diskcache", qos: .utility)
    private let encryptionKey: SymmetricKey?
    private let indexLock = BlazeLock<IndexState>(IndexState())

    init(namespace: String, maxBytes: Int, encryptionKey: SymmetricKey? = nil) {
        self.maxBytes = max(0, maxBytes)
        self.encryptionKey = encryptionKey
        let safeNS = BlazeFileOperations.sanitizeNamespace(namespace)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let finalNS = safeNS.isEmpty ? "default" : safeNS

        let cacheRoot = Self.resolveCacheRoot(
            preferred: fileManager.urls(for: .cachesDirectory, in: .userDomainMask),
            fallback: fileManager.temporaryDirectory
        )
        let dir = cacheRoot
            .appendingPathComponent("BlazeAPICache", isDirectory: true)
            .appendingPathComponent(finalNS, isDirectory: true)
        self.directory = dir
        if self.maxBytes > 0 {
            let expectedGeneration = indexLock.value.generation
            ioQueue.async {
                let fm = FileManager.default
                try? BlazeFileOperations.ensureDirectory(dir, excludingFromBackup: true, fileManager: fm)
                Self.cleanupOrphanedTrashDirectories(in: dir.deletingLastPathComponent(), fileManager: fm)
                self.populateIndexFromDisk(expectedGeneration: expectedGeneration)
            }
        } else {
            indexLock.withLock { $0.isPopulated = true }
        }
    }

    private func populateIndexFromDisk(expectedGeneration: UInt64) {
        guard let items = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        ) else {
            indexLock.withLock { state in
                if state.generation == expectedGeneration {
                    state.entries.removeAll()
                    state.totalBytes = 0
                    state.isPopulated = true
                }
            }
            return
        }

        var sizesByStem: [String: (datSize: Int, metaSize: Int, modifiedAt: Date, hasDat: Bool)] = [:]
        for item in items {
            let ext = item.pathExtension
            guard ext == "dat" || ext == "meta" else { continue }
            let stem = item.deletingPathExtension().lastPathComponent
            let attrs = BlazeFileOperations.diskEntryAttributes(for: item)
            var current = sizesByStem[stem] ?? (0, 0, .distantPast, false)
            if ext == "dat" {
                current.datSize = attrs.size
                current.modifiedAt = attrs.modifiedAt
                current.hasDat = true
            } else {
                current.metaSize = attrs.size
            }
            sizesByStem[stem] = current
        }

        var builtEntries: [String: IndexEntry] = [:]
        var total = 0
        for (stem, info) in sizesByStem where info.hasDat {
            let size = info.datSize + info.metaSize
            builtEntries[stem] = IndexEntry(stem: stem, totalSize: size, lastAccess: info.modifiedAt)
            total += size
        }

        indexLock.withLock { state in
            guard state.generation == expectedGeneration else { return }
            for (stem, entry) in builtEntries where state.entries[stem] == nil {
                state.entries[stem] = entry
                state.totalBytes += entry.totalSize
            }
            state.isPopulated = true
        }
    }

    internal static func resolveCacheRoot(preferred: [URL], fallback: URL) -> URL {
        preferred.first ?? fallback
    }

    private static func cleanupOrphanedTrashDirectories(in parent: URL, fileManager: FileManager) {
        guard let items = try? fileManager.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) else {
            return
        }
        for item in items where item.lastPathComponent.hasPrefix(BlazeDiskStorageEngine.trashPrefix) {
            try? fileManager.removeItem(at: item)
        }
    }

    func entry(for key: String) -> BlazeCachedAPIResponse? {
        guard maxBytes > 0 else { return nil }
        return ioQueue.sync {
            performEntryRead(for: key)
        }
    }

    func entryAsync(for key: String) async -> BlazeCachedAPIResponse? {
        guard maxBytes > 0 else { return nil }
        return await withCheckedContinuation { continuation in
            ioQueue.async {
                continuation.resume(returning: self.performEntryRead(for: key))
            }
        }
    }

    func store(_ response: BlazeCachedAPIResponse, for key: String) {
        guard maxBytes > 0, response.data.count <= maxBytes else { return }
        ioQueue.sync {
            performStore(response, for: key)
        }
    }

    func storeAsync(_ response: BlazeCachedAPIResponse, for key: String) async {
        guard maxBytes > 0, response.data.count <= maxBytes else { return }
        await withCheckedContinuation { continuation in
            ioQueue.async {
                self.performStore(response, for: key)
                continuation.resume()
            }
        }
    }

    func remove(for key: String) {
        guard maxBytes > 0 else { return }
        let stem = Self.keyDigest(for: key)
        indexLock.withLock { state in
            if let removed = state.entries.removeValue(forKey: stem) {
                state.totalBytes = max(0, state.totalBytes - removed.totalSize)
            }
        }
        ioQueue.async {
            self.performRemove(forStem: stem)
        }
    }

    func removeAsync(for key: String) async {
        guard maxBytes > 0 else { return }
        let stem = Self.keyDigest(for: key)
        indexLock.withLock { state in
            if let removed = state.entries.removeValue(forKey: stem) {
                state.totalBytes = max(0, state.totalBytes - removed.totalSize)
            }
        }
        await withCheckedContinuation { continuation in
            ioQueue.async {
                self.performRemove(forStem: stem)
                continuation.resume()
            }
        }
    }

    func clearAll() {
        indexLock.withLock { state in
            state.entries.removeAll()
            state.totalBytes = 0
            state.isPopulated = true
            state.generation &+= 1
        }
        ioQueue.async {
            self.performClearAllOnIOQueue()
        }
    }

    func clearAllAsync() async {
        indexLock.withLock { state in
            state.entries.removeAll()
            state.totalBytes = 0
            state.isPopulated = true
            state.generation &+= 1
        }
        await withCheckedContinuation { continuation in
            ioQueue.async {
                self.performClearAllOnIOQueue()
                continuation.resume()
            }
        }
    }

    private func performClearAllOnIOQueue() {
        guard fileManager.fileExists(atPath: directory.path) else { return }
        BlazeFileOperations.trashDirectoryReplacingWithEmpty(
            directory,
            excludingFromBackup: true,
            fileManager: fileManager
        )
    }

    var entryCount: Int {
        guard maxBytes > 0 else { return 0 }
        let snapshot = indexLock.value
        if snapshot.isPopulated {
            return snapshot.entries.count
        }
        return ioQueue.sync {
            readEntryCountOnIOQueue()
        }
    }

    func entryCountAsync() async -> Int {
        guard maxBytes > 0 else { return 0 }
        let snapshot = indexLock.value
        if snapshot.isPopulated {
            return snapshot.entries.count
        }
        return await withCheckedContinuation { continuation in
            ioQueue.async {
                continuation.resume(returning: self.readEntryCountOnIOQueue())
            }
        }
    }

    private func readEntryCountOnIOQueue() -> Int {
        guard fileManager.fileExists(atPath: directory.path) else {
            indexLock.withLock { state in
                state.entries.removeAll()
                state.totalBytes = 0
                state.isPopulated = true
            }
            return 0
        }
        let gen = indexLock.value.generation
        if !indexLock.value.isPopulated {
            populateIndexFromDisk(expectedGeneration: gen)
        }
        return indexLock.value.entries.count
    }

    private func performRemove(forStem stem: String) {
        let dataURL = dataFileURL(forStem: stem)
        let metaURL = metaFileURL(forStem: stem)
        try? fileManager.removeItem(at: dataURL)
        try? fileManager.removeItem(at: metaURL)
    }

    private func performEntryRead(for key: String) -> BlazeCachedAPIResponse? {
        let stem = Self.keyDigest(for: key)
        let indexSnapshot = indexLock.value
        if indexSnapshot.isPopulated && indexSnapshot.entries[stem] == nil {
            return nil
        }

        let dataURL = dataFileURL(forStem: stem)
        let metaURL = metaFileURL(forStem: stem)
        let decoder = JSONDecoder()
        guard fileManager.fileExists(atPath: dataURL.path),
              let rawMetaData = try? Data(contentsOf: metaURL),
              let metaData = decryptIfNeeded(rawMetaData),
              let meta = try? decoder.decode(Metadata.self, from: metaData),
              let rawBodyData = try? Data(contentsOf: dataURL),
              let bodyData = decryptIfNeeded(rawBodyData) else {
            indexLock.withLock { state in
                if let removed = state.entries.removeValue(forKey: stem) {
                    state.totalBytes = max(0, state.totalBytes - removed.totalSize)
                }
            }
            return nil
        }

        let accessTime = Date()
        let diskMtime = (try? dataURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if diskMtime.map({ accessTime.timeIntervalSince($0) >= 60 }) ?? true {
            var mutableDataURL = dataURL
            var resourceValues = URLResourceValues()
            resourceValues.contentModificationDate = accessTime
            try? mutableDataURL.setResourceValues(resourceValues)
        }

        indexLock.withLock { state in
            if var existing = state.entries[stem] {
                existing.lastAccess = accessTime
                state.entries[stem] = existing
            } else {
                let totalSize = rawBodyData.count + rawMetaData.count
                state.entries[stem] = IndexEntry(stem: stem, totalSize: totalSize, lastAccess: accessTime)
                state.totalBytes += totalSize
            }
        }

        return BlazeCachedAPIResponse(
            data: bodyData,
            statusCode: meta.statusCode,
            headers: meta.headers,
            url: meta.url,
            cachedAt: meta.cachedAt,
            etag: meta.etag,
            lastModified: meta.lastModified,
            varyHeaders: meta.varyHeaders
        )
    }

    private func performStore(_ response: BlazeCachedAPIResponse, for key: String) {
        let storeGeneration = indexLock.value.generation
        do {
            try BlazeFileOperations.ensureDirectory(directory, excludingFromBackup: true, fileManager: fileManager)
        } catch {
            return
        }
        let stem = Self.keyDigest(for: key)
        let dataURL = dataFileURL(forStem: stem)
        let metaURL = metaFileURL(forStem: stem)
        let meta = Metadata(
            statusCode: response.statusCode,
            headers: response.headers,
            url: response.url,
            cachedAt: response.cachedAt,
            etag: response.etag,
            lastModified: response.lastModified,
            varyHeaders: response.varyHeaders
        )
        guard let encodedMeta = try? JSONEncoder().encode(meta),
              let dataToWrite = encryptIfNeeded(response.data),
              let metaToWrite = encryptIfNeeded(encodedMeta) else {
            return
        }
        do {
            try dataToWrite.write(
                to: dataURL,
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
            try metaToWrite.write(
                to: metaURL,
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
        } catch {
            try? fileManager.removeItem(at: dataURL)
            try? fileManager.removeItem(at: metaURL)
            indexLock.withLock { state in
                if let removed = state.entries.removeValue(forKey: stem) {
                    state.totalBytes = max(0, state.totalBytes - removed.totalSize)
                }
            }
            return
        }

        let entrySize = dataToWrite.count + metaToWrite.count
        let now = Date()
        let shouldPrune = indexLock.withLock { state -> Bool in
            guard state.generation == storeGeneration else { return false }
            if let old = state.entries[stem] {
                state.totalBytes = max(0, state.totalBytes - old.totalSize)
            }
            state.entries[stem] = IndexEntry(stem: stem, totalSize: entrySize, lastAccess: now)
            state.totalBytes += entrySize
            return state.totalBytes > maxBytes
        }

        if shouldPrune {
            pruneIfNeeded(excluding: dataURL)
        }
    }

    private func encryptIfNeeded(_ data: Data) -> Data? {
        guard let encryptionKey else { return data }
        return try? AES.GCM.seal(data, using: encryptionKey).combined
    }

    private func decryptIfNeeded(_ data: Data) -> Data? {
        guard let encryptionKey else { return data }
        guard let sealedBox = try? AES.GCM.SealedBox(combined: data) else { return nil }
        return try? AES.GCM.open(sealedBox, using: encryptionKey)
    }

    internal static func keyDigest(for key: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        return BlazeRuntimeSupport.sha256Hex(digest)
    }

    private func dataFileURL(forStem stem: String) -> URL {
        directory.appendingPathComponent("\(stem).dat")
    }

    private func metaFileURL(forStem stem: String) -> URL {
        directory.appendingPathComponent("\(stem).meta")
    }

    internal func pruneIfNeeded(excluding keepURL: URL) {
        let keepStem = keepURL.deletingPathExtension().lastPathComponent
        let indexedSnapshot = indexLock.value
        if indexedSnapshot.isPopulated, indexedSnapshot.entries[keepStem] != nil {
            if indexedSnapshot.totalBytes <= maxBytes {
                return
            }
            var totalSize = indexedSnapshot.totalBytes
            let ordered = indexedSnapshot.entries.values.sorted { $0.lastAccess < $1.lastAccess }
            var evictedStems: [(stem: String, size: Int)] = []
            for entry in ordered where totalSize > maxBytes {
                if entry.stem == keepStem { continue }
                performRemove(forStem: entry.stem)
                totalSize -= entry.totalSize
                evictedStems.append((entry.stem, entry.totalSize))
            }
            if !evictedStems.isEmpty {
                indexLock.withLock { state in
                    for removed in evictedStems {
                        if let current = state.entries.removeValue(forKey: removed.stem) {
                            state.totalBytes = max(0, state.totalBytes - current.totalSize)
                        }
                    }
                }
            }
            return
        }

        guard let items = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        ) else {
            return
        }
        var dataFiles: [(url: URL, stem: String, size: Int, metaSize: Int, modifiedAt: Date)] = []
        var totalSize = 0
        for item in items {
            let attrs = BlazeFileOperations.diskEntryAttributes(for: item)
            totalSize += attrs.size
            if item.pathExtension == "dat" {
                let meta = item.deletingPathExtension().appendingPathExtension("meta")
                let metaSize = (try? meta.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                dataFiles.append((item, item.deletingPathExtension().lastPathComponent, attrs.size, metaSize, attrs.modifiedAt))
            }
        }
        guard totalSize > maxBytes else { return }
        var evictedStems: Set<String> = []
        for entry in dataFiles.sorted(by: { $0.modifiedAt < $1.modifiedAt }) where totalSize > maxBytes {
            if entry.url == keepURL { continue }
            let meta = entry.url.deletingPathExtension().appendingPathExtension("meta")
            try? fileManager.removeItem(at: entry.url)
            try? fileManager.removeItem(at: meta)
            totalSize -= (entry.size + entry.metaSize)
            evictedStems.insert(entry.stem)
        }
        if !evictedStems.isEmpty {
            indexLock.withLock { state in
                for stem in evictedStems {
                    if let removed = state.entries.removeValue(forKey: stem) {
                        state.totalBytes = max(0, state.totalBytes - removed.totalSize)
                    }
                }
            }
        }
    }
}
