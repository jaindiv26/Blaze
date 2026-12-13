import CryptoKit
import Foundation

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

    public func diskEntryCountAsync() async -> Int {
        await diskCache?.entryCountAsync() ?? 0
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

    public func entryAsync(for key: String) async -> BlazeCachedAPIResponse? {
        if let inMemory = memoryCache.entry(for: key) {
            return inMemory
        }
        if let onDisk = await diskCache?.entryAsync(for: key) {
            memoryCache.store(onDisk, for: key)
            return onDisk
        }
        return nil
    }

    public func store(_ response: BlazeCachedAPIResponse, for key: String) {
        memoryCache.store(response, for: key)
        diskCache?.store(response, for: key)
    }

    public func storeAsync(_ response: BlazeCachedAPIResponse, for key: String) async {
        memoryCache.store(response, for: key)
        await diskCache?.storeAsync(response, for: key)
    }

    public func remove(for key: String) {
        memoryCache.remove(for: key)
        diskCache?.remove(for: key)
    }

    public func removeAsync(for key: String) async {
        memoryCache.remove(for: key)
        await diskCache?.removeAsync(for: key)
    }

    public func purgeInMemory() {
        memoryCache.purgeAll()
    }

    public func clearAll() {
        memoryCache.purgeAll()
        diskCache?.clearAll()
    }

    public func clearAllAsync() async {
        memoryCache.purgeAll()
        await diskCache?.clearAllAsync()
    }
}
