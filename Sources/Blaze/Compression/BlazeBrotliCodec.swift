import Compression
import Foundation

/// Brotli compression and decompression codec backed by Apple's native `Compression` framework.
public enum BlazeBrotliCodec: Sendable {
    private static let chunkSize = 64 * 1024
    public static let defaultMaxDecompressedSize = 64 * 1024 * 1024

    /// Compresses `data` using Brotli (`Algorithm.brotli`).
    public static func compress(_ data: Data) throws -> Data {
        if data.isEmpty { return Data() }
        return try process(data, operation: .compress, maxOutputSize: Int.max)
    }

    /// Decompresses Brotli-encoded `data` using `Algorithm.brotli` with decompression-bomb protection.
    public static func decompress(
        _ data: Data,
        maxDecompressedSize: Int = defaultMaxDecompressedSize
    ) throws -> Data {
        if data.isEmpty { return Data() }
        return try process(data, operation: .decompress, maxOutputSize: maxDecompressedSize)
    }

    /// Checks `Content-Encoding` header and decompresses when Brotli (`br`) is indicated,
    /// avoiding double-decompression when `URLSession`/`CFNetwork` has already decoded the wire body.
    public static func decompressIfNeeded(
        _ data: Data,
        contentEncoding: String?,
        wasDecodedByTransport: Bool = false,
        maxDecompressedSize: Int = defaultMaxDecompressedSize
    ) throws -> Data {
        guard !wasDecodedByTransport, let contentEncoding, !data.isEmpty else {
            return data
        }
        let tokens = contentEncoding
            .lowercased()
            .split(separator: ",")
            .map { token -> String in
                let base = token.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? token
                return base.trimmingCharacters(in: .whitespacesAndNewlines)
            }

        if tokens.contains("br") || tokens.contains("brotli") {
            return try decompress(data, maxDecompressedSize: maxDecompressedSize)
        }
        return data
    }

    private static func process(
        _ source: Data,
        operation: FilterOperation,
        maxOutputSize: Int
    ) throws -> Data {
        var output = Data()
        if operation == .compress {
            output.reserveCapacity(max(64, source.count / 2))
        } else {
            output.reserveCapacity(max(128, min(maxOutputSize, source.count * 2)))
        }

        var exceededLimit = false
        do {
            let filter = try OutputFilter(operation, using: .brotli, bufferCapacity: chunkSize) { chunk in
                guard let chunk, !exceededLimit else { return }
                if operation == .decompress, output.count + chunk.count > maxOutputSize {
                    exceededLimit = true
                    return
                }
                output.append(chunk)
            }

            try source.withUnsafeBytes { rawBuffer in
                if let baseAddress = rawBuffer.baseAddress {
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
                        if exceededLimit {
                            throw BlazeError.compressionFailed(
                                "Decompressed payload exceeded limit of \(maxOutputSize) bytes."
                            )
                        }
                        offset += count
                    }
                }
            }
            try filter.finalize()
            if exceededLimit {
                throw BlazeError.compressionFailed(
                    "Decompressed payload exceeded limit of \(maxOutputSize) bytes."
                )
            }
        } catch let blazeError as BlazeError {
            throw blazeError
        } catch {
            throw BlazeError.compressionFailed("Brotli \(operation) processing failed: \(error.localizedDescription)")
        }

        return output
    }
}

/// `BlazePayloadCompressing` implementation backed by `BlazeBrotliCodec`.
public struct BlazeBrotliCompressor: BlazePayloadCompressing, Sendable {
    public let contentEncodingToken = "br"
    public let defaultMaxDecompressedSize: Int

    public init(defaultMaxDecompressedSize: Int = BlazeBrotliCodec.defaultMaxDecompressedSize) {
        self.defaultMaxDecompressedSize = defaultMaxDecompressedSize
    }

    public func compress(_ data: Data) throws -> Data {
        try BlazeBrotliCodec.compress(data)
    }

    public func decompress(_ data: Data) throws -> Data {
        try BlazeBrotliCodec.decompress(data, maxDecompressedSize: defaultMaxDecompressedSize)
    }

    public func decompress(_ data: Data, maxDecompressedSize: Int) throws -> Data {
        try BlazeBrotliCodec.decompress(data, maxDecompressedSize: maxDecompressedSize)
    }

    public func decompressIfNeeded(
        _ data: Data,
        contentEncoding: String?,
        wasDecodedByTransport: Bool
    ) throws -> Data {
        try BlazeBrotliCodec.decompressIfNeeded(
            data,
            contentEncoding: contentEncoding,
            wasDecodedByTransport: wasDecodedByTransport,
            maxDecompressedSize: defaultMaxDecompressedSize
        )
    }

    public func decompressIfNeeded(
        _ data: Data,
        contentEncoding: String?,
        wasDecodedByTransport: Bool,
        maxDecompressedSize: Int
    ) throws -> Data {
        try BlazeBrotliCodec.decompressIfNeeded(
            data,
            contentEncoding: contentEncoding,
            wasDecodedByTransport: wasDecodedByTransport,
            maxDecompressedSize: maxDecompressedSize
        )
    }
}
