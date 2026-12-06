import Foundation
@testable import Blaze

/// Host-isolated mock `URLProtocol` allowing parallel Swift Testing suites to simulate HTTP/network responses
/// (synchronously or with simulated network delay & `stopLoading` cancellation)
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

    private struct Registration: Sendable {
        let delay: TimeInterval
        let handler: Handler
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlersByHost: [String: Registration] = [:]
    nonisolated(unsafe) private static var recordedByHost: [String: [RecordedRequest]] = [:]

    private let cancelledLock = BlazeLock(false)

    static func register(
        host: String,
        delay: TimeInterval = 0,
        handler: @escaping Handler
    ) {
        lock.lock()
        defer { lock.unlock() }
        handlersByHost[host.lowercased()] = Registration(delay: delay, handler: handler)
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
        let registration = Self.handlersByHost[host]
        Self.lock.unlock()

        guard let registration else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }

        let deliver: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            guard !self.cancelledLock.value else { return }
            do {
                let (response, data) = try registration.handler(self.request)
                guard !self.cancelledLock.value else { return }
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                if !data.isEmpty {
                    self.client?.urlProtocol(self, didLoad: data)
                }
                self.client?.urlProtocolDidFinishLoading(self)
            } catch {
                guard !self.cancelledLock.value else { return }
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }

        if registration.delay > 0 {
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + registration.delay,
                execute: deliver
            )
        } else {
            deliver()
        }
    }

    override func stopLoading() {
        cancelledLock.setValue(true)
    }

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
