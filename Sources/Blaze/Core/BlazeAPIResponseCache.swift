import CryptoKit
import Foundation

// MARK: - In-Memory API Response Cache (OOM-purgeable)

internal final class BlazeResponseCache: @unchecked Sendable {
    private let maxBytes: Int
    private let lock = BlazeLock<CacheState>(CacheState())

    private struct Node {
        var response: BlazeCachedAPIResponse
        var prev: String?
        var next: String?
    }

    private struct CacheState {
        var nodes: [String: Node] = [:]
        var headKey: String?
        var tailKey: String?
        var totalBytes: Int = 0
    }

    init(maxBytes: Int = 16 * 1024 * 1024) {
        self.maxBytes = max(0, maxBytes)
    }

    func entry(for key: String) -> BlazeCachedAPIResponse? {
        lock.withLock { state in
            guard let node = state.nodes[key] else { return nil }
            if state.tailKey != key {
                unlink(key, in: &state)
                append(key, response: node.response, in: &state)
            }
            return node.response
        }
    }

    func store(_ response: BlazeCachedAPIResponse, for key: String) {
        guard maxBytes > 0, response.data.count <= maxBytes else { return }
        lock.withLock { state in
            if let removed = removeNode(key, in: &state) {
                state.totalBytes -= removed.data.count
            }
            append(key, response: response, in: &state)
            state.totalBytes += response.data.count

            while state.totalBytes > maxBytes, let oldestKey = state.headKey {
                if let evicted = removeNode(oldestKey, in: &state) {
                    state.totalBytes -= evicted.data.count
                }
            }
        }
    }

    @discardableResult
    func purgeAll() -> Int {
        lock.withLock { state in
            let count = state.nodes.count
            state.nodes.removeAll()
            state.headKey = nil
            state.tailKey = nil
            state.totalBytes = 0
            return count
        }
    }

    var currentEntryCount: Int {
        lock.value.nodes.count
    }

    var currentByteCount: Int {
        lock.value.totalBytes
    }

    private func unlink(_ key: String, in state: inout CacheState) {
        guard let node = state.nodes[key] else { return }
        if let prev = node.prev {
            state.nodes[prev]?.next = node.next
        } else {
            state.headKey = node.next
        }
        if let next = node.next {
            state.nodes[next]?.prev = node.prev
        } else {
            state.tailKey = node.prev
        }
    }

    @discardableResult
    private func removeNode(_ key: String, in state: inout CacheState) -> BlazeCachedAPIResponse? {
        unlink(key, in: &state)
        return state.nodes.removeValue(forKey: key)?.response
    }

    private func append(_ key: String, response: BlazeCachedAPIResponse, in state: inout CacheState) {
        let oldTail = state.tailKey
        state.nodes[key] = Node(response: response, prev: oldTail, next: nil)
        if let oldTail {
            state.nodes[oldTail]?.next = key
        } else {
            state.headKey = key
        }
        state.tailKey = key
    }
}

// MARK: - Persistent Disk API Response Cache (Survives OOM Purge)

internal final class BlazeAPIDiskCache: @unchecked Sendable {
    private struct Metadata: Codable {
        let statusCode: Int
        let headers: BlazeHeaders
        let url: URL?
        let cachedAt: Date
        let etag: String?
        let lastModified: String?
    }

    private let maxBytes: Int
    internal let directory: URL
    private let fileManager = FileManager.default
    private let ioQueue = DispatchQueue(label: "com.blaze.api.diskcache", qos: .utility)
    private let encryptionKey: SymmetricKey?

    init(namespace: String, maxBytes: Int, encryptionKey: SymmetricKey? = nil) {
        self.maxBytes = max(0, maxBytes)
        self.encryptionKey = encryptionKey
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._"))
        let cleaned = namespace.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let safeNS = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "."))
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
            let fm = self.fileManager
            ioQueue.async {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
        }
    }

    internal static func resolveCacheRoot(preferred: [URL], fallback: URL) -> URL {
        preferred.first ?? fallback
    }

    func entry(for key: String) -> BlazeCachedAPIResponse? {
        guard maxBytes > 0 else { return nil }
        return ioQueue.sync {
            let dataURL = dataFileURL(for: key)
            let metaURL = metaFileURL(for: key)
            guard fileManager.fileExists(atPath: dataURL.path),
                  let rawMetaData = try? Data(contentsOf: metaURL),
                  let rawBodyData = try? Data(contentsOf: dataURL),
                  let metaData = decryptIfNeeded(rawMetaData),
                  let bodyData = decryptIfNeeded(rawBodyData),
                  let meta = try? JSONDecoder().decode(Metadata.self, from: metaData) else {
                return nil
            }
            touch(dataURL)
            return BlazeCachedAPIResponse(
                data: bodyData,
                statusCode: meta.statusCode,
                headers: meta.headers,
                url: meta.url,
                cachedAt: meta.cachedAt,
                etag: meta.etag,
                lastModified: meta.lastModified
            )
        }
    }

    func store(_ response: BlazeCachedAPIResponse, for key: String) {
        guard maxBytes > 0, response.data.count <= maxBytes else { return }
        ioQueue.sync {
            try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            let dataURL = dataFileURL(for: key)
            let metaURL = metaFileURL(for: key)
            let meta = Metadata(
                statusCode: response.statusCode,
                headers: response.headers,
                url: response.url,
                cachedAt: response.cachedAt,
                etag: response.etag,
                lastModified: response.lastModified
            )
            guard let encodedMeta = try? JSONEncoder().encode(meta),
                  let dataToWrite = encryptIfNeeded(response.data),
                  let metaToWrite = encryptIfNeeded(encodedMeta) else {
                return
            }
            try? dataToWrite.write(
                to: dataURL,
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
            try? metaToWrite.write(
                to: metaURL,
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
            touch(dataURL)
            pruneIfNeeded(excluding: dataURL)
        }
    }

    func clearAll() {
        ioQueue.sync {
            guard let items = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
                return
            }
            for item in items {
                try? fileManager.removeItem(at: item)
            }
        }
    }

    var entryCount: Int {
        ioQueue.sync {
            guard let items = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
                return 0
            }
            return items.filter { $0.pathExtension == "dat" }.count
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

    private func dataFileURL(for key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("\(hex).dat")
    }

    private func metaFileURL(for key: String) -> URL {
        dataFileURL(for: key).deletingPathExtension().appendingPathExtension("meta")
    }

    private func touch(_ url: URL) {
        try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    internal func pruneIfNeeded(excluding keepURL: URL) {
        guard let items = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        ) else {
            return
        }
        var dataFiles: [(url: URL, size: Int, modifiedAt: Date)] = []
        var totalSize = 0
        for item in items {
            let attrs = BlazeRuntimeSupport.diskEntryAttributes(for: item)
            totalSize += attrs.size
            if item.pathExtension == "dat" {
                dataFiles.append((item, attrs.size, attrs.modifiedAt))
            }
        }
        guard totalSize > maxBytes else { return }
        for entry in dataFiles.sorted(by: { $0.modifiedAt < $1.modifiedAt }) where totalSize > maxBytes {
            if entry.url == keepURL { continue }
            let meta = entry.url.deletingPathExtension().appendingPathExtension("meta")
            let metaSize = (try? meta.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            try? fileManager.removeItem(at: entry.url)
            try? fileManager.removeItem(at: meta)
            totalSize -= (entry.size + metaSize)
        }
    }
}

// MARK: - Composed Two-Tier API Cache (`BlazeAPIResponseCaching`)

/// Default two-tier API cache coordinating OOM-purgeable RAM storage and optional persistent disk storage.
public final class BlazeTwoTierResponseCache: BlazeAPIResponseCaching, @unchecked Sendable {
    private let memoryCache: BlazeResponseCache
    private let diskCache: BlazeAPIDiskCache?

    public init(
        memoryLimitBytes: Int,
        diskLimitBytes: Int,
        namespace: String,
        encryptionKey: SymmetricKey? = nil
    ) {
        self.memoryCache = BlazeResponseCache(maxBytes: memoryLimitBytes)
        self.diskCache = diskLimitBytes > 0
            ? BlazeAPIDiskCache(namespace: namespace, maxBytes: diskLimitBytes, encryptionKey: encryptionKey)
            : nil
    }

    public var inMemoryEntryCount: Int {
        memoryCache.currentEntryCount
    }

    public var diskEntryCount: Int {
        diskCache?.entryCount ?? 0
    }

    public func entry(for key: String) -> BlazeCachedAPIResponse? {
        if let inMemory = memoryCache.entry(for: key) {
            return inMemory
        }
        if let onDisk = diskCache?.entry(for: key) {
            memoryCache.store(onDisk, for: key)
            return onDisk
        }
        return nil
    }

    public func store(_ response: BlazeCachedAPIResponse, for key: String) {
        memoryCache.store(response, for: key)
        diskCache?.store(response, for: key)
    }

    public func purgeInMemory() {
        memoryCache.purgeAll()
    }

    public func clearAll() {
        memoryCache.purgeAll()
        diskCache?.clearAll()
    }
}
