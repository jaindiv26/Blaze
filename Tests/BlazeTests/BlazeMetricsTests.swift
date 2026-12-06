import Foundation
import Testing
@testable import Blaze

private struct MetricsModel: Codable, Sendable, Equatable {
    let ok: Bool
}

private actor CapturingMetricSink: BlazeMetricSink {
    var metrics: [BlazeAPIMetric] = []

    func didRecordMetric(_ metric: BlazeAPIMetric) async {
        metrics.append(metric)
    }
}

@Suite("Blaze API Lifecycle Metrics (Init, Network, Parsing, Rendering)")
struct BlazeMetricsTests {
    @Test("Tracks init, network, parsing, and rendering metrics when toggled ON")
    func metricsTrackingEnabled() async throws {
        let host = "metrics-on-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: host) }

        MockURLProtocol.register(host: host) { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (res, Data("{\"ok\":true}".utf8))
        }

        let sink = CapturingMetricSink()
        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableMetricsTracking: true,
                enableInterceptorLogging: false,
                protocolClasses: [MockURLProtocol.self],
                metricSinks: [sink]
            ),
            startNetworkMonitor: false
        )

        let response = try await client.send(AnyBlazeRequest<MetricsModel>(method: .get, path: "/metrics"))
        let metric = try #require(response.metric)
        #expect(metric.outcome == .success)
        #expect(metric.initTimeMs >= 0)
        #expect(metric.networkTimeMs >= 0)
        #expect(metric.parsingTimeMs >= 0)
        #expect(metric.renderingTimeMs == nil)

        // Attach UI rendering duration
        let renderedValue = await client.measureRender(requestID: response.requestID) {
            "Rendered View"
        }
        #expect(renderedValue == "Rendered View")

        let updated = try #require(await client.metrics.metric(for: response.requestID))
        #expect(updated.renderingTimeMs != nil)
        #expect((updated.renderingTimeMs ?? -1) >= 0)

        let sinkMetrics = await sink.metrics
        #expect(sinkMetrics.count == 2) // Initial completion + render update
        #expect(sinkMetrics.last?.renderingTimeMs != nil)
    }

    @Test("Disables metrics tracking completely when toggled OFF")
    func metricsTrackingDisabled() async throws {
        let host = "metrics-off-\(UUID().uuidString).blaze.test"
        defer { MockURLProtocol.unregister(host: host) }

        MockURLProtocol.register(host: host) { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (res, Data("{\"ok\":true}".utf8))
        }

        let sink = CapturingMetricSink()
        let client = BlazeClient(
            configuration: BlazeConfiguration(
                baseURL: URL(string: "https://\(host)")!,
                enableMetricsTracking: false,
                enableInterceptorLogging: false,
                protocolClasses: [MockURLProtocol.self],
                metricSinks: [sink]
            ),
            startNetworkMonitor: false
        )

        let response = try await client.send(AnyBlazeRequest<MetricsModel>(method: .get, path: "/no-metrics"))
        #expect(response.metric == nil)
        let recordedRender = await client.recordRenderingTime(requestID: response.requestID, durationMs: 4.5)
        #expect(recordedRender == nil)
        #expect(await client.metrics.allMetrics().isEmpty)
        #expect(await sink.metrics.isEmpty)
    }
}
