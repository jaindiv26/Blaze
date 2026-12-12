import CryptoKit
import Foundation

// MARK: - Shared HTTP Cache Evaluation (RFC 9111 Helpers)

internal enum BlazeHTTPCacheEvaluator: Sendable {
    private static let httpDateFormatters = BlazeLock<[DateFormatter]>(makeHTTPDateFormatters())

    private static func makeHTTPDateFormatters() -> [DateFormatter] {
        let patterns = [
            "EEE, dd MMM yyyy HH:mm:ss 'GMT'", // IMF-fixdate
            "EEEE, dd-MMM-yy HH:mm:ss 'GMT'",  // obsolete RFC 850
            "EEE MMM d HH:mm:ss yyyy"          // ANSI C asctime()
        ]
        return patterns.map { pattern in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = pattern
            return formatter
        }
    }

    static func parseHTTPDate(_ raw: String?) -> Date? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return httpDateFormatters.withLock { formatters in
            for formatter in formatters {
                if let date = formatter.date(from: trimmed) {
                    return date
                }
            }
            return nil
        }
    }

    static func cacheDirectives(from headers: BlazeHeaders) -> [String] {
        guard let raw = headers["Cache-Control"] else { return [] }
        return raw
            .lowercased()
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    static func numericDirective(_ name: String, from directives: [String]) -> TimeInterval? {
        let prefix = "\(name.lowercased())="
        for directive in directives where directive.hasPrefix(prefix) {
            let rawValue = String(directive.dropFirst(prefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if let seconds = TimeInterval(rawValue) {
                return max(0, seconds)
            }
        }
        return nil
    }

    static func hasVaryWildcard(in headers: BlazeHeaders) -> Bool {
        guard let vary = headers["Vary"] else { return false }
        return vary
            .split(separator: ",")
            .contains { $0.trimmingCharacters(in: .whitespacesAndNewlines) == "*" }
    }

    static func ageHeaderOffset(from headers: BlazeHeaders) -> TimeInterval {
        guard let raw = headers["Age"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              let seconds = TimeInterval(raw) else {
            return 0
        }
        return max(0, seconds)
    }

    static func shouldSkipStorage(
        headers: BlazeHeaders,
        statusCode: Int,
        allowConditionalRevalidation: Bool,
        now: Date = Date()
    ) -> Bool {
        guard statusCode == 200 || statusCode == 203 else {
            return true
        }
        if hasVaryWildcard(in: headers) {
            return true
        }
        let directives = cacheDirectives(from: headers)
        if directives.contains("no-store") {
            return true
        }
        if directives.contains("no-cache") || numericDirective("max-age", from: directives) == 0 {
            return !allowConditionalRevalidation
        }
        if directives.isEmpty,
           let pragma = headers["Pragma"]?.lowercased(),
           pragma.contains("no-cache") {
            return !allowConditionalRevalidation
        }
        if numericDirective("max-age", from: directives) == nil,
           let rawExpires = headers["Expires"] {
            guard let expiresDate = parseHTTPDate(rawExpires), expiresDate > now else {
                return !allowConditionalRevalidation
            }
        }
        return false
    }

    static func isEntryFresh(
        headers: BlazeHeaders,
        cachedAt: Date,
        clientMaxAge: TimeInterval?,
        now: Date = Date()
    ) -> Bool {
        let directives = cacheDirectives(from: headers)
        if directives.contains("no-store") || directives.contains("no-cache") {
            return false
        }
        if directives.isEmpty,
           let pragma = headers["Pragma"]?.lowercased(),
           pragma.contains("no-cache") {
            return false
        }

        let initialAge = ageHeaderOffset(from: headers)
        let elapsedSinceCache = max(0, now.timeIntervalSince(cachedAt))
        let effectiveAge = initialAge + elapsedSinceCache

        if let clientMaxAge, effectiveAge > clientMaxAge {
            return false
        }

        if let headerMaxAge = numericDirective("max-age", from: directives) {
            if headerMaxAge == 0 || effectiveAge > headerMaxAge {
                return false
            }
            return true
        }

        if let rawExpires = headers["Expires"] {
            guard let expiresDate = parseHTTPDate(rawExpires) else {
                // RFC 9111 Section 5.3: invalid Expires format must be treated as already expired.
                return false
            }
            if now >= expiresDate {
                return false
            }
        }
        return true
    }

    struct StoragePolicy: Sendable {
        let isCacheable: Bool
        let mustRevalidate: Bool
        let freshUntil: Date?
        let initialAge: TimeInterval?
    }

    static func evaluateStoragePolicy(
        headers: BlazeHeaders,
        statusCode: Int,
        allowConditionalRevalidation: Bool,
        now: Date = Date()
    ) -> StoragePolicy {
        guard statusCode == 200 || statusCode == 203 else {
            return StoragePolicy(isCacheable: false, mustRevalidate: false, freshUntil: nil, initialAge: nil)
        }
        if hasVaryWildcard(in: headers) {
            return StoragePolicy(isCacheable: false, mustRevalidate: false, freshUntil: nil, initialAge: nil)
        }
        let directives = cacheDirectives(from: headers)
        if directives.contains("no-store") {
            return StoragePolicy(isCacheable: false, mustRevalidate: false, freshUntil: nil, initialAge: nil)
        }
        let ageOffset = ageHeaderOffset(from: headers)
        let initialAge: TimeInterval? = ageOffset > 0 ? ageOffset : nil

        if directives.contains("no-cache") || numericDirective("max-age", from: directives) == 0 {
            return StoragePolicy(
                isCacheable: allowConditionalRevalidation,
                mustRevalidate: true,
                freshUntil: Date.distantPast,
                initialAge: initialAge
            )
        }
        if directives.isEmpty,
           let pragma = headers["Pragma"]?.lowercased(),
           pragma.contains("no-cache") {
            return StoragePolicy(
                isCacheable: allowConditionalRevalidation,
                mustRevalidate: true,
                freshUntil: Date.distantPast,
                initialAge: initialAge
            )
        }
        if let headerMaxAge = numericDirective("max-age", from: directives) {
            let remaining = max(0, headerMaxAge - ageOffset)
            return StoragePolicy(
                isCacheable: true,
                mustRevalidate: false,
                freshUntil: now.addingTimeInterval(remaining),
                initialAge: initialAge
            )
        }
        if let rawExpires = headers["Expires"] {
            let parsed = parseHTTPDate(rawExpires) ?? Date.distantPast
            return StoragePolicy(
                isCacheable: true,
                mustRevalidate: false,
                freshUntil: parsed,
                initialAge: initialAge
            )
        }
        return StoragePolicy(
            isCacheable: true,
            mustRevalidate: false,
            freshUntil: nil,
            initialAge: initialAge
        )
    }
}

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
        let (count, oldNodes) = lock.withLock { state -> (Int, [String: Node]) in
            let count = state.nodes.count
            let captured = state.nodes
            state.nodes = [:]
            state.headKey = nil
            state.tailKey = nil
            state.totalBytes = 0
            return (count, captured)
        }
        if !oldNodes.isEmpty {
            DispatchQueue.global(qos: .utility).async {
                _ = oldNodes
            }
        }
        return count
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
    private let jsonEncoder = JSONEncoder()
    private let jsonDecoder = JSONDecoder()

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
                Self.excludeFromBackup(dir)
                Self.cleanupOrphanedTrashDirectories(in: dir.deletingLastPathComponent(), fileManager: fm)
            }
        }
    }

    internal static func resolveCacheRoot(preferred: [URL], fallback: URL) -> URL {
        preferred.first ?? fallback
    }

    private static func excludeFromBackup(_ directory: URL) {
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    private static func cleanupOrphanedTrashDirectories(in parent: URL, fileManager: FileManager) {
        guard let items = try? fileManager.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) else {
            return
        }
        for item in items where item.lastPathComponent.hasPrefix(".trash-") {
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

    func clearAll() {
        ioQueue.sync {
            guard fileManager.fileExists(atPath: directory.path) else { return }
            let trashURL = directory
                .deletingLastPathComponent()
                .appendingPathComponent(".trash-\(UUID().uuidString)", isDirectory: true)
            do {
                try fileManager.moveItem(at: directory, to: trashURL)
                try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
                Self.excludeFromBackup(directory)
                let fm = self.fileManager
                DispatchQueue.global(qos: .utility).async {
                    try? fm.removeItem(at: trashURL)
                }
            } catch {
                guard let items = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
                    return
                }
                for item in items {
                    try? fileManager.removeItem(at: item)
                }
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

    private func performEntryRead(for key: String) -> BlazeCachedAPIResponse? {
        let dataURL = dataFileURL(for: key)
        let metaURL = metaFileURL(for: key)
        guard fileManager.fileExists(atPath: dataURL.path),
              let rawMetaData = try? Data(contentsOf: metaURL, options: .mappedIfSafe),
              let rawBodyData = try? Data(contentsOf: dataURL, options: .mappedIfSafe),
              let metaData = decryptIfNeeded(rawMetaData),
              let bodyData = decryptIfNeeded(rawBodyData),
              let meta = try? jsonDecoder.decode(Metadata.self, from: metaData) else {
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

    private func performStore(_ response: BlazeCachedAPIResponse, for key: String) {
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        Self.excludeFromBackup(directory)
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
        guard let encodedMeta = try? jsonEncoder.encode(meta),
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

    public func purgeInMemory() {
        memoryCache.purgeAll()
    }

    public func clearAll() {
        memoryCache.purgeAll()
        diskCache?.clearAll()
    }
}
