import Foundation

/// Shared runtime helpers DRY-consolidated across `BlazeClient`, `BlazeCDNClient`, and `BlazeResilientExecutor`.
internal enum BlazeRuntimeSupport {
    private static let hexAlphabet: [UInt8] = Array("0123456789abcdef".utf8)
    private static let ioQueue = DispatchQueue(
        label: "com.blaze.runtime.io",
        qos: .utility,
        attributes: .concurrent
    )
    private static let cpuQueue = DispatchQueue(
        label: "com.blaze.runtime.cpu",
        qos: .userInitiated,
        attributes: .concurrent
    )

    static func targetEndpoint(for request: URLRequest?, fallbackBaseURL: URL) -> (url: URL, host: String, path: String) {
        let url = request?.url ?? fallbackBaseURL
        return (url, url.host ?? "", url.path)
    }

    static func unwrapData(_ data: Data?) -> Data {
        data ?? Data()
    }

    static func diskEntrySize(for url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
    }

    static func diskEntryAttributes(for url: URL) -> (size: Int, modifiedAt: Date) {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return (values?.fileSize ?? 0, values?.contentModificationDate ?? .distantPast)
    }

    static func sha256Hex(_ digestBytes: some Sequence<UInt8>) -> String {
        var utf8: [UInt8] = []
        utf8.reserveCapacity(64)
        for byte in digestBytes {
            utf8.append(hexAlphabet[Int(byte >> 4)])
            utf8.append(hexAlphabet[Int(byte & 0x0F)])
        }
        return String(decoding: utf8, as: UTF8.self)
    }

    /// Offloads blocking file I/O off Swift Concurrency's cooperative thread pool.
    static func offloadIO<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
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

    /// Offloads CPU-intensive JSON parsing, compression, or cryptographic work off Swift Concurrency's
    /// cooperative thread pool without competing with slow disk/network I/O queues.
    static func offloadCPU<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            cpuQueue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Re-resolves a persisted sandbox `file://` URL across iOS container UUID rotations when possible.
    static func reresolvedContainerFileURL(_ url: URL, fileManager: FileManager = .default) -> URL {
        guard url.isFileURL else { return url }
        let path = url.path
        let candidates: [(FileManager.SearchPathDirectory, URL?)] = [
            (.documentDirectory, fileManager.urls(for: .documentDirectory, in: .userDomainMask).first),
            (.applicationSupportDirectory, fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first),
            (.cachesDirectory, fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first)
        ]
        for (dir, currentRoot) in candidates {
            guard let currentRoot else { continue }
            let marker: String
            switch dir {
            case .documentDirectory: marker = "/Documents/"
            case .applicationSupportDirectory: marker = "/Library/Application Support/"
            case .cachesDirectory: marker = "/Library/Caches/"
            default: continue
            }
            if let range = path.range(of: marker) {
                let relative = String(path[range.upperBound...])
                return currentRoot.appendingPathComponent(relative)
            }
        }
        if let range = path.range(of: "/tmp/") {
            let relative = String(path[range.upperBound...])
            return fileManager.temporaryDirectory.appendingPathComponent(relative)
        }
        return url
    }

    static func resolvesHTTP3Capable(
        enableHTTP3: Bool,
        disableHTTP3OnSimulator: Bool,
        protocolClasses: [AnyClass]?
    ) -> Bool {
        #if targetEnvironment(simulator)
        let hasCustomProtocols = protocolClasses.map { !$0.isEmpty } ?? false
        return enableHTTP3 && (!disableHTTP3OnSimulator || hasCustomProtocols)
        #else
        return enableHTTP3
        #endif
    }
}
