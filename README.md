# Blaze

A Swift 6, strict-concurrency networking and CDN media package for iOS 17+.

## Capabilities

- **Swift 6 Concurrency**: Strict `Sendable` types, `async`/`await`, background & priority-based execution (`BlazeExecutionPriority`).
- **Explicit Request Cancellation**:
  - Enqueue requests via `client.enqueue(_:)` to receive a `BlazeRequestHandle` with `.cancel()`, `.requestID`, `.cancellationKey`, and `AsyncStream<BlazeTransferProgress>`
  - Cancel individually (`client.cancelRequest(id:)`), by group key (`client.cancelRequests(withKey:)`), via structured Swift `Task` cancellation, or globally (`client.cancelAllRequests()`)
- **API Request Debouncing (`sendDebounced` / `BlazeDebouncer`)**:
  - Collapse rapid bursts (e.g., search-as-you-type) into a single network call after the configured `Duration` (`defaultDebounceInterval` or per-request `debounceInterval`)
  - Optionally cancel superseded in-flight executions; superseded callers cleanly fail with `BlazeError.cancelled`
- **Feature-Toggleable Initializer**: Toggle Brotli decompression, `ZippyJSON`, metrics tracking, interceptor logging, exponential backoff retry, network auto-retry, HTTP/3, `GET` request coalescing, and global User-Agent via `BlazeConfiguration`.
- **Protocol-Based Requests (`BlazeRequest`)**:
  - `GET`, `POST`, `PATCH`, `DELETE` (`BlazeHTTPMethod`, enforcing body-free `GET` requests)
  - Strictly isolated common + per-request headers (`BlazeHeaders`) — zero cross-request header bleed
  - Per-request content types (`json`, `formURLEncoded`, `multipartFormData` with in-memory `Data` or file-URL parts, `plainText`, `octetStream`, or custom `BlazeBodyEncoder`)
  - Fluent `BlazeQueryBuilder` preserving `baseURL` paths/query items, escaping `+` as `%2B`, sorting alphabetically, and stripping empty key/value pairs
- **Request Adaptation, Single-Flight Auth Refresh & Coalescing**:
  - Async `BlazeRequestAdapter` middleware for dynamic token/signature injection
  - Single-flight `BlazeAuthRefreshHandler` coalescing concurrent `401` failures into one refresh call before replaying
  - Toggleable `enableRequestCoalescing` deduplicating identical concurrent `GET` requests
- **Safe Brotli Response Compression & ZippyJSON Parsing**:
  - Native `Compression` (`Algorithm.brotli`) streaming decompression guarded via `URLSessionTaskMetrics` against CFNetwork double-decompression
  - Toggleable `ZippyJSONDecoder` with seamless fallback to `Foundation.JSONDecoder`
- **Resilient Retries & Connectivity Wait**:
  - Exponential backoff with jitter & numeric + RFC 9110 HTTP-date `Retry-After` parsing
  - Automatic retry for transient `URLError` failures with optional `NWPathMonitor` wait for `.notConnectedToInternet`
- **Sanitized Interceptor Logging & Transport Metrics**:
  - Logs concise `SUCCESS` / `FAILURE` outcome, redacted query parameters (`REDACTED`), `BlazeErrorType`, and metrics — **never request/response bodies**
  - Tracks `initTimeMs`, `networkTimeMs`, `parsingTimeMs`, `renderingTimeMs`, and `BlazeTransportMetrics` (protocol, DNS, TCP, TLS, TTFB, wire bytes, redirects) via `BlazeMetricTracker` & `AsyncStream`
- **Dynamic Host Switching & Global User-Agent**:
  - Runtime baseURL/host switching + per-request `hostOverride` / `baseURLOverride`
  - Auto-assembled User-Agent (app version, build version, live network type `WiFi`/`5G`/`4G`/`3G`, iOS version & build, plus custom tokens)
  - HTTP/3 (`assumesHTTP3Capable`) with zero SSL pinning
- **Separate CDN Media Layer (`BlazeCDNClient`)**:
  - Dedicated `URLSession` (`urlCache = nil` to prevent duplicate disk writes) and isolated CDN headers
  - Powered by **Nuke**: automatic `AVIF` on iOS 18+ and `WebP` below iOS 18, CDN dimension bucketing, and sorted query params
  - Animated `.gif`, `.mp4` (H.264 / `avc1`), `.mp3`, `.pdf`, and extensible document types with `BlazeCDNCachePolicy` (`returnCacheDataElseLoad(maxAge:)`, `reloadIgnoringCache`, `revalidateETag` `304 Not Modified`)
  - Global `BlazeMediaPrefetchManager` for app-launch and action-triggered asset prefetching

## Usage Examples

### Cancellable Enqueue & Group Cancellation
```swift
let handle = client.enqueue(SearchRequest(query: "swift", cancellationKey: "search"))
Task {
    for await progress in handle.progress {
        print("Transfer: \(Int(progress.fractionCompleted * 100))%")
    }
}
// Cancel single request or entire group:
handle.cancel()
await client.cancelRequests(withKey: "search")
```

### API Request Debouncing
```swift
let response = try await client.sendDebounced(
    SearchRequest(query: searchText, cancellationKey: "global-search"),
    duration: .milliseconds(250)
)
```

## Installation

Add `Blaze` via Swift Package Manager (`Package.swift`):

```swift
dependencies: [
    .package(url: "https://github.com/jaindiv26/Blaze.git", from: "1.1.0")
]
```
