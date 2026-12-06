import Foundation
import Testing
@testable import Blaze

private struct PingResponse: Codable, Sendable, Equatable {
    let host: String
}

@Suite("Blaze Global User-Agent & Dynamic Host Switching")
struct BlazeUserAgentAndHostTests {
    @Test("Global User-Agent contains app version, build version, network type, iOS version & build, plus custom tokens")
    func userAgentComponentsAndExtensibility() {
        let provider = BlazeUserAgentProvider(
            configuration: BlazeUserAgentConfiguration(
                appName: "StaffBow",
                appVersionOverride: "2.4.0",
                buildVersionOverride: "418",
                networkTypeOverride: "4G",
                additionalTokens: ["Region": "IN"],
                rawCustomSuffixes: ["BlazeClient/1"]
            ),
            startMonitoring: false
        )

        provider.addToken(key: "Device", value: "iPhone17,1")
        provider.addCustomSuffix("AB/canary")

        let ua = provider.userAgentString()
        #expect(ua.contains("StaffBow/2.4.0"))
        #expect(ua.contains("Build/418"))
        #expect(ua.contains("Network/4G"))
        #expect(ua.contains("iOS/"))
        #expect(ua.contains("iOSBuild/"))
        #expect(!BlazeUserAgentProvider.osBuildVersion().isEmpty)
        #expect(ua.contains("Region/IN"))
        #expect(ua.contains("Device/iPhone17,1"))
        #expect(ua.contains("BlazeClient/1"))
        #expect(ua.contains("AB/canary"))
    }

    @Test("Supports runtime host switching and per-request hostOverride")
    func dynamicHostSwitching() async throws {
        let hostA = "host-a-\(UUID().uuidString).blaze.test"
        let hostB = "host-b-\(UUID().uuidString).blaze.test"
        let hostC = "host-c-\(UUID().uuidString).blaze.test"
        defer {
            MockURLProtocol.unregister(host: hostA)
            MockURLProtocol.unregister(host: hostB)
            MockURLProtocol.unregister(host: hostC)
        }

        for host in [hostA, hostB, hostC] {
            MockURLProtocol.register(host: host) { req in
                let data = try JSONEncoder().encode(PingResponse(host: req.url?.host ?? ""))
                let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (res, data)
            }
        }

        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(hostA)/api")!,
                enableInterceptorLogging: false,
                protocolClasses: [MockURLProtocol.self]
            ),
            startNetworkMonitor: false
        )

        let res1 = try await client.request(AnyBlazeRequest<PingResponse>(path: "/ping"))
        #expect(res1.host == hostA)

        // Per-request override without mutating client's host
        let resOverride = try await client.request(
            AnyBlazeRequest<PingResponse>(path: "/ping", hostOverride: hostC)
        )
        #expect(resOverride.host == hostC)
        #expect(client.currentBaseURL.host == hostA)

        // Runtime client host switch
        try client.updateHost(hostB)
        let res2 = try await client.request(AnyBlazeRequest<PingResponse>(path: "/ping"))
        #expect(res2.host == hostB)
    }
}
