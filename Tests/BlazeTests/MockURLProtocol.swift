import Foundation

/// Host-isolated mock `URLProtocol` allowing parallel Swift Testing suites to simulate HTTP/network responses
/// and inspect captured requests (URL, method, headers, body, `assumesHTTP3Capable`).
final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let url: URL?
        let method: String?
        let headers: [String: String]
        let body: Data?
        let assumesHTTP3Capable: Bool
    }

    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlersByHost: [String: Handler] = [:]
    nonisolated(unsafe) private static var recordedByHost: [String: [RecordedRequest]] = [:]

    static func register(host: String, handler: @escaping Handler) {
        lock.lock()
        defer { lock.unlock() }
        handlersByHost[host.lowercased()] = handler
        recordedByHost[host.lowercased()] = []
    }

    static func unregister(host: String) {
        lock.lock()
        defer { lock.unlock() }
        handlersByHost.removeValue(forKey: host.lowercased())
        recordedByHost.removeValue(forKey: host.lowercased())
    }

    static func recordedRequests(for host: String) -> [RecordedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recordedByHost[host.lowercased()] ?? []
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let host = (request.url?.host ?? "").lowercased()
        let bodyData = Self.extractBody(from: request)

        Self.lock.lock()
        Self.recordedByHost[host, default: []].append(
            RecordedRequest(
                url: request.url,
                method: request.httpMethod,
                headers: request.allHTTPHeaderFields ?? [:],
                body: bodyData,
                assumesHTTP3Capable: request.assumesHTTP3Capable
            )
        )
        let handler = Self.handlersByHost[host]
        Self.lock.unlock()

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }

        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !data.isEmpty {
                client?.urlProtocol(self, didLoad: data)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private static func extractBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let readCount = stream.read(&buffer, maxLength: buffer.count)
            if readCount > 0 {
                data.append(buffer, count: readCount)
            } else {
                break
            }
        }
        return data.isEmpty ? nil : data
    }
}
