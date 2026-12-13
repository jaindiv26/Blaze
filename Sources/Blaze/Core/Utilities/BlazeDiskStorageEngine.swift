import Foundation

internal enum BlazeDiskStorageEngine {
    static let stagingPrefix = ".staging-"
    static let trashPrefix = ".trash-"

    static func makeStagingURL(
        in directory: URL,
        instanceID: String,
        fileExtension: String? = nil
    ) -> URL {
        var name = "\(stagingPrefix)\(instanceID)-\(UUID().uuidString)"
        if let fileExtension, !fileExtension.isEmpty {
            name += ".\(fileExtension)"
        }
        return directory.appendingPathComponent(name)
    }

    static func isInternalTempEntry(_ filename: String) -> Bool {
        filename.hasPrefix(stagingPrefix) || filename.hasPrefix(trashPrefix)
    }

    /// Removes orphaned `.staging-*` and `.trash-*` files safely without deleting
    /// active staging files created recently by another live client sharing the directory.
    static func cleanupOrphanedEntries(
        in directory: URL,
        ownedInstanceID: String,
        orphanMinAge: TimeInterval = 3600,
        fileManager: FileManager = .default
    ) {
        let entries = (try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey]
        )) ?? []
        let now = Date()
        let ownedPrefix = "\(stagingPrefix)\(ownedInstanceID)-"
        for entry in entries {
            let name = entry.lastPathComponent
            guard isInternalTempEntry(name) else { continue }
            if name.hasPrefix(trashPrefix) || name.hasPrefix(ownedPrefix) {
                try? fileManager.removeItem(at: entry)
                continue
            }
            let values = try? entry.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
            let timestamp = values?.contentModificationDate ?? values?.creationDate
            if let timestamp, now.timeIntervalSince(timestamp) >= orphanMinAge {
                try? fileManager.removeItem(at: entry)
            }
        }
    }
}
