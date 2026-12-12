import Compression
import Foundation

/// Supported wire content encodings for streaming and buffered decompression.
public enum BlazeCompressionAlgorithm: Sendable {
    case brotli
    case gzip
    case deflate
}

/// Incremental streaming decompressor backed by Apple's native `Compression` framework.
/// Enforces `maxDecompressedSize` dynamically across incoming wire chunks.
public final class BlazeStreamingDecompressor {
    private let algorithm: BlazeCompressionAlgorithm
    private let maxDecompressedSize: Int
    private var output = Data()
    private var exceededLimit = false
    private var filter: OutputFilter?
    private var gzipHeaderState = GzipHeaderParser()

    public init(
        algorithm: BlazeCompressionAlgorithm,
        maxDecompressedSize: Int = BlazeBrotliCodec.defaultMaxDecompressedSize
    ) throws {
        self.algorithm = algorithm
        self.maxDecompressedSize = maxDecompressedSize
        let compressionAlgo: Algorithm = (algorithm == .brotli) ? .brotli : .zlib
        let limit = maxDecompressedSize
        self.filter = try OutputFilter(.decompress, using: compressionAlgo, bufferCapacity: 64 * 1024) { [weak self] chunk in
            guard let self, let chunk, !self.exceededLimit else { return }
            if self.output.count + chunk.count > limit {
                self.exceededLimit = true
                return
            }
            self.output.append(chunk)
        }
    }

    public func feed(_ chunk: Data) throws -> Data {
        guard !chunk.isEmpty, let filter else { return Data() }
        var payloadToFeed = chunk
        if algorithm == .gzip {
            payloadToFeed = try gzipHeaderState.consume(chunk)
        } else if algorithm == .deflate {
            payloadToFeed = gzipHeaderState.stripZlibHeaderIfNeeded(chunk)
        }
        guard !payloadToFeed.isEmpty else { return Data() }
        do {
            try filter.write(payloadToFeed)
        } catch {
            throw BlazeError.compressionFailed("Streaming \(algorithm) decompression failed: \(error.localizedDescription)")
        }
        if exceededLimit {
            throw BlazeError.compressionFailed("Decompressed payload exceeded limit of \(maxDecompressedSize) bytes.")
        }
        defer { output.removeAll(keepingCapacity: true) }
        return output
    }

    public func finalize() throws -> Data {
        guard let filter else { return Data() }
        do {
            try filter.finalize()
        } catch {
            if algorithm == .gzip && !gzipHeaderState.footerTrimmed {
                // Trailer bytes (8-byte CRC32 + ISIZE) fed into zlib may cause end-of-stream notice; ignore only if header finished.
            } else {
                throw BlazeError.compressionFailed("Streaming \(algorithm) finalize failed: \(error.localizedDescription)")
            }
        }
        if exceededLimit {
            throw BlazeError.compressionFailed("Decompressed payload exceeded limit of \(maxDecompressedSize) bytes.")
        }
        defer { output.removeAll(keepingCapacity: false) }
        return output
    }

    private struct GzipHeaderParser {
        enum Phase { case magicAndFixed, fextraLen1, fextraLen2, fextraBody(Int), fname, fcomment, fcrc1, fcrc2, body }
        var phase: Phase = .magicAndFixed
        var headerBytes: [UInt8] = []
        var flags: UInt8 = 0
        var checkedZlibHeader = false
        var footerTrimmed = false
        var trailingBuffer = Data()

        mutating func stripZlibHeaderIfNeeded(_ chunk: Data) -> Data {
            guard !checkedZlibHeader, chunk.count >= 2 else { return chunk }
            checkedZlibHeader = true
            let cmf = chunk[chunk.startIndex]
            let flg = chunk[chunk.startIndex + 1]
            if (cmf & 0x0F) == 8 && (Int(cmf) * 256 + Int(flg)) % 31 == 0 {
                let headerLen = (flg & 0x20) != 0 ? 6 : 2
                if chunk.count > headerLen {
                    return chunk.dropFirst(headerLen)
                }
            }
            return chunk
        }

        mutating func consume(_ chunk: Data) throws -> Data {
            var bodyBytes = Data()
            for byte in chunk {
                switch phase {
                case .magicAndFixed:
                    headerBytes.append(byte)
                    if headerBytes.count == 10 {
                        guard headerBytes[0] == 0x1F, headerBytes[1] == 0x8B, headerBytes[2] == 0x08 else {
                            throw BlazeError.compressionFailed("Invalid gzip header magic bytes.")
                        }
                        flags = headerBytes[3]
                        advanceNextFlagPhase(after: .magicAndFixed)
                    }
                case .fextraLen1:
                    headerBytes.append(byte)
                    phase = .fextraLen2
                case .fextraLen2:
                    let lo = Int(headerBytes.last ?? 0)
                    let len = lo | (Int(byte) << 8)
                    if len > 0 {
                        phase = .fextraBody(len)
                    } else {
                        advanceNextFlagPhase(after: .fextraLen2)
                    }
                case .fextraBody(let remaining):
                    if remaining - 1 > 0 {
                        phase = .fextraBody(remaining - 1)
                    } else {
                        advanceNextFlagPhase(after: .fextraBody(0))
                    }
                case .fname:
                    if byte == 0 { advanceNextFlagPhase(after: .fname) }
                case .fcomment:
                    if byte == 0 { advanceNextFlagPhase(after: .fcomment) }
                case .fcrc1:
                    phase = .fcrc2
                case .fcrc2:
                    phase = .body
                case .body:
                    trailingBuffer.append(byte)
                    if trailingBuffer.count > 8 {
                        let readyCount = trailingBuffer.count - 8
                        bodyBytes.append(trailingBuffer.prefix(readyCount))
                        trailingBuffer.removeFirst(readyCount)
                        footerTrimmed = true
                    }
                }
            }
            return bodyBytes
        }

        private mutating func advanceNextFlagPhase(after current: Phase) {
            switch current {
            case .magicAndFixed:
                if (flags & 0x04) != 0 { phase = .fextraLen1; return }
                fallthrough
            case .fextraLen2, .fextraBody:
                if (flags & 0x08) != 0 { phase = .fname; return }
                fallthrough
            case .fname:
                if (flags & 0x10) != 0 { phase = .fcomment; return }
                fallthrough
            case .fcomment:
                if (flags & 0x02) != 0 { phase = .fcrc1; return }
                fallthrough
            default:
                phase = .body
            }
        }
    }
}

/// Brotli, gzip, and deflate compression/decompression codec backed by Apple's native `Compression` framework.
public enum BlazeBrotliCodec: Sendable {
    private static let chunkSize = 64 * 1024
    public static let defaultMaxDecompressedSize = 64 * 1024 * 1024

    /// Compresses `data` using Brotli (`Algorithm.brotli`).
    public static func compress(_ data: Data) throws -> Data {
        if data.isEmpty { return Data() }
        return try process(data, algorithm: .brotli, operation: .compress, maxOutputSize: Int.max)
    }

    /// Streams file compression in 64 KB chunks from `sourceURL` to `destinationURL` without loading the file into RAM.
    public static func compressFile(
        at sourceURL: URL,
        to destinationURL: URL,
        chunkSize: Int = 64 * 1024
    ) throws {
        guard FileManager.default.createFile(atPath: destinationURL.path, contents: nil) else {
            throw BlazeError.compressionFailed("Unable to create compressed output file at '\(destinationURL.lastPathComponent)'.")
        }
        let sourceHandle: FileHandle
        let destHandle: FileHandle
        do {
            sourceHandle = try FileHandle(forReadingFrom: sourceURL)
        } catch {
            try? FileManager.default.removeItem(at: destinationURL)
            throw BlazeError.compressionFailed("Unable to open upload file '\(sourceURL.lastPathComponent)': \(error.localizedDescription)")
        }
        do {
            destHandle = try FileHandle(forWritingTo: destinationURL)
        } catch {
            try? sourceHandle.close()
            try? FileManager.default.removeItem(at: destinationURL)
            throw BlazeError.compressionFailed("Unable to open compressed destination file: \(error.localizedDescription)")
        }

        var succeeded = false
        var writeError: Error?
        defer {
            try? sourceHandle.close()
            try? destHandle.close()
            if !succeeded {
                try? FileManager.default.removeItem(at: destinationURL)
            }
        }

        do {
            let filter = try OutputFilter(.compress, using: .brotli, bufferCapacity: chunkSize) { chunk in
                guard let chunk, !chunk.isEmpty, writeError == nil else { return }
                do {
                    try destHandle.write(contentsOf: chunk)
                } catch {
                    writeError = error
                }
            }
            while true {
                try Task.checkCancellation()
                let chunk = try sourceHandle.read(upToCount: chunkSize) ?? Data()
                if chunk.isEmpty { break }
                try filter.write(chunk)
                if let writeError { throw writeError }
            }
            try filter.finalize()
            if let writeError { throw writeError }
            succeeded = true
        } catch is CancellationError {
            throw BlazeError.cancelled
        } catch let blazeError as BlazeError {
            throw blazeError
        } catch {
            throw BlazeError.compressionFailed("Brotli file compression failed: \(error.localizedDescription)")
        }
    }

    /// Decompresses Brotli-encoded `data` using `Algorithm.brotli` with decompression-bomb protection.
    public static func decompress(
        _ data: Data,
        maxDecompressedSize: Int = defaultMaxDecompressedSize
    ) throws -> Data {
        if data.isEmpty { return Data() }
        return try process(data, algorithm: .brotli, operation: .decompress, maxOutputSize: maxDecompressedSize)
    }

    /// Decompresses RFC 1952 `gzip` data using Apple's native `Algorithm.zlib` (raw DEFLATE).
    public static func decompressGzip(
        _ data: Data,
        maxDecompressedSize: Int = defaultMaxDecompressedSize
    ) throws -> Data {
        if data.isEmpty { return Data() }
        let rawDeflate = try stripGzipEnvelope(data)
        if rawDeflate.isEmpty { return Data() }
        return try process(rawDeflate, algorithm: .zlib, operation: .decompress, maxOutputSize: maxDecompressedSize)
    }

    /// Decompresses RFC 1950 zlib-wrapped or RFC 1951 raw `deflate` data using Apple's native `Algorithm.zlib`.
    public static func decompressDeflate(
        _ data: Data,
        maxDecompressedSize: Int = defaultMaxDecompressedSize
    ) throws -> Data {
        if data.isEmpty { return Data() }
        // Try raw deflate directly if no valid 2-byte zlib header, otherwise strip zlib 2-byte header (+ 4-byte FDICT) & 4-byte Adler32 trailer.
        if let stripped = stripZlibWrapperIfValid(data) {
            if let result = try? process(stripped, algorithm: .zlib, operation: .decompress, maxOutputSize: maxDecompressedSize) {
                return result
            }
        }
        return try process(data, algorithm: .zlib, operation: .decompress, maxOutputSize: maxDecompressedSize)
    }

    /// Parses `Content-Encoding` header tokens in order.
    public static func encodingTokens(from contentEncoding: String?) -> [String] {
        guard let contentEncoding else { return [] }
        return contentEncoding
            .lowercased()
            .split(separator: ",")
            .map { token -> String in
                let base = token.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? token
                return base.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .filter { !$0.isEmpty }
    }

    /// Checks `Content-Encoding` header and decompresses when Brotli (`br`/`brotli`) is indicated,
    /// or when `gzip`/`deflate` wire bytes remain encoded, avoiding double-decompression when
    /// `URLSession`/`CFNetwork` has already decoded the wire body.
    public static func decompressIfNeeded(
        _ data: Data,
        contentEncoding: String?,
        wasDecodedByTransport: Bool = false,
        maxDecompressedSize: Int = defaultMaxDecompressedSize
    ) throws -> Data {
        guard !wasDecodedByTransport, let contentEncoding, !data.isEmpty else {
            return data
        }
        let tokens = encodingTokens(from: contentEncoding)

        if tokens.contains("br") || tokens.contains("brotli") {
            return try decompress(data, maxDecompressedSize: maxDecompressedSize)
        }
        if tokens.contains("gzip") && data.starts(with: [0x1F, 0x8B]) {
            return try decompressGzip(data, maxDecompressedSize: maxDecompressedSize)
        }
        return data
    }

    private static func stripGzipEnvelope(_ data: Data) throws -> Data {
        let bytes = [UInt8](data)
        guard bytes.count >= 18, bytes[0] == 0x1F, bytes[1] == 0x8B, bytes[2] == 0x08 else {
            throw BlazeError.compressionFailed("Invalid gzip payload or header.")
        }
        let flags = bytes[3]
        var idx = 10
        if (flags & 0x04) != 0 { // FEXTRA
            guard idx + 2 <= bytes.count - 8 else {
                throw BlazeError.compressionFailed("Truncated gzip FEXTRA header.")
            }
            let len = Int(bytes[idx]) | (Int(bytes[idx + 1]) << 8)
            idx += 2 + len
        }
        if (flags & 0x08) != 0 { // FNAME
            while idx < bytes.count - 8 && bytes[idx] != 0 { idx += 1 }
            guard idx < bytes.count - 8 else { throw BlazeError.compressionFailed("Truncated gzip FNAME header.") }
            idx += 1
        }
        if (flags & 0x10) != 0 { // FCOMMENT
            while idx < bytes.count - 8 && bytes[idx] != 0 { idx += 1 }
            guard idx < bytes.count - 8 else { throw BlazeError.compressionFailed("Truncated gzip FCOMMENT header.") }
            idx += 1
        }
        if (flags & 0x02) != 0 { // FHCRC
            idx += 2
        }
        guard idx <= bytes.count - 8 else {
            throw BlazeError.compressionFailed("Truncated gzip payload before trailer.")
        }
        return Data(bytes[idx..<(bytes.count - 8)])
    }

    private static func stripZlibWrapperIfValid(_ data: Data) -> Data? {
        guard data.count >= 6 else { return nil }
        let b0 = data[data.startIndex]
        let b1 = data[data.startIndex + 1]
        guard (b0 & 0x0F) == 8, (Int(b0) * 256 + Int(b1)) % 31 == 0 else {
            return nil
        }
        let headerLen = (b1 & 0x20) != 0 ? 6 : 2
        guard data.count >= headerLen + 4 else { return nil }
        return data.dropFirst(headerLen).dropLast(4)
    }

    private static func process(
        _ source: Data,
        algorithm: Algorithm,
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
            let filter = try OutputFilter(operation, using: algorithm, bufferCapacity: chunkSize) { chunk in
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
