import CryptoKit
import Foundation

// MARK: - In-Memory API Response Cache (OOM-purgeable)

internal final class BlazeResponseCache: @unchecked Sendable {
    private let maxBytes: Int
    private let lock = BlazeLock<CacheState>(CacheState())

    private struct CacheState {
        var entries: [String: BlazeCachedAPIResponse] = [:]
        var lruOrder: [String] = []
        var totalBytes: Int = 0
    }

    init(maxBytes: Int = 16 * 1024 * 1024) {
        self.maxBytes = max(0, maxBytes)
    }

    func entry(for key: String) -> BlazeCachedAPIResponse? {
        lock.withLock { state in
            guard let found = state.entries[key] else { return nil }
            state.lruOrder.removeAll { $0 == key }
            state.lruOrder.append(key)
            return found
        }
    }

    func store(_ response: BlazeCachedAPIResponse, for key: String) {
        guard maxBytes > 0, response.data.count <= maxBytes else { return }
        lock.withLock { state in
            if let existing = state.entries.removeValue(forKey: key) {
                state.totalBytes -= existing.data.count
                state.lruOrder.removeAll { $0 == key }
            }
            state.entries[key] = response
            state.lruOrder.append(key)
            state.totalBytes += response.data.count

            while state.totalBytes > maxBytes, !state.lruOrder.isEmpty {
                let evictedKey = state.lruOrder.removeFirst()
                if let evicted = state.entries.removeValue(forKey: evictedKey) {
                    state.totalBytes -= evicted.data.count
                }
            }
        }
    }

    @discardableResult
    func purgeAll() -> Int {
        lock.withLock { state in
            let count = state.entries.count
            state.entries.removeAll()
            state.lruOrder.removeAll()
            state.totalBytes = 0
            return count
        }
    }

    var currentEntryCount: Int {
        lock.value.entries.count
    }

    var currentByteCount: Int {
        lock.value.totalBytes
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
    private let directory: URL
    private let fileManager = FileManager.default
    private let ioLock = BlazeLock<Void>(())

    init(namespace: String, maxBytes: Int) {
        self.maxBytes = max(0, maxBytes)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._"))
        let cleaned = namespace.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let safeNS = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let finalNS = safeNS.isEmpty ? "default" : safeNS

        let cacheRoot = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let dir = cacheRoot
            .appendingPathComponent("BlazeAPICache", isDirectory: true)
            .appendingPathComponent(finalNS, isDirectory: true)
        self.directory = dir
        if self.maxBytes > 0 {
            try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    func entry(for key: String) -> BlazeCachedAPIResponse? {
        guard maxBytes > 0 else { return nil }
        return ioLock.withLock { _ in
            let dataURL = dataFileURL(for: key)
            let metaURL = metaFileURL(for: key)
            guard fileManager.fileExists(atPath: dataURL.path),
                  let metaData = try? Data(contentsOf: metaURL),
                  let meta = try? JSONDecoder().decode(Metadata.self, from: metaData),
                  let bodyData = try? Data(contentsOf: dataURL, options: .mappedIfSafe) else {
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
        ioLock.withLock { _ in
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
            try? response.data.write(to: dataURL, options: [.atomic])
            if let encodedMeta = try? JSONEncoder().encode(meta) {
                try? encodedMeta.write(to: metaURL, options: [.atomic])
            }
            touch(dataURL)
            pruneIfNeeded(excluding: dataURL)
        }
    }

    func clearAll() {
        ioLock.withLock { _ in
            guard let items = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
                return
            }
            for item in items {
                try? fileManager.removeItem(at: item)
            }
        }
    }

    var entryCount: Int {
        ioLock.withLock { _ in
            guard let items = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
                return 0
            }
            return items.filter { $0.pathExtension == "dat" }.count
        }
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

    private func pruneIfNeeded(excluding keepURL: URL) {
        guard let items = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        ) else {
            return
        }
        var dataFiles: [(url: URL, size: Int, modifiedAt: Date)] = []
        var totalSize = 0
        for item in items {
            let values = try? item.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = values?.fileSize ?? 0
            totalSize += size
            if item.pathExtension == "dat" {
                dataFiles.append((item, size, values?.contentModificationDate ?? .distantPast))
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

    public init(memoryLimitBytes: Int, diskLimitBytes: Int, namespace: String) {
        self.memoryCache = BlazeResponseCache(maxBytes: memoryLimitBytes)
        self.diskCache = diskLimitBytes > 0
            ? BlazeAPIDiskCache(namespace: namespace, maxBytes: diskLimitBytes)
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
