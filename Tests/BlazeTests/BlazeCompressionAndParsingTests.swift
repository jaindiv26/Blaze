import Foundation
import Testing
@testable import Blaze

private struct LargeItem: Codable, Sendable, Equatable {
    let id: Int
    let title: String
    let active: Bool
}

@Suite("Blaze Brotli Compression & ZippyJSON Parsing")
struct BlazeCompressionAndParsingTests {
    @Test("Brotli codec compresses and decompresses multi-chunk payloads losslessly")
    func brotliRoundTrip() throws {
        let repeatedText = String(repeating: "{\"hello\":\"blaze-brotli-streaming-payload\"}\n", count: 4000)
        let original = Data(repeatedText.utf8)

        let compressed = try BlazeBrotliCodec.compress(original)
        #expect(compressed.count < original.count / 5)

        let decompressed = try BlazeBrotliCodec.decompress(compressed)
        #expect(decompressed == original)
    }

    @Test("Brotli skips double decompression when CFNetwork already decoded the wire body")
    func brotliSkipsDoubleDecompression() throws {
        let plainJSON = Data("{\"id\":42,\"title\":\"AlreadyDecoded\",\"active\":true}".utf8)
        let out = try BlazeBrotliCodec.decompressIfNeeded(
            plainJSON,
            contentEncoding: "br",
            wasDecodedByTransport: true
        )
        #expect(out == plainJSON)
    }

    @Test("BlazeClient transparently decompresses Brotli responses and parses via ZippyJSON")
    func brotliResponseWithZippyJSON() async throws {
        let host = "brotli-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: host) }

        let items = (1...25).map { LargeItem(id: $0, title: "Message \($0)", active: $0 % 2 == 0) }
        let jsonData = try JSONEncoder().encode(items)
        let brotliData = try BlazeBrotliCodec.compress(jsonData)

        MockURLProtocol.register(host: host) { req in
            let response = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: "HTTP/2",
                headerFields: [
                    "Content-Type": "application/json",
                    "Content-Encoding": "br"
                ]
            )!
            return (response, brotliData)
        }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableBrotliCompression: true,
                enableZippyJSON: true,
                enableInterceptorLogging: false,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        let response = try await client.send(AnyBlazeRequest<[LargeItem]>(method: .get, path: "/items"))
        #expect(response.value == items)

        let recorded = MockURLProtocol.recordedRequests(for: host)
        #expect(recorded.first?.headers["Accept-Encoding"]?.contains("br") == true)
    }

    @Test("ZippyJSON toggle switches cleanly between ZippyJSONDecoder and Foundation JSONDecoder")
    func zippyJSONToggle() throws {
        let payload = Data("{\"id\":7,\"title\":\"Blaze\",\"active\":true}".utf8)

        let zippyParser = BlazeJSONParser(useZippyJSON: true)
        let foundationParser = BlazeJSONParser(useZippyJSON: false)

        let a = try zippyParser.decode(LargeItem.self, from: payload)
        let b = try foundationParser.decode(LargeItem.self, from: payload)
        #expect(a == b)
        #expect(a == LargeItem(id: 7, title: "Blaze", active: true))
    }
}
