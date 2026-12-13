import Foundation

internal enum BlazeFileOperations {
    static func sanitizeNamespace(_ raw: String, fallback: String = "default") -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let sanitized = String(cleaned)
        return sanitized.isEmpty ? fallback : sanitized
    }

    static func excludeDirectoryFromBackup(_ directory: URL) {
        var mutable = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutable.setResourceValues(values)
    }

    static func ensureDirectory(
        _ directory: URL,
        excludingFromBackup: Bool = false,
        fileManager: FileManager = .default
    ) throws {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        if excludingFromBackup {
            excludeDirectoryFromBackup(directory)
        }
    }

    static func moveReplacingItem(
        from sourceURL: URL,
        to destinationURL: URL,
        createParentDirectory: Bool = false,
        fileManager: FileManager = .default
    ) throws {
        if createParentDirectory {
            let parent = destinationURL.deletingLastPathComponent()
            if !fileManager.fileExists(atPath: parent.path) {
                try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
            }
        }
        if fileManager.fileExists(atPath: destinationURL.path) {
            _ = try fileManager.replaceItemAt(destinationURL, withItemAt: sourceURL)
        } else {
            try fileManager.moveItem(at: sourceURL, to: destinationURL)
        }
    }

    static func trashDirectoryReplacingWithEmpty(
        _ directory: URL,
        excludingFromBackup: Bool = true,
        fileManager: FileManager = .default,
        cleanupQueue: DispatchQueue = DispatchQueue.global(qos: .utility)
    ) {
        let trashURL = directory.deletingLastPathComponent()
            .appendingPathComponent(".trash-\(UUID().uuidString)", isDirectory: true)
        if fileManager.fileExists(atPath: directory.path) {
            if (try? fileManager.moveItem(at: directory, to: trashURL)) == nil {
                let entries = (try? fileManager.contentsOfDirectory(
                    at: directory,
                    includingPropertiesForKeys: nil
                )) ?? []
                for entry in entries {
                    try? fileManager.removeItem(at: entry)
                }
            }
        }
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        if excludingFromBackup {
            excludeDirectoryFromBackup(directory)
        }
        cleanupQueue.async {
            let backgroundFM = FileManager.default
            if backgroundFM.fileExists(atPath: trashURL.path) {
                try? backgroundFM.removeItem(at: trashURL)
            }
        }
    }

    static func diskEntryAttributes(for url: URL) -> (size: Int, modifiedAt: Date) {
        let resourceValues = try? url.resourceValues(
            forKeys: [.fileSizeKey, .contentModificationDateKey]
        )
        return (
            size: resourceValues?.fileSize ?? 0,
            modifiedAt: resourceValues?.contentModificationDate ?? .distantPast
        )
    }

    static func resolveDomainRootDirectory(
        sharedContainerIdentifier: String?,
        preferredDirectory: FileManager.SearchPathDirectory,
        fallbackDirectory: FileManager.SearchPathDirectory = .cachesDirectory,
        fileManager: FileManager = .default
    ) -> URL {
        if let sharedContainer = sharedContainerIdentifier,
           !sharedContainer.isEmpty,
           let groupURL = fileManager.containerURL(forSecurityApplicationGroupIdentifier: sharedContainer) {
            return groupURL
        }
        return fileManager.urls(for: preferredDirectory, in: .userDomainMask).first
            ?? fileManager.urls(for: fallbackDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
    }
}
