# Blaze

A Swift 6, strict-concurrency networking and CDN media package for iOS 17+.

## Capabilities

- **Swift 6 Concurrency**: Strict `Sendable` types, `async`/`await`, background & priority-based execution (`BlazeExecutionPriority`).
- **Feature-Toggleable Initializer**: Toggle Brotli decompression, `ZippyJSON`, metrics tracking, interceptor logging, exponential backoff retry, network auto-retry, HTTP/3, and global User-Agent via `BlazeConfiguration`.
- **Protocol-Based Requests (`BlazeRequest`)**:
  - `GET`, `POST`, `PATCH`, `DELETE` (`BlazeHTTPMethod`)
  - Strictly isolated common + per-request headers (`BlazeHeaders`) — zero cross-request header bleed
  - Per-request content types (`json`, `formURLEncoded`, `multipartFormData`, `plainText`, `octetStream`, or any custom `BlazeBodyEncoder`)
  - Fluent `BlazeQueryBuilder` with deterministic alphabetical sorting and automatic empty key/value pair removal
- **Brotli Response Compression**: Native `Compression` framework (`Algorithm.brotli`) streaming decompression + `Accept-Encoding: br`.
- **ZippyJSON Parsing**: Toggleable ultra-fast `ZippyJSONDecoder` with seamless fallback to `Foundation.JSONDecoder`.
- **Resilient Retries**:
  - Exponential backoff with jitter & `Retry-After` support for backend HTTP status failures
  - Automatic retry for transient `URLError` network failures
- **Sanitized Interceptor Logging & Metrics**:
  - Logs concise `SUCCESS` / `FAILURE` outcome, `BlazeErrorType`, and lifecycle metrics — **never request/response bodies**
  - Tracks `initTimeMs`, `networkTimeMs`, `parsingTimeMs`, and `renderingTimeMs` via `BlazeMetricTracker` & `AsyncStream`
- **Dynamic Host Switching & Global User-Agent**:
  - Runtime baseURL/host switching + per-request `hostOverride`
  - Auto-assembled User-Agent (app version, build version, live network type `WiFi`/`5G`/`4G`/`3G`, iOS version & build, plus custom tokens)
  - HTTP/3 (`assumesHTTP3Capable`) with zero SSL pinning
- **Separate CDN Media Layer (`BlazeCDNClient`)**:
  - Dedicated `URLSession` and isolated CDN headers
  - Powered by **Nuke**: automatic `AVIF` on iOS 18+ and `WebP` below iOS 18, CDN dimension bucketing, and sorted query params
  - Animated `.gif`, `.mp4` (H.264 / `avc1`), `.mp3`, `.pdf`, and extensible document types
  - Global `BlazeMediaPrefetchManager` for app-launch and action-triggered asset prefetching

## Installation

Add `Blaze` via Swift Package Manager (`Package.swift`):

```swift
dependencies: [
    .package(url: "https://github.com/jaindiv26/Blaze.git", from: "1.0.0")
]
```
