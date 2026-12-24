import Foundation
import Testing
@testable import Blaze

private final class StreamingReviewCallbackGate: @unchecked Sendable {
    private let enteredLock = BlazeLock(false)
    private let releaseSemaphore = DispatchSemaphore(value: 0)

    var hasEntered: Bool { enteredLock.value }

    func blockUntilReleased() {
        enteredLock.setValue(true)
        releaseSemaphore.wait()
    }

    func release() {
        releaseSemaphore.signal()
    }
}

@Suite("Antigravity streaming review regressions")
struct BlazeAntigravityStreamingReviewRegressionTests {
    @Test("Streaming decompression cap accumulates across feeds and rejects negative limits")
    func cumulativeDecompressionLimit() throws {
        var state: UInt32 = 0x1234_5678
        let payload = Data((0..<(512 * 1024)).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return UInt8(truncatingIfNeeded: state >> 24)
        })
        let compressed = try BlazeBrotliCodec.compress(payload)
        let split = compressed.count / 2
        let limit = payload.count * 3 / 4
        let decompressor = try BlazeStreamingDecompressor(
            algorithm: .brotli,
            maxDecompressedSize: limit
        )

        let firstOutput = try decompressor.feed(compressed.prefix(split))
        #expect(!firstOutput.isEmpty)
        #expect(firstOutput.count < limit)
        var emittedBytes = firstOutput.count
        var rejectedLimit = false
        do {
            emittedBytes += try decompressor.feed(compressed.suffix(from: split)).count
            emittedBytes += try decompressor.finalize().count
        } catch let BlazeError.compressionFailed(message) {
            rejectedLimit = message.contains("exceeded limit")
        }
        #expect(rejectedLimit, "Accepted decompressed output beyond the cumulative limit")
        #expect(emittedBytes <= limit)

        #expect(throws: BlazeError.self) {
            _ = try BlazeStreamingDecompressor(algorithm: .brotli, maxDecompressedSize: -1)
        }
    }

    @Test("Streaming decompressor reports truncated deflate errors from finalize")
    func truncatedDeflateFinalize() throws {
        let decompressor = try BlazeStreamingDecompressor(algorithm: .deflate)
        _ = try decompressor.feed(Data([0x78, 0x9C]))
        #expect(throws: BlazeError.self) {
            _ = try decompressor.finalize()
        }
    }

    @Test("A response callback can cancel without releasing its 429 hook before registration")
    func cancellationKeepsResponseHookRegistered() async throws {
        let host = "review-stream-\(UUID().uuidString.lowercased()).blaze.test"
        let cancellationKey = "review-stream-cancel"
        defer { MockURLProtocol.unregister(host: host) }

        MockURLProtocol.register(host: host) { request in
            let isThrottled = request.url?.path == "/throttled"
            return (
                HTTPURLResponse(
                    url: request.url!,
                    statusCode: isThrottled ? 429 : 200,
                    httpVersion: nil,
                    headerFields: isThrottled ? ["Retry-After": "0.5"] : nil
                )!,
                Data()
            )
        }
        let retryAfterCoordinator = BlazeRetryAfterCoordinator()
        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableZippyJSON: false,
                enableNetworkAutoRetry: false,
                rateLimiterPolicy: BlazeRateLimiterPolicy(maxConcurrentRequestsPerHost: 1),
                protocolClasses: [MockURLProtocol.self]
            ),
            retryAfterCoordinator: retryAfterCoordinator
        )
        let callbackGate = StreamingReviewCallbackGate()
        let cancellationCount = BlazeLock(0)
        let streamingTask = Task {
            do {
                for try await _ in client.streamBytes(
                    AnyBlazeRequest<Data>(
                        path: "/throttled",
                        allowsRetry: false,
                        cancellationKey: cancellationKey
                    ),
                    onResponse: { _ in
                        cancellationCount.setValue(client.requestRegistry.cancel(key: cancellationKey))
                        callbackGate.blockUntilReleased()
                    }
                ) {}
            } catch {
                // Cancellation is expected; the test observes whether the follow-up reached the transport.
            }
        }
        defer { callbackGate.release() }

        for _ in 0..<100 where !callbackGate.hasEntered {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(callbackGate.hasEntered)
        #expect(cancellationCount.value == 1)

        let siblingTask = Task {
            try await client.requestData(AnyBlazeRequest<Data>(path: "/sibling", allowsRetry: false))
        }
        try await Task.sleep(for: .milliseconds(100))
        let pathsBeforeCallbackReturns = MockURLProtocol.recordedRequests(for: host).compactMap { $0.url?.path }
        #expect(pathsBeforeCallbackReturns == ["/throttled"])

        callbackGate.release()
        await streamingTask.value
        _ = try await siblingTask.value
        #expect(MockURLProtocol.recordedRequests(for: host).compactMap { $0.url?.path } == ["/throttled", "/sibling"])
    }

    @Test("Unsupported content encodings remain pass-through for streaming responses")
    func unsupportedEncodingPassesThrough() async throws {
        let host = "review-encoding-\(UUID().uuidString.lowercased()).blaze.test"
        defer { MockURLProtocol.unregister(host: host) }
        let body = Data("unsupported-encoding-payload".utf8)
        MockURLProtocol.register(host: host) { request in
            (
                HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Encoding": "zstd"]
                )!,
                body
            )
        }
        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableZippyJSON: false,
                protocolClasses: [MockURLProtocol.self]
            )
        )
        var output = Data()
        for try await chunk in client.streamBytes(
            AnyBlazeRequest<Data>(path: "/unsupported", streamDecompressionEnabled: true)
        ) {
            output.append(chunk)
        }
        #expect(output == body)
    }
}
