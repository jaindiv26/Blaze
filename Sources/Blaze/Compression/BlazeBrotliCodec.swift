import Compression
import Foundation

/// Brotli compression and decompression codec backed by Apple's native `Compression` framework.
public enum BlazeBrotliCodec: Sendable {
    private static let chunkSize = 64 * 1024

    /// Compresses `data` using Brotli (`Algorithm.brotli`).
    public static func compress(_ data: Data) throws -> Data {
        if data.isEmpty { return Data() }
        return try process(data, operation: .compress)
    }

    /// Decompresses Brotli-encoded `data` using `Algorithm.brotli`.
    public static func decompress(_ data: Data) throws -> Data {
        if data.isEmpty { return Data() }
        return try process(data, operation: .decompress)
    }

    /// Checks `Content-Encoding` header and decompresses when Brotli (`br`) is indicated,
    /// avoiding double-decompression when `URLSession`/`CFNetwork` has already decoded the wire body.
    public static func decompressIfNeeded(
        _ data: Data,
        contentEncoding: String?,
        wasDecodedByTransport: Bool = false
    ) throws -> Data {
        guard !wasDecodedByTransport, let contentEncoding, !data.isEmpty else {
            return data
        }
        let tokens = contentEncoding
            .lowercased()
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

        if tokens.contains("br") || tokens.contains("brotli") {
            return try decompress(data)
        }
        return data
    }

    private static func process(_ source: Data, operation: FilterOperation) throws -> Data {
        var output = Data()
        switch operation {
        case .compress:
            output.reserveCapacity(max(64, source.count / 2))
        case .decompress:
            output.reserveCapacity(max(128, source.count * 2))
        @unknown default:
            break
        }

        let filter: OutputFilter
        do {
            filter = try OutputFilter(operation, using: .brotli, bufferCapacity: chunkSize) { chunk in
                if let chunk {
                    output.append(chunk)
                }
            }
        } catch {
            throw BlazeError.compressionFailed("Failed to initialize Brotli \(operation) filter: \(error.localizedDescription)")
        }

        do {
            try source.withUnsafeBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return }
                let totalCount = rawBuffer.count
                var offset = 0
                while offset < totalCount {
                    let count = min(chunkSize, totalCount - offset)
                    let zeroCopySlice = Data(
                        bytesNoCopy: UnsafeMutableRawPointer(mutating: baseAddress.advanced(by: offset)),
                        count: count,
                        deallocator: .none
                    )
                    try filter.write(zeroCopySlice)
                    offset += count
                }
            }
            try filter.finalize()
        } catch {
            throw BlazeError.compressionFailed("Brotli \(operation) processing failed: \(error.localizedDescription)")
        }

        return output
    }
}

/// `BlazePayloadCompressing` implementation backed by `BlazeBrotliCodec`.
public struct BlazeBrotliCompressor: BlazePayloadCompressing, Sendable {
    public let contentEncodingToken = "br"

    public init() {}

    public func compress(_ data: Data) throws -> Data {
        try BlazeBrotliCodec.compress(data)
    }

    public func decompress(_ data: Data) throws -> Data {
        try BlazeBrotliCodec.decompress(data)
    }

    public func decompressIfNeeded(
        _ data: Data,
        contentEncoding: String?,
        wasDecodedByTransport: Bool
    ) throws -> Data {
        try BlazeBrotliCodec.decompressIfNeeded(
            data,
            contentEncoding: contentEncoding,
            wasDecodedByTransport: wasDecodedByTransport
        )
    }
}
