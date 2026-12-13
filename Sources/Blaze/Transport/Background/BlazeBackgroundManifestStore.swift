import Foundation

/// Persisted disk manifest and staging storage helper for `BlazeBackgroundTransferManager`.
internal final class BlazeBackgroundManifestStore: @unchecked Sendable {
    let storageDirectory: URL
    let manifestURL: URL
    let stagingDirectory: URL

    private let ioQueue = DispatchQueue(label: "com.blaze.background.manifest", qos: .utility)
    private let jsonEncoder: JSONEncoder

    init(storageDirectory: URL) {
        self.storageDirectory = storageDirectory
        self.manifestURL = storageDirectory.appendingPathComponent("manifest.json")
        self.stagingDirectory = storageDirectory.appendingPathComponent("Staging", isDirectory: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        self.jsonEncoder = encoder
    }

    static func resolveStorageDirectory(
        configuration: BlazeBackgroundTransferConfiguration,
        fileManager: FileManager = .default
    ) -> URL {
        if let override = configuration.storageDirectoryOverride {
            return override
        }
        let root = BlazeFileOperations.resolveDomainRootDirectory(
            sharedContainerIdentifier: configuration.sharedContainerIdentifier,
            preferredDirectory: .applicationSupportDirectory,
            fallbackDirectory: .cachesDirectory,
            fileManager: fileManager
        )
        return root
            .appendingPathComponent("BlazeBackgroundTransfers", isDirectory: true)
            .appendingPathComponent(
                BlazeFileOperations.sanitizeNamespace(configuration.sessionIdentifier),
                isDirectory: true
            )
    }

    static func prepareStorageAndLoadManifest(
        at resolvedDir: URL,
        fileManager: FileManager = .default
    ) -> [BlazeBackgroundTransferRecord] {
        let stagingDir = resolvedDir.appendingPathComponent("Staging", isDirectory: true)
        try? BlazeFileOperations.ensureDirectory(resolvedDir, excludingFromBackup: true, fileManager: fileManager)
        try? BlazeFileOperations.ensureDirectory(stagingDir, excludingFromBackup: true, fileManager: fileManager)
        let manifestURL = resolvedDir.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifestURL),
              let records = try? JSONDecoder().decode([BlazeBackgroundTransferRecord].self, from: data) else {
            return []
        }
        return records
    }

    func prepareAndLoadAsync() async -> [BlazeBackgroundTransferRecord] {
        let dir = storageDirectory
        return await withCheckedContinuation { continuation in
            ioQueue.async {
                let loaded = Self.prepareStorageAndLoadManifest(at: dir, fileManager: .default)
                continuation.resume(returning: loaded)
            }
        }
    }

    /// Serializes manifest disk write asynchronously on `ioQueue` without blocking the caller or `delegateQueue`.
    func enqueuePersist(_ snapshot: [BlazeBackgroundTransferRecord]) {
        let encoder = jsonEncoder
        let dir = storageDirectory
        let targetURL = manifestURL
        ioQueue.async {
            Self.writeManifestSnapshot(snapshot, encoder: encoder, directory: dir, targetURL: targetURL)
        }
    }

    func persistAsync(_ snapshot: [BlazeBackgroundTransferRecord]) async {
        let encoder = jsonEncoder
        let dir = storageDirectory
        let targetURL = manifestURL
        await withCheckedContinuation { continuation in
            ioQueue.async {
                Self.writeManifestSnapshot(snapshot, encoder: encoder, directory: dir, targetURL: targetURL)
                continuation.resume()
            }
        }
    }

    func stageUploadFileIfNeeded(
        sourceFileURL: URL,
        copyToStaging: Bool,
        requestID: UUID,
        fileManager: FileManager = .default
    ) throws -> (uploadURL: URL, ownedStagingURL: URL?, ownedStagingName: String?) {
        guard fileManager.fileExists(atPath: sourceFileURL.path) else {
            throw BlazeError.encodingFailed("Upload source file does not exist: \(sourceFileURL.lastPathComponent)")
        }
        guard copyToStaging else {
            return (sourceFileURL, nil, nil)
        }
        try BlazeFileOperations.ensureDirectory(stagingDirectory, excludingFromBackup: true, fileManager: fileManager)
        let ext = sourceFileURL.pathExtension
        let name = ext.isEmpty ? requestID.uuidString : "\(requestID.uuidString).\(ext)"
        let staged = stagingDirectory.appendingPathComponent(name)
        if fileManager.fileExists(atPath: staged.path) {
            try? fileManager.removeItem(at: staged)
        }
        try fileManager.copyItem(at: sourceFileURL, to: staged)
        return (staged, staged, name)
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
}
