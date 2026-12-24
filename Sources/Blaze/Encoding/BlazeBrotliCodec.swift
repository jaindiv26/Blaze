import Compression
import Foundation
import zlib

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
    private var decompressedByteCount: UInt64 = 0
    private var runningCRC32: UInt32 = 0
    private var filter: OutputFilter?
    private var gzipHeaderState = GzipHeaderParser()

    public init(
        algorithm: BlazeCompressionAlgorithm,
        maxDecompressedSize: Int = BlazeBrotliCodec.defaultMaxDecompressedSize
    ) throws {
        guard maxDecompressedSize >= 0 else {
            throw BlazeError.encodingFailed("maxDecompressedSize must be nonnegative.")
        }
        self.algorithm = algorithm
        self.maxDecompressedSize = maxDecompressedSize
        let compressionAlgo: Algorithm = (algorithm == .brotli) ? .brotli : .zlib
        let limit = UInt64(maxDecompressedSize)
        let trackCRC32 = (algorithm == .gzip)
        self.filter = try OutputFilter(.decompress, using: compressionAlgo, bufferCapacity: 64 * 1024) { [weak self] chunk in
            guard let self, let chunk, !self.exceededLimit else { return }
            let (newByteCount, overflow) = self.decompressedByteCount.addingReportingOverflow(UInt64(chunk.count))
            if overflow || newByteCount > limit {
                self.exceededLimit = true
                return
            }
            self.output.append(chunk)
            self.decompressedByteCount = newByteCount
            if trackCRC32 {
                self.runningCRC32 = BlazeBrotliCodec.crc32(chunk, seed: self.runningCRC32)
            }
        }
    }

    internal var exceededSizeLimit: Bool { exceededLimit }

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
            if exceededLimit {
                throw decompressedSizeLimitError()
            }
            throw BlazeError.compressionFailed("Streaming \(algorithm) decompression failed: \(error.localizedDescription)")
        }
        if exceededLimit {
            throw decompressedSizeLimitError()
        }
        defer { output.removeAll(keepingCapacity: true) }
        return output
    }

    public func finalize() throws -> Data {
        guard let filter else { return Data() }
        if algorithm == .deflate && !gzipHeaderState.zlibHeaderBuffer.isEmpty {
            let pending = gzipHeaderState.zlibHeaderBuffer
            if pending.count >= 2 {
                let b0 = pending[pending.startIndex]
                let b1 = pending[pending.startIndex + 1]
                let isZlib = (b0 & 0x0F) == 8 && (Int(b0) * 256 + Int(b1)) % 31 == 0
                if isZlib && (b1 & 0x20) != 0 && pending.count < 6 {
                    throw BlazeError.compressionFailed("Truncated zlib deflate header.")
                }
            }
            gzipHeaderState.zlibHeaderBuffer.removeAll(keepingCapacity: false)
            do {
                try filter.write(pending)
            } catch {
                if exceededLimit {
                    throw decompressedSizeLimitError()
                }
                throw BlazeError.compressionFailed("Streaming \(algorithm) finalize failed: \(error.localizedDescription)")
            }
        }
        do {
            try filter.finalize()
        } catch {
            if exceededLimit {
                throw decompressedSizeLimitError()
            }
            throw BlazeError.compressionFailed("Streaming \(algorithm) finalize failed: \(error.localizedDescription)")
        }
        if exceededLimit {
            throw decompressedSizeLimitError()
        }
        if algorithm == .gzip && gzipHeaderState.didConsumeAnyInput {
            guard case .body = gzipHeaderState.phase,
                  gzipHeaderState.trailingBuffer.count == 8 else {
                throw BlazeError.compressionFailed("Truncated gzip stream (incomplete header or trailer).")
            }
            let trailer = gzipHeaderState.trailingBuffer
            let base = trailer.startIndex
            let expectedCRC32 = UInt32(trailer[base])
                | (UInt32(trailer[base + 1]) << 8)
                | (UInt32(trailer[base + 2]) << 16)
                | (UInt32(trailer[base + 3]) << 24)
            let expectedISize = UInt32(trailer[base + 4])
                | (UInt32(trailer[base + 5]) << 8)
                | (UInt32(trailer[base + 6]) << 16)
                | (UInt32(trailer[base + 7]) << 24)
            let actualISize = UInt32(decompressedByteCount & 0xFFFF_FFFF)
            guard expectedISize == actualISize else {
                throw BlazeError.compressionFailed("Gzip ISIZE mismatch (expected \(expectedISize), decoded \(actualISize)).")
            }
            if expectedCRC32 != 0 && expectedCRC32 != runningCRC32 {
                throw BlazeError.compressionFailed("Gzip CRC32 checksum mismatch.")
            }
        } else if algorithm == .deflate && gzipHeaderState.hasZlibWrapper {
            guard gzipHeaderState.trailingBuffer.count == 4 else {
                throw BlazeError.compressionFailed("Truncated zlib deflate stream (incomplete trailer).")
            }
        }
        defer { output.removeAll(keepingCapacity: false) }
        return output
    }

    private func decompressedSizeLimitError() -> BlazeError {
        .compressionFailed("Decompressed payload exceeded limit of \(maxDecompressedSize) bytes.")
    }

    private struct GzipHeaderParser {
        enum Phase { case magicAndFixed, fextraLen1, fextraLen2, fextraBody(Int), fname, fcomment, fcrc1, fcrc2, body }
        var phase: Phase = .magicAndFixed
        var headerBytes: [UInt8] = []
        var flags: UInt8 = 0
        var didConsumeAnyInput = false
        var checkedZlibHeader = false
        var hasZlibWrapper = false
        var zlibHeaderBuffer = Data()
        var footerTrimmed = false
        var trailingBuffer = Data()

        mutating func stripZlibHeaderIfNeeded(_ chunk: Data) -> Data {
            didConsumeAnyInput = true
            if checkedZlibHeader {
                guard hasZlibWrapper else { return chunk }
                return trimTrailingBytes(chunk, count: 4)
            }

            zlibHeaderBuffer.append(chunk)
            guard zlibHeaderBuffer.count >= 2 else {
                return Data()
            }

            let b0 = zlibHeaderBuffer[zlibHeaderBuffer.startIndex]
            let b1 = zlibHeaderBuffer[zlibHeaderBuffer.startIndex + 1]
            let isValidZlibHeader = (b0 & 0x0F) == 8 && (Int(b0) * 256 + Int(b1)) % 31 == 0
            if isValidZlibHeader {
                let headerLen = (b1 & 0x20) != 0 ? 6 : 2
                guard zlibHeaderBuffer.count >= headerLen else {
                    return Data()
                }
                checkedZlibHeader = true
                hasZlibWrapper = true
                let remaining = Data(zlibHeaderBuffer.dropFirst(headerLen))
                zlibHeaderBuffer.removeAll(keepingCapacity: false)
                return trimTrailingBytes(remaining, count: 4)
            } else {
                checkedZlibHeader = true
                hasZlibWrapper = false
                let raw = zlibHeaderBuffer
                zlibHeaderBuffer.removeAll(keepingCapacity: false)
                return raw
            }
        }

        private mutating func trimTrailingBytes(_ chunk: Data, count trailerLength: Int) -> Data {
            guard !chunk.isEmpty else { return Data() }
            if trailingBuffer.isEmpty && chunk.count > trailerLength {
                let splitIndex = chunk.index(chunk.endIndex, offsetBy: -trailerLength)
                trailingBuffer.append(chunk[splitIndex...])
                footerTrimmed = true
                return Data(chunk[..<splitIndex])
            }
            trailingBuffer.append(chunk)
            guard trailingBuffer.count > trailerLength else {
                return Data()
            }
            let readyCount = trailingBuffer.count - trailerLength
            let out = Data(trailingBuffer.prefix(readyCount))
            trailingBuffer = Data(trailingBuffer.suffix(trailerLength))
            footerTrimmed = true
            return out
        }

        mutating func consume(_ chunk: Data) throws -> Data {
            guard !chunk.isEmpty else { return Data() }
            didConsumeAnyInput = true
            if case .body = phase {
                return trimTrailingBytes(chunk, count: 8)
            }

            var bodyStartIndex: Data.Index?
            var idx = chunk.startIndex
            headerLoop: while idx < chunk.endIndex {
                let byte = chunk[idx]
                switch phase {
                case .magicAndFixed:
                    headerBytes.append(byte)
                    if headerBytes.count == 10 {
                        guard headerBytes[0] == 0x1F, headerBytes[1] == 0x8B, headerBytes[2] == 0x08 else {
                            throw BlazeError.compressionFailed("Invalid gzip header magic bytes.")
                        }
                        flags = headerBytes[3]
                        advanceNextFlagPhase(after: .magicAndFixed)
                        if case .body = phase {
                            bodyStartIndex = chunk.index(after: idx)
                            break headerLoop
                        }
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
                        if case .body = phase {
                            bodyStartIndex = chunk.index(after: idx)
                            break headerLoop
                        }
                    }
                case .fextraBody(let remaining):
                    if remaining - 1 > 0 {
                        phase = .fextraBody(remaining - 1)
                    } else {
                        advanceNextFlagPhase(after: .fextraBody(0))
                        if case .body = phase {
                            bodyStartIndex = chunk.index(after: idx)
                            break headerLoop
                        }
                    }
                case .fname:
                    if byte == 0 {
                        advanceNextFlagPhase(after: .fname)
                        if case .body = phase {
                            bodyStartIndex = chunk.index(after: idx)
                            break headerLoop
                        }
                    }
                case .fcomment:
                    if byte == 0 {
                        advanceNextFlagPhase(after: .fcomment)
                        if case .body = phase {
                            bodyStartIndex = chunk.index(after: idx)
                            break headerLoop
                        }
                    }
                case .fcrc1:
                    phase = .fcrc2
                case .fcrc2:
                    phase = .body
                    bodyStartIndex = chunk.index(after: idx)
                    break headerLoop
                case .body:
                    bodyStartIndex = idx
                    break headerLoop
                }
                idx = chunk.index(after: idx)
            }

            if let bodyStartIndex, bodyStartIndex < chunk.endIndex {
                return trimTrailingBytes(Data(chunk[bodyStartIndex...]), count: 8)
            }
            return Data()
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
        let (rawDeflate, expectedCRC32, expectedISize) = try stripGzipEnvelope(data)
        let decompressed: Data
        if rawDeflate.isEmpty {
            decompressed = Data()
        } else {
            decompressed = try process(rawDeflate, algorithm: .zlib, operation: .decompress, maxOutputSize: maxDecompressedSize)
        }
        let actualISize = UInt32(decompressed.count & 0xFFFF_FFFF)
        guard expectedISize == actualISize else {
            throw BlazeError.compressionFailed("Gzip ISIZE mismatch (expected \(expectedISize), decoded \(actualISize)).")
        }
        if expectedCRC32 != 0 && expectedCRC32 != crc32(decompressed) {
            throw BlazeError.compressionFailed("Gzip CRC32 checksum mismatch.")
        }
        return decompressed
    }

    internal static func crc32(_ data: Data, seed: UInt32 = 0) -> UInt32 {
        guard !data.isEmpty else { return seed }
        return data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.bindMemory(to: Bytef.self).baseAddress else {
                return seed
            }
            var crc = uLong(seed)
            var offset = 0
            let total = rawBuffer.count
            while offset < total {
                let chunkLength = min(total - offset, Int(uInt.max))
                crc = zlib.crc32(crc, base.advanced(by: offset), uInt(chunkLength))
                offset += chunkLength
            }
            return UInt32(truncatingIfNeeded: crc)
        }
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
        var current = data
        // Apply encodings in reverse order per HTTP RFC 9110 §8.4.
        for token in tokens.reversed() {
            switch token {
            case "br", "brotli":
                do {
                    current = try decompress(current, maxDecompressedSize: maxDecompressedSize)
                } catch {
                    if case .compressionFailed(let message) = error as? BlazeError,
                       message.contains("exceeded limit") {
                        throw error
                    }
                    // CFNetwork can deliver already-decoded UTF-8/JSON payloads with `Content-Encoding: br`
                    // preserved in `HTTPURLResponse` (e.g. equal byte counts or custom transports).
                    guard Self.looksLikeAlreadyDecodedUTF8Payload(current) else {
                        throw error
                    }
                }
            case "gzip", "x-gzip":
                if current.starts(with: [0x1F, 0x8B]) {
                    current = try decompressGzip(current, maxDecompressedSize: maxDecompressedSize)
                }
            case "deflate":
                if stripZlibWrapperIfValid(current) != nil {
                    current = try decompressDeflate(current, maxDecompressedSize: maxDecompressedSize)
                } else {
                    do {
                        current = try decompressDeflate(current, maxDecompressedSize: maxDecompressedSize)
                    } catch {
                        if case .compressionFailed(let message) = error as? BlazeError,
                           message.contains("exceeded limit") {
                            throw error
                        }
                        // URLSession/CFNetwork can occasionally deliver decoded UTF-8/JSON bodies with a stale
                        // `Content-Encoding: deflate` header (e.g. equal compressed/decoded byte counts or custom
                        // transports) — pass valid printable UTF-8 text/JSON through, while still rejecting binary corruption.
                        guard Self.looksLikeAlreadyDecodedUTF8Payload(current) else {
                            throw error
                        }
                    }
                }
            case "identity":
                continue
            default:
                continue
            }
        }
        return current
    }

    private static func stripGzipEnvelope(
        _ data: Data
    ) throws -> (rawDeflate: Data, expectedCRC32: UInt32, expectedISize: UInt32) {
        let count = data.count
        guard count >= 18 else {
            throw BlazeError.compressionFailed("Invalid gzip payload or header.")
        }
        let start = data.startIndex
        @inline(__always)
        func byte(_ offset: Int) -> UInt8 {
            data[start + offset]
        }

        guard byte(0) == 0x1F, byte(1) == 0x8B, byte(2) == 0x08 else {
            throw BlazeError.compressionFailed("Invalid gzip payload or header.")
        }
        let flags = byte(3)
        var idx = 10
        if (flags & 0x04) != 0 { // FEXTRA
            guard idx + 2 <= count - 8 else {
                throw BlazeError.compressionFailed("Truncated gzip FEXTRA header.")
            }
            let len = Int(byte(idx)) | (Int(byte(idx + 1)) << 8)
            idx += 2 + len
        }
        if (flags & 0x08) != 0 { // FNAME
            while idx < count - 8 && byte(idx) != 0 { idx += 1 }
            guard idx < count - 8 else { throw BlazeError.compressionFailed("Truncated gzip FNAME header.") }
            idx += 1
        }
        if (flags & 0x10) != 0 { // FCOMMENT
            while idx < count - 8 && byte(idx) != 0 { idx += 1 }
            guard idx < count - 8 else { throw BlazeError.compressionFailed("Truncated gzip FCOMMENT header.") }
            idx += 1
        }
        if (flags & 0x02) != 0 { // FHCRC
            idx += 2
        }
        let trailerOffset = count - 8
        guard idx <= trailerOffset else {
            throw BlazeError.compressionFailed("Truncated gzip payload before trailer.")
        }
        let expectedCRC32 = UInt32(byte(trailerOffset))
            | (UInt32(byte(trailerOffset + 1)) << 8)
            | (UInt32(byte(trailerOffset + 2)) << 16)
            | (UInt32(byte(trailerOffset + 3)) << 24)
        let expectedISize = UInt32(byte(trailerOffset + 4))
            | (UInt32(byte(trailerOffset + 5)) << 8)
            | (UInt32(byte(trailerOffset + 6)) << 16)
            | (UInt32(byte(trailerOffset + 7)) << 24)
        let rawDeflate = data.subdata(in: (start + idx)..<(start + trailerOffset))
        return (rawDeflate, expectedCRC32, expectedISize)
    }

    internal static func looksLikeAlreadyDecodedUTF8Payload(_ data: Data) -> Bool {
        guard !data.isEmpty, let decoded = String(data: data, encoding: .utf8) else {
            return false
        }
        return !decoded.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D) || v == 0x7F
        }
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
