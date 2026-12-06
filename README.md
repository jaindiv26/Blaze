# Blaze

A Swift 6, strict-concurrency networking, streaming, and CDN media package for iOS 17+.

## Capabilities

- **Swift 6 Concurrency**: Strict `Sendable` types, `async`/`await`, background & priority-based execution (`BlazeExecutionPriority`).
- **Automatic OOM / Low-Memory Purging**:
  - `BlazeClient` and `BlazeCDNClient` observe `UIApplication.didReceiveMemoryWarningNotification` and kernel `DispatchSource` memory pressure events (`.warning` / `.critical`) to purge all in-memory assets (`ImageCache`, API `BlazeResponseCache`, `URLCache`, offscreen `BlazeImage` bitmaps, and active prefetchers) while preserving disk caches
  - Manual purging via `purgeInMemoryAssets(reason:)` and `didPurgeMemoryNotification`
- **Explicit Request Cancellation & Debouncing**:
  - Enqueue requests via `client.enqueue(_:)` to receive a `BlazeRequestHandle` with `.cancel()`, `.requestID`, `.cancellationKey`, and `AsyncStream<BlazeTransferProgress>`
  - `client.sendDebounced(_:)` collapses rapid bursts (e.g., search-as-you-type); superseded callers fail cleanly with `BlazeError.cancelled`
- **Protocol-Based Requests (`BlazeRequest`)**:
  - `GET`, `POST`, `PUT`, `PATCH`, `DELETE`, `HEAD`, `OPTIONS` (`BlazeHTTPMethod`, enforcing body-free `GET`/`HEAD` and idempotency-safe retry defaults with `idempotencyKey`)
  - Empty `204 No Content` / `205` / `HEAD` responses via `BlazeEmptyResponse`
  - Isolated common + multi-value per-request headers (`BlazeHeaders`) — zero cross-request header bleed
  - Content types (`json`, `formURLEncoded`, streaming disk `multipartFormData` / `fileURL`, `plainText`, `octetStream`, or custom `BlazeBodyEncoder`) + optional outbound Brotli body compression (`compressBody`)
  - Structured backend error payload decoding (`error.decodeBackendError(as:)`) without leaking bodies into logs
- **Caching, Redirect Policy, Circuit Breaker & Rate Limiting**:
  - Configurable in-memory `BlazeAPICachePolicy` (`.networkOnly`, `.returnCacheDataElseLoad(maxAge:)`, `.revalidateETag` `304`)
  - `BlazeRedirectPolicy` (`.followAll`, `.followSameHostOnly`, `.deny`)
  - Per-host `BlazeCircuitBreaker` and concurrency/sliding-window `BlazeRateLimiter`
  - Public `BlazeConnectivityMonitor` streaming live `NWPathMonitor` state transitions
- **Streaming, Resumable Downloads, SSE & WebSockets**:
  - Memory-safe disk-to-socket uploads (`client.upload(_:)`) and resumable file downloads (`client.download(_:to:resumeData:)`) + background session support
  - Chunked byte streams (`client.streamBytes(_:)`) and Server-Sent Events (`client.streamSSE(_:)`)
  - `BlazeWebSocketClient` actor with heartbeat pings and exponential reconnect backoff
- **Separate CDN Media Layer (`BlazeCDNClient` & `BlazeImage`)**:
  - Dedicated `URLSession` (`urlCache = nil`), isolated CDN headers, request adapters, `401` refresh, retries, and metrics via `BlazeNukeDataLoader`
  - Powered by **Nuke**: automatic `AVIF` on iOS 18+ and `WebP` below iOS 18, CDN dimension bucketing, sorted query params, and SwiftUI `BlazeImage` view
  - Animated `.gif`, `.mp4` (H.264 / `avc1`), `.mp3`, `.pdf`, and extensible document types with `BlazeCDNCachePolicy` and LRU disk cache eviction (`diskCacheSizeLimitBytes`)
  - Global `BlazeMediaPrefetchManager` for app-launch and action-triggered asset prefetching

## Usage Examples

### Cancellable Enqueue & Streaming SSE
```swift
let handle = client.enqueue(SearchRequest(query: "swift", cancellationKey: "search"))
Task {
    for await progress in handle.progress {
        print("Transfer: \(Int(progress.fractionCompleted * 100))%")
    }
}

for try await event in client.streamSSE(EventsRequest()) {
    print("SSE [\(event.event ?? "message")]: \(event.data)")
}
```

### SwiftUI CDN Image with Auto-Bucketing & OOM Purge
```swift
BlazeImage(client: cdnClient, path: "/avatars/maya") {
    ProgressView()
}
.frame(width: 64, height: 64)
.clipShape(Circle())
```

## Installation

Add `Blaze` via Swift Package Manager (`Package.swift`):

```swift
dependencies: [
    .package(url: "https://github.com/jaindiv26/Blaze.git", from: "1.2.0")
]
```
