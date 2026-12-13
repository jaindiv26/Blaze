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

    static func captureVaryHeaders(
        responseHeaders: BlazeHeaders,
        requestHeaders: BlazeHeaders
    ) -> [String: String]? {
        guard let vary = responseHeaders["Vary"], !vary.isEmpty else { return nil }
        var captured: [String: String] = [:]
        for token in vary.split(separator: ",") {
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "*" else { continue }
            let normalizedName = trimmed.lowercased()
            captured[normalizedName] = requestHeaders[normalizedName] ?? ""
        }
        return captured.isEmpty ? nil : captured
    }

    static func matchesVaryHeaders(
        _ varyHeaders: [String: String]?,
        incomingHeaders: BlazeHeaders
    ) -> Bool {
        guard let varyHeaders, !varyHeaders.isEmpty else { return true }
        for (headerName, expectedValue) in varyHeaders {
            if (incomingHeaders[headerName] ?? "") != expectedValue {
                return false
            }
        }
        return true
    }

    static func ageHeaderOffset(from headers: BlazeHeaders) -> TimeInterval {
        guard let raw = headers["Age"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              let seconds = TimeInterval(raw) else {
            return 0
        }
        return max(0, seconds)
    }

    static func isCacheableStatusCode(_ statusCode: Int, directives: [String], hasValidExpires: Bool) -> Bool {
        if statusCode == 200 || statusCode == 203 {
            return true
        }
        if statusCode == 204 || statusCode == 300 || statusCode == 301 || statusCode == 404 || statusCode == 410 {
            return numericDirective("max-age", from: directives) != nil || hasValidExpires
        }
        return false
    }

    static func shouldSkipStorage(
        headers: BlazeHeaders,
        statusCode: Int,
        allowConditionalRevalidation: Bool,
        now: Date = Date()
    ) -> Bool {
        if hasVaryWildcard(in: headers) {
            return true
        }
        let directives = cacheDirectives(from: headers)
        let expiresDate = parseHTTPDate(headers["Expires"])
        guard isCacheableStatusCode(statusCode, directives: directives, hasValidExpires: expiresDate != nil) else {
            return true
        }
        if directives.contains("no-store") {
            return true
        }
        if directives.contains("no-cache") {
            return !allowConditionalRevalidation
        }
        if numericDirective("max-age", from: directives) == 0 {
            let swrWindow = numericDirective("stale-while-revalidate", from: directives) ?? 0
            let allowsSWR = swrWindow > 0 && !directives.contains("must-revalidate")
            if !allowsSWR {
                return !allowConditionalRevalidation
            }
        }
        if directives.isEmpty,
           let pragma = headers["Pragma"]?.lowercased(),
           pragma.contains("no-cache") {
            return !allowConditionalRevalidation
        }
        if numericDirective("max-age", from: directives) == nil,
           headers["Expires"] != nil {
            guard let expiresDate, expiresDate > now else {
                return !allowConditionalRevalidation
            }
        }
        return false
    }

    static func isWithinStaleWhileRevalidateWindow(
        headers: BlazeHeaders,
        cachedAt: Date,
        clientMaxAge: TimeInterval?,
        now: Date = Date()
    ) -> Bool {
        let directives = cacheDirectives(from: headers)
        if directives.contains("no-store") || directives.contains("no-cache") || directives.contains("must-revalidate") {
            return false
        }
        guard let swrWindow = numericDirective("stale-while-revalidate", from: directives), swrWindow > 0 else {
            return false
        }
        let initialAge = ageHeaderOffset(from: headers)
        let elapsedSinceCache = max(0, now.timeIntervalSince(cachedAt))
        let effectiveAge = initialAge + elapsedSinceCache
        if let clientMaxAge, effectiveAge > clientMaxAge + swrWindow {
            return false
        }
        if let headerMaxAge = numericDirective("max-age", from: directives) {
            return effectiveAge <= headerMaxAge + swrWindow
        }
        if let expiresDate = parseHTTPDate(headers["Expires"]) {
            return now < expiresDate.addingTimeInterval(swrWindow)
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
            return true
        }
        if directives.contains("must-revalidate") {
            return false
        }
        return true
    }

    struct StoragePolicy: Sendable {
        let isCacheable: Bool
        let mustRevalidate: Bool
        let freshUntil: Date?
        let initialAge: TimeInterval?
        let staleWhileRevalidate: TimeInterval?
        let staleIfError: TimeInterval?
    }

    static func evaluateStoragePolicy(
        headers: BlazeHeaders,
        statusCode: Int,
        allowConditionalRevalidation: Bool,
        now: Date = Date()
    ) -> StoragePolicy {
        if hasVaryWildcard(in: headers) {
            return StoragePolicy(isCacheable: false, mustRevalidate: false, freshUntil: nil, initialAge: nil, staleWhileRevalidate: nil, staleIfError: nil)
        }
        let directives = cacheDirectives(from: headers)
        let parsedExpires = parseHTTPDate(headers["Expires"])
        guard isCacheableStatusCode(statusCode, directives: directives, hasValidExpires: parsedExpires != nil) else {
            return StoragePolicy(isCacheable: false, mustRevalidate: false, freshUntil: nil, initialAge: nil, staleWhileRevalidate: nil, staleIfError: nil)
        }
        if directives.contains("no-store") {
            return StoragePolicy(isCacheable: false, mustRevalidate: false, freshUntil: nil, initialAge: nil, staleWhileRevalidate: nil, staleIfError: nil)
        }
        let ageOffset = ageHeaderOffset(from: headers)
        let initialAge: TimeInterval? = ageOffset > 0 ? ageOffset : nil
        let swr = numericDirective("stale-while-revalidate", from: directives)
        let sie = numericDirective("stale-if-error", from: directives)

        if directives.contains("no-cache") || numericDirective("max-age", from: directives) == 0 {
            return StoragePolicy(
                isCacheable: allowConditionalRevalidation,
                mustRevalidate: true,
                freshUntil: Date.distantPast,
                initialAge: initialAge,
                staleWhileRevalidate: swr,
                staleIfError: sie
            )
        }
        if directives.isEmpty,
           let pragma = headers["Pragma"]?.lowercased(),
           pragma.contains("no-cache") {
            return StoragePolicy(
                isCacheable: allowConditionalRevalidation,
                mustRevalidate: true,
                freshUntil: Date.distantPast,
                initialAge: initialAge,
                staleWhileRevalidate: swr,
                staleIfError: sie
            )
        }
        let hasMustRevalidate = directives.contains("must-revalidate")
        if let headerMaxAge = numericDirective("max-age", from: directives) {
            let remaining = max(0, headerMaxAge - ageOffset)
            return StoragePolicy(
                isCacheable: true,
                mustRevalidate: hasMustRevalidate,
                freshUntil: now.addingTimeInterval(remaining),
                initialAge: initialAge,
                staleWhileRevalidate: swr,
                staleIfError: sie
            )
        }
        if let rawExpires = headers["Expires"] {
            let parsed = parseHTTPDate(rawExpires) ?? Date.distantPast
            return StoragePolicy(
                isCacheable: true,
                mustRevalidate: hasMustRevalidate,
                freshUntil: parsed,
                initialAge: initialAge,
                staleWhileRevalidate: swr,
                staleIfError: sie
            )
        }
        return StoragePolicy(
            isCacheable: true,
            mustRevalidate: hasMustRevalidate,
            freshUntil: nil,
            initialAge: initialAge,
            staleWhileRevalidate: swr,
            staleIfError: sie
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

    func remove(for key: String) {
        lock.withLock { state in
            if let removed = removeNode(key, in: &state) {
                state.totalBytes -= removed.data.count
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
            let expectedGeneration = indexLock.value.generation
            ioQueue.async {
                let fm = FileManager.default
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                Self.excludeFromBackup(dir)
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
            let attrs = BlazeRuntimeSupport.diskEntryAttributes(for: item)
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
        let trashURL = directory
            .deletingLastPathComponent()
            .appendingPathComponent(".trash-\(UUID().uuidString)", isDirectory: true)
        do {
            try fileManager.moveItem(at: directory, to: trashURL)
            try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            Self.excludeFromBackup(directory)
            DispatchQueue.global(qos: .utility).async {
                try? FileManager.default.removeItem(at: trashURL)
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

    var entryCount: Int {
        guard maxBytes > 0 else { return 0 }
        guard fileManager.fileExists(atPath: directory.path) else {
            indexLock.withLock { state in
                state.entries.removeAll()
                state.totalBytes = 0
                state.isPopulated = true
            }
            return 0
        }
        let snapshot = indexLock.value
        if snapshot.isPopulated {
            return snapshot.entries.count
        }
        return ioQueue.sync {
            let gen = indexLock.value.generation
            if !indexLock.value.isPopulated {
                populateIndexFromDisk(expectedGeneration: gen)
            }
            return indexLock.value.entries.count
        }
    }

    func entryCountAsync() async -> Int {
        guard maxBytes > 0 else { return 0 }
        guard fileManager.fileExists(atPath: directory.path) else {
            indexLock.withLock { state in
                state.entries.removeAll()
                state.totalBytes = 0
                state.isPopulated = true
            }
            return 0
        }
        let snapshot = indexLock.value
        if snapshot.isPopulated {
            return snapshot.entries.count
        }
        return await withCheckedContinuation { continuation in
            ioQueue.async {
                let gen = self.indexLock.value.generation
                if !self.indexLock.value.isPopulated {
                    self.populateIndexFromDisk(expectedGeneration: gen)
                }
                continuation.resume(returning: self.indexLock.value.entries.count)
            }
        }
    }

    private func performRemove(forStem stem: String) {
        let dataURL = directory.appendingPathComponent("\(stem).dat")
        let metaURL = directory.appendingPathComponent("\(stem).meta")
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
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return
        }
        Self.excludeFromBackup(directory)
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

    private func dataFileURL(for key: String) -> URL {
        dataFileURL(forStem: Self.keyDigest(for: key))
    }

    private func metaFileURL(for key: String) -> URL {
        metaFileURL(forStem: Self.keyDigest(for: key))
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
            let attrs = BlazeRuntimeSupport.diskEntryAttributes(for: item)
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
