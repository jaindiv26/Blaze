import Foundation

/// Typed API response returned by `BlazeClient`.
public struct BlazeResponse<Value: Sendable>: Sendable {
    public let requestID: UUID
    public let value: Value
    public let statusCode: Int
    public let headers: BlazeHeaders
    public let url: URL?
    /// Metric snapshot recorded for this request (`nil` when `enableMetricsTracking == false`).
    public let metric: BlazeAPIMetric?

    public init(
        requestID: UUID,
        value: Value,
        statusCode: Int,
        headers: BlazeHeaders,
        url: URL?,
        metric: BlazeAPIMetric?
    ) {
        self.requestID = requestID
        self.value = value
        self.statusCode = statusCode
        self.headers = headers
        self.url = url
        self.metric = metric
    }
}
