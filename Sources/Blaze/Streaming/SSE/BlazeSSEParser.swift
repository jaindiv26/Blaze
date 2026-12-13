import Foundation

// MARK: - Server-Sent Events (SSE)

/// A parsed Server-Sent Event frame (`text/event-stream`).
public struct BlazeSSEEvent: Sendable, Equatable {
    public let id: String?
    public let event: String?
    public let data: String
    public let retryMs: Int?

    public init(id: String? = nil, event: String? = nil, data: String, retryMs: Int? = nil) {
        self.id = id
        self.event = event
        self.data = data
        self.retryMs = retryMs
    }
}

/// Incremental WHATWG-compliant parser converting UTF-8 byte chunks (including split multi-byte sequences,
/// BOM headers, and `\r\n`/`\r`/`\n` boundaries) into `BlazeSSEEvent` records with bounded buffer protection.
internal struct BlazeSSEParser: Sendable {
    static let defaultMaxBufferedBytes = 16 * 1024 * 1024

    let maxBufferedBytes: Int
    private var pendingBytes = Data()
    private var strippedBOM = false
    private var pendingCR = false
    private var buffer = ""
    private var bufferOffset: String.Index
    private var currentID: String?
    private var currentEvent: String?
    private var dataLines: [String] = []
    private var accumulatedDataBytes: Int = 0
    private var currentRetryMs: Int?

    init(maxBufferedBytes: Int = BlazeSSEParser.defaultMaxBufferedBytes) {
        self.maxBufferedBytes = max(1, maxBufferedBytes)
        self.bufferOffset = self.buffer.startIndex
    }

    private var unreadBufferByteCount: Int {
        buffer.utf8.distance(from: bufferOffset, to: buffer.endIndex)
    }

    mutating func feed(_ chunk: Data) throws -> [BlazeSSEEvent] {
        guard !chunk.isEmpty else { return [] }
        let projectedBytes = pendingBytes.count + unreadBufferByteCount + accumulatedDataBytes + chunk.count
        if projectedBytes > maxBufferedBytes {
            resetBuffers()
            throw BlazeError.decodingFailed("SSE stream buffer exceeded limit of \(maxBufferedBytes) bytes.")
        }
        pendingBytes.append(chunk)
        let decoded = extractUTF8Text(flushingAll: false)
        guard !decoded.isEmpty else { return [] }
        appendNormalized(decoded)
        if unreadBufferByteCount + accumulatedDataBytes > maxBufferedBytes {
            resetBuffers()
            throw BlazeError.decodingFailed("SSE stream buffer exceeded limit of \(maxBufferedBytes) bytes.")
        }
        return drainCompleteLines()
    }

    mutating func finish() -> [BlazeSSEEvent] {
        pendingBytes.removeAll()
        pendingCR = false

        var events = drainCompleteLines()
        if bufferOffset < buffer.endIndex {
            let tail = String(buffer[bufferOffset...])
            buffer.removeAll()
            bufferOffset = buffer.startIndex
            _ = processLine(tail)
        } else {
            buffer.removeAll()
            bufferOffset = buffer.startIndex
        }
        if let finalEvent = flushEvent() {
            events.append(finalEvent)
        }
        return events
    }

    private mutating func resetBuffers() {
        pendingBytes.removeAll(keepingCapacity: false)
        buffer.removeAll(keepingCapacity: false)
        bufferOffset = buffer.startIndex
        dataLines.removeAll(keepingCapacity: false)
        accumulatedDataBytes = 0
        currentEvent = nil
        currentRetryMs = nil
        pendingCR = false
    }

    private mutating func extractUTF8Text(flushingAll: Bool) -> String {
        guard !pendingBytes.isEmpty else { return "" }
        if !strippedBOM {
            if pendingBytes.starts(with: [0xEF, 0xBB, 0xBF]) {
                pendingBytes.removeFirst(3)
                strippedBOM = true
            } else if !flushingAll,
                      (pendingBytes == Data([0xEF]) || pendingBytes == Data([0xEF, 0xBB])) {
                return ""
            } else {
                strippedBOM = true
            }
        }
        guard !pendingBytes.isEmpty else { return "" }
        if let valid = String(data: pendingBytes, encoding: .utf8) {
            pendingBytes.removeAll(keepingCapacity: true)
            return valid
        }
        if !flushingAll, let splitIndex = Self.incompleteTrailingUTF8Index(in: pendingBytes) {
            let prefix = pendingBytes.prefix(splitIndex)
            let remainder = Data(pendingBytes.dropFirst(splitIndex))
            if let validPrefix = String(data: prefix, encoding: .utf8) {
                pendingBytes = remainder
                return validPrefix
            }
        }
        pendingBytes.removeAll(keepingCapacity: true)
        return ""
    }

    private static func incompleteTrailingUTF8Index(in data: Data) -> Int? {
        let count = data.count
        let maxLookback = min(3, count)
        for offset in 1...maxLookback {
            let idx = count - offset
            let byte = data[data.startIndex + idx]
            if (byte & 0xC0) == 0x80 {
                continue
            }
            let expectedLength: Int
            if (byte & 0xE0) == 0xC0, byte >= 0xC2 {
                expectedLength = 2
            } else if (byte & 0xF0) == 0xE0 {
                expectedLength = 3
            } else if (byte & 0xF8) == 0xF0, byte <= 0xF4 {
                expectedLength = 4
            } else {
                return nil
            }
            return offset < expectedLength ? idx : nil
        }
        return nil
    }

    private mutating func appendNormalized(_ text: String) {
        if !pendingCR && !text.utf8.contains(0x0D) {
            if bufferOffset == buffer.endIndex && !buffer.isEmpty {
                buffer.removeAll(keepingCapacity: true)
                bufferOffset = buffer.startIndex
            }
            buffer.append(text)
            return
        }

        if bufferOffset == buffer.endIndex && !buffer.isEmpty {
            buffer.removeAll(keepingCapacity: true)
            bufferOffset = buffer.startIndex
        }

        var normalized = String.UnicodeScalarView()
        let scalars = text.unicodeScalars
        var idx = scalars.startIndex
        if pendingCR {
            if idx < scalars.endIndex && scalars[idx] == "\n" {
                idx = scalars.index(after: idx)
            }
            pendingCR = false
        }
        while idx < scalars.endIndex {
            let scalar = scalars[idx]
            if scalar == "\r" {
                normalized.append("\n")
                let nextIdx = scalars.index(after: idx)
                if nextIdx == scalars.endIndex {
                    pendingCR = true
                    idx = nextIdx
                } else if scalars[nextIdx] == "\n" {
                    idx = scalars.index(after: nextIdx)
                } else {
                    idx = nextIdx
                }
            } else {
                normalized.append(scalar)
                idx = scalars.index(after: idx)
            }
        }
        buffer.append(String(normalized))
    }

    private mutating func drainCompleteLines() -> [BlazeSSEEvent] {
        var events: [BlazeSSEEvent] = []
        while let newlineIndex = buffer[bufferOffset...].firstIndex(of: "\n") {
            let line = String(buffer[bufferOffset..<newlineIndex])
            bufferOffset = buffer.index(after: newlineIndex)
            if let event = processLine(line) {
                events.append(event)
            }
        }
        if bufferOffset == buffer.endIndex {
            buffer.removeAll(keepingCapacity: true)
            bufferOffset = buffer.startIndex
        } else {
            let consumedBytes = buffer.utf8.distance(from: buffer.startIndex, to: bufferOffset)
            let totalBytes = buffer.utf8.count
            if consumedBytes >= 4096 && consumedBytes * 2 >= totalBytes {
                buffer.removeSubrange(..<bufferOffset)
                bufferOffset = buffer.startIndex
            }
        }
        return events
    }

    private mutating func processLine(_ line: String) -> BlazeSSEEvent? {
        if line.isEmpty {
            return flushEvent()
        }
        if line.hasPrefix(":") {
            return nil // Comment / keep-alive line
        }
        let field: String
        let value: String
        if let colonIndex = line.firstIndex(of: ":") {
            field = String(line[..<colonIndex])
            var rawValue = String(line[line.index(after: colonIndex)...])
            if rawValue.hasPrefix(" ") {
                rawValue.removeFirst()
            }
            value = rawValue
        } else {
            field = line
            value = ""
        }

        switch field {
        case "data":
            dataLines.append(value)
            accumulatedDataBytes += value.utf8.count
        case "event":
            currentEvent = value
        case "id":
            if !value.contains("\0") {
                currentID = value.isEmpty ? nil : value
            }
        case "retry":
            if !value.isEmpty,
               value.allSatisfy({ $0.isASCII && $0.isNumber }),
               let ms = Int(value) {
                currentRetryMs = ms
            }
        default:
            break
        }
        return nil
    }

    private mutating func flushEvent() -> BlazeSSEEvent? {
        // WHATWG HTML §9.2.6: If the data buffer is empty, abort dispatching and reset event type & retry
        // while preserving `Last-Event-ID`.
        guard !dataLines.isEmpty else {
            currentEvent = nil
            currentRetryMs = nil
            return nil
        }
        let payload = dataLines.joined(separator: "\n")
        let event = BlazeSSEEvent(
            id: currentID,
            event: currentEvent,
            data: payload,
            retryMs: currentRetryMs
        )
        currentEvent = nil
        dataLines.removeAll()
        accumulatedDataBytes = 0
        currentRetryMs = nil
        return event
    }
}
