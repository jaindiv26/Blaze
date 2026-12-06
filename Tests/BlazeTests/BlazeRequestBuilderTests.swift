import Foundation
import Testing
@testable import Blaze

private struct EchoPayload: Codable, Sendable, Equatable {
    let ok: Bool
    let method: String
}

private struct CustomXMLBodyEncoder: BlazeBodyEncoder {
    let contentTypeHeader = "application/xml; charset=utf-8"

    func encode(_ body: BlazeRequestBody) throws -> Data {
        switch body {
        case .text(let value):
            return Data("<payload>\(value)</payload>".utf8)
        default:
            throw BlazeError.encodingFailed("Expected text")
        }
    }
}

private struct SamplePostRequest: BlazeRequest {
    typealias Response = EchoPayload
    let method: BlazeHTTPMethod = .post
    let path = "/items"
    let headers: BlazeHeaders
    let query: BlazeQueryBuilder
    let contentType: BlazeContentType
    let body: BlazeRequestBody?
    let executionPriority: BlazeExecutionPriority?

    init(
        headers: BlazeHeaders = BlazeHeaders(),
        query: BlazeQueryBuilder = BlazeQueryBuilder(),
        contentType: BlazeContentType = .json,
        body: BlazeRequestBody? = nil,
        executionPriority: BlazeExecutionPriority? = nil
    ) {
        self.headers = headers
        self.query = query
        self.contentType = contentType
        self.body = body
        self.executionPriority = executionPriority
    }
}

@Suite("Blaze Request Builder, Methods, Headers & Content Types")
struct BlazeRequestBuilderTests {
    @Test("Supports GET, POST, PUT, PATCH, DELETE, HEAD, OPTIONS methods and HTTP/3 with zero SSL pinning")
    func httpMethodsAndProtocolFlags() async throws {
        let host = "methods-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: host) }

        MockURLProtocol.register(host: host) { req in
            let response = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: "HTTP/3",
                headerFields: ["Content-Type": "application/json"]
            )!
            if req.httpMethod == "HEAD" {
                return (response, Data())
            }
            let payload = try JSONEncoder().encode(
                EchoPayload(ok: true, method: req.httpMethod ?? "NONE")
            )
            return (response, payload)
        }

        let config = BlazeConfiguration(
            baseURL: URL(string: "https://\(host)")!,
            enableInterceptorLogging: false,
            enableHTTP3: true,
            protocolClasses: [MockURLProtocol.self]
        )
        #expect(config.sslPinningEnabled == false)

        let client = BlazeClient(configuration: config, startNetworkMonitor: false)

        for method in BlazeHTTPMethod.allCases {
            if method == .head {
                let req = AnyBlazeRequest<BlazeEmptyResponse>(method: .head, path: "/resource")
                let res = try await client.send(req)
                #expect(res.statusCode == 200)
            } else {
                let req = AnyBlazeRequest<EchoPayload>(method: method, path: "/resource")
                let res = try await client.send(req)
                #expect(res.value.ok == true)
                #expect(res.value.method == method.rawValue)
            }
        }

        let recorded = MockURLProtocol.recordedRequests(for: host)
        #expect(recorded.count == 7)
        #expect(recorded.map(\.method) == ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"])
        #expect(recorded.allSatisfy { $0.assumesHTTP3Capable == true })
    }

    @Test("Strictly isolates per-request headers so Request 1 headers never bleed into Request 2")
    func headerIsolationBetweenRequests() async throws {
        let host = "headers-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: host) }

        MockURLProtocol.register(host: host) { req in
            let response = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data("{\"ok\":true,\"method\":\"GET\"}".utf8))
        }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                commonHeaders: ["X-Common": "shared-token", "X-Override": "default"],
                enableInterceptorLogging: false,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        let req1 = AnyBlazeRequest<EchoPayload>(
            method: .get,
            path: "/first",
            headers: ["X-Only-First": "secret-1", "X-Override": "custom-1"]
        )
        let req2 = AnyBlazeRequest<EchoPayload>(
            method: .get,
            path: "/second"
        )

        _ = try await client.send(req1)
        _ = try await client.send(req2)

        let recorded = MockURLProtocol.recordedRequests(for: host)
        #expect(recorded.count == 2)
        #expect(recorded[0].headers["X-Only-First"] == "secret-1")
        #expect(recorded[0].headers["X-Override"] == "custom-1")
        #expect(recorded[0].headers["X-Common"] == "shared-token")

        #expect(recorded[1].headers["X-Only-First"] == nil)
        #expect(recorded[1].headers["X-Override"] == "default")
        #expect(recorded[1].headers["X-Common"] == "shared-token")
    }

    @Test("Query builder appends paths, preserves baseURL path/query on leading slash, sorts items, and escapes '+'")
    func queryBuilderSortingAndEmptyPairDropping() throws {
        let builder = BlazeQueryBuilder()
            .addingPathComponent("v2")
            .addingPathComponents(["users", "", "messages"])
            .adding("z_key", "last")
            .adding("a_key", "2")
            .adding("a_key", "1")
            .adding("empty_val", "")
            .adding("whitespace_val", "   ")
            .adding("", "missing_key")
            .adding("nil_val", String?.none)
            .adding("b_key", 42)
            .adding("plus_key", "a+b")

        let sorted = builder.sortedQueryItems
        #expect(sorted.map(\.name) == ["a_key", "a_key", "b_key", "plus_key", "z_key"])
        #expect(sorted.map(\.value) == ["1", "2", "42", "a+b", "last"])

        let built = try builder.buildURL(
            baseURL: URL(string: "https://api.example.com/root/tenant?region=us")!,
            relativePath: "/chats"
        )
        #expect(
            built.absoluteString ==
            "https://api.example.com/root/tenant/chats/v2/users/messages?a_key=1&a_key=2&b_key=42&plus_key=a%2Bb&region=us&z_key=last"
        )
    }

    @Test("Supports JSON, form-URL-encoded, multipart fileURL, and custom encoders while rejecting GET body")
    func contentTypeEncoders() throws {
        let client = BlazeClient(
            configuration: BlazeConfiguration(baseURL: URL(string: "https://api.blaze.test")!),
            startNetworkMonitor: false
        )

        // Form URL Encoded
        let formReq = SamplePostRequest(
            contentType: .formURLEncoded,
            body: .formFields([
                ("zeta", "hello world"),
                ("alpha", "123"),
                ("empty", ""),
                ("", "ignored")
            ])
        )
        let builtForm = try client.buildURLRequest(formReq)
        #expect(builtForm.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded; charset=utf-8")
        #expect(String(data: builtForm.httpBody ?? Data(), encoding: .utf8) == "alpha=123&zeta=hello+world")

        // JSON
        let jsonReq = SamplePostRequest(
            contentType: .json,
            body: .jsonObject(["b": .int(2), "a": .string("hi")])
        )
        let builtJSON = try client.buildURLRequest(jsonReq)
        #expect(builtJSON.value(forHTTPHeaderField: "Content-Type") == "application/json; charset=utf-8")
        #expect(String(data: builtJSON.httpBody ?? Data(), encoding: .utf8) == "{\"a\":\"hi\",\"b\":2}")

        // Multipart file URL part
        let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent("blaze-part-\(UUID().uuidString).txt")
        try Data("FILE_STREAM_BYTES".utf8).write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let multipartReq = SamplePostRequest(
            contentType: .multipartFormData(boundary: "Boundary123"),
            body: .multipartParts([BlazeMultipartPart(name: "doc", mimeType: "text/plain", fileURL: tempFile)])
        )
        let builtMultipart = try client.buildURLRequest(multipartReq)
        let multipartString = String(data: builtMultipart.httpBody ?? Data(), encoding: .utf8) ?? ""
        #expect(builtMultipart.value(forHTTPHeaderField: "Content-Type") == "multipart/form-data; boundary=Boundary123")
        #expect(multipartString.contains("FILE_STREAM_BYTES"))
        #expect(multipartString.contains("filename=\"\(tempFile.lastPathComponent)\""))

        // Custom Encoder (XML)
        let xmlReq = SamplePostRequest(
            contentType: .custom(encoder: CustomXMLBodyEncoder()),
            body: .text("blaze")
        )
        let builtXML = try client.buildURLRequest(xmlReq)
        #expect(builtXML.value(forHTTPHeaderField: "Content-Type") == "application/xml; charset=utf-8")
        #expect(String(data: builtXML.httpBody ?? Data(), encoding: .utf8) == "<payload>blaze</payload>")

        // Reject GET/HEAD with non-nil body
        let invalidGet = AnyBlazeRequest<EchoPayload>(method: .get, path: "/invalid", body: .text("bad"))
        #expect(throws: BlazeError.self) {
            _ = try client.buildURLRequest(invalidGet)
        }
        let invalidHead = AnyBlazeRequest<BlazeEmptyResponse>(method: .head, path: "/invalid", body: .text("bad"))
        #expect(throws: BlazeError.self) {
            _ = try client.buildURLRequest(invalidHead)
        }
    }

    @Test("Executes off the main thread on background priority")
    func executesOnBackgroundThread() async throws {
        let host = "bg-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: host) }

        let executedOnMain = BlazeLock<Bool>(true)
        MockURLProtocol.register(host: host) { req in
            executedOnMain.setValue(Thread.isMainThread)
            let response = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data("{\"ok\":true,\"method\":\"GET\"}".utf8))
        }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableInterceptorLogging: false,
                defaultPriority: .background,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        let response = try await client.send(
            AnyBlazeRequest<EchoPayload>(method: .get, path: "/bg", executionPriority: .background)
        )
        #expect(response.value.ok == true)
        #expect(executedOnMain.value == false)
    }
}
