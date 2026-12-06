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
            var offset = 0
            while offset < source.count {
                let end = min(offset + chunkSize, source.count)
                let slice = source.subdata(in: offset..<end)
                try filter.write(slice)
                offset = end
            }
            try filter.finalize()
        } catch {
            throw BlazeError.compressionFailed("Brotli \(operation) processing failed: \(error.localizedDescription)")
        }

        return output
    }
}
