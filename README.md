# Blaze

A Swift 6, strict-concurrency networking, streaming, and CDN media package for **iOS 17+**.

Blaze combines an isolated REST/streaming/WebSocket API client (`BlazeClient`, `BlazeWebSocketClient`) with an isolated, Nuke-backed CDN media pipeline (`BlazeCDNClient`, `BlazeImage`, `BlazeMediaPrefetchManager`)—built for high throughput, zero header bleed, zero body logging, zero SSL pinning, and automatic OOM memory purging.

---

## Table of Contents

- [Installation](#installation)
- [1. Client Setup & Central Configuration](#1-client-setup--central-configuration)
- [2. Strongly-Typed Requests, Empty Responses & Ad-Hoc Calls](#2-strongly-typed-requests-empty-responses--ad-hoc-calls)
- [3. Headers, Query Builder, Content Types & Brotli Compression](#3-headers-query-builder-content-types--brotli-compression)
- [4. Request Adaptation, Single-Flight 401 Auth Refresh & Coalescing](#4-request-adaptation-single-flight-401-auth-refresh--coalescing)
- [5. Explicit Request Cancellation, Progress & Debouncing](#5-explicit-request-cancellation-progress--debouncing)
- [6. Two-Tier API Caching (RAM + Disk) & Backend Error Decoding](#6-two-tier-api-caching-ram--disk--backend-error-decoding)
- [7. Resilience: Redirects, Retries, Circuit Breaker, Rate Limiting & Host Switching](#7-resilience-redirects-retries-circuit-breaker-rate-limiting--host-switching)
- [8. Lifecycle Metrics, Sanitized Interceptors & Dynamic User-Agent](#8-lifecycle-metrics-sanitized-interceptors--dynamic-user-agent)
- [9. Streaming Uploads, Resumable Downloads, SSE & WebSockets](#9-streaming-uploads-resumable-downloads-sse--websockets)
- [10. CDN Media Layer (`BlazeCDNClient` & `BlazeImage`)](#10-cdn-media-layer-blazecdnclient--blazeimage)
- [11. App-Launch & Action-Triggered Media Prefetching](#11-app-launch--action-triggered-media-prefetching)
- [12. Automatic OOM / Low-Memory Purging](#12-automatic-oom--low-memory-purging)
- [13. Testing & Mocking (`protocolClasses`)](#13-testing--mocking-protocolclasses)

---

## Installation

Add **Blaze** to your `Package.swift` (or via Xcode **Package Dependencies**):

```swift
dependencies: [
    .package(url: "https://github.com/jaindiv26/Blaze.git", from: "1.3.0")
],
targets: [
    .target(
        name: "YourApp",
        dependencies: [
            .product(name: "Blaze", package: "Blaze")
        ]
    )
]
```

> **Requirements:** Swift 6.0+, iOS 17.0+ (macOS 14+ supported for shared SwiftPM tests).

---

## 1. Client Setup & Central Configuration

Blaze follows **Interface Segregation (ISP)** and **default-off opt-in configuration**:
- Only basic HTTP transport (`baseURL`, headers, timeouts, priority, redirect policy) is active by default.
- All optional capabilities—Brotli compression, HTTP/3, retries, caching, OOM memory purging, metrics, interceptor logging, global `User-Agent`, circuit breaking, rate limiting, request coalescing, and backend error body capture—default to **OFF** (`false` / `nil` / `0` / `.networkOnly`) until explicitly enabled.
- **JSON Parser Default:** Uses `Foundation.JSONDecoder` (`useZippyJSON == false`) in `#if DEBUG` builds for readable diagnostics, and `ZippyJSONDecoder` (`useZippyJSON == true`) in `#else` (production/release) builds by default.

### Protocol-Driven Configuration (`BlazeClientConfiguring`) & Dependency Inversion

Conform lightweight custom config types directly to `BlazeClientConfiguring` (composed from `BlazeBaseConfiguring`, `BlazeTransportProtocolConfiguring`, `BlazeCompressionConfiguring`, `BlazeDecodingConfiguring`, `BlazeRetryConfiguring`, `BlazeCachingConfiguring`, `BlazeResilienceConfiguring`, `BlazeAuthConfiguring`, `BlazeObservabilityConfiguring`, `BlazeUserAgentConfiguring`, and `BlazeBackgroundSessionConfiguring`)—or use the concrete `BlazeConfiguration` struct:

```swift
// Minimal protocol-driven setup (only baseURL required; optional features stay OFF)
struct MinimalAPIConfig: BlazeClientConfiguring {
    let baseURL = URL(string: "https://api.example.com")!
}
let minimalClient = BlazeClient(configuration: MinimalAPIConfig())

// Custom abstractions via Dependency Inversion (DIP)
let customClient = BlazeClient(
    configuration: MinimalAPIConfig(),
    jsonDecoder: CustomJSONDecoder(),
    compressor: CustomBrotliCompressor(),
    responseCache: CustomResponseCache(),
    circuitBreaker: customBreaker,
    rateLimiter: customLimiter,
    metricsTracker: customTracker
)
```

Or opt into specific capabilities via `BlazeConfiguration`:

```swift
import Blaze
import Foundation

let config = BlazeConfiguration(
    baseURL: URL(string: "https://api.example.com")!,
    commonHeaders: [
        "X-App-Platform": "iOS",
        "Accept-Language": "en-US"
    ],
    enableBrotliCompression: true,
    enableRequestBodyCompression: false,
    enableZippyJSON: true,
    jsonDecodingOptions: BlazeJSONDecodingOptions(
        keyDecodingStrategy: .convertFromSnakeCase,
        dateDecodingStrategy: .iso8601
    ),
    enableMetricsTracking: true,
    enableInterceptorLogging: true,
    redactedQueryParameters: ["token", "api_key", "secret"],
    enableExponentialBackoffRetry: true,
    exponentialBackoffPolicy: .default,
    enableNetworkAutoRetry: true,
    networkRetryPolicy: .default,
    enableGlobalUserAgent: true,
    enableHTTP3: true,
    enableRequestCoalescing: true,
    defaultDebounceInterval: .milliseconds(300),
    defaultCachePolicy: .networkOnly,
    responseCacheMemoryLimitBytes: 16 * 1024 * 1024,
    enablePersistentResponseCache: true,
    responseCacheDiskLimitBytes: 50 * 1024 * 1024,
    responseCacheNamespace: "prod-api",
    enableAutomaticMemoryWarningPurge: true,
    redirectPolicy: .followSameHostOnly,
    circuitBreakerPolicy: BlazeCircuitBreakerPolicy(failureThreshold: 5, cooldownDuration: 30),
    rateLimiterPolicy: BlazeRateLimiterPolicy(maxConcurrentRequestsPerHost: 6, maxRequestsPerWindow: 30, windowDuration: 1.0),
    captureBackendErrorBody: true,
    defaultPriority: .utility,
    requestTimeout: 30,
    resourceTimeout: 60,
    requestAdapters: [AuthTokenAdapter()],
    authRefreshHandler: AuthSessionRefresher(),
    logOutputs: [BlazeOSLogOutput(subsystem: "com.example.app", category: "Network")]
)

let apiClient = BlazeClient(configuration: config)
```

> **TLS Guarantee:** Blaze performs standard OS TLS validation with **no SSL pinning** (`config.sslPinningEnabled == false`).

---

## 2. Strongly-Typed Requests, Empty Responses & Ad-Hoc Calls

Define endpoints cleanly by conforming to `BlazeRequest`, or build quick one-offs with `AnyBlazeRequest`:

```swift
struct UserProfile: Decodable, Sendable {
    let id: String
    let displayName: String
    let createdAt: Date
}

struct FetchProfileRequest: BlazeRequest {
    typealias Response = UserProfile

    let userID: String
    let method: BlazeHTTPMethod = .get
    var path: String { "/v1/users/\(userID)" }
    var executionPriority: BlazeExecutionPriority? { .userInitiated }
    var cachePolicy: BlazeAPICachePolicy? { .revalidateETag }
}

// Get full response metadata (status code, headers, requestID, lifecycle metrics)
let response: BlazeResponse<UserProfile> = try await apiClient.send(
    FetchProfileRequest(userID: "u_42")
)
print("User: \(response.value.displayName), status: \(response.statusCode)")

// Or unwrap the decoded model directly
let profile: UserProfile = try await apiClient.request(
    FetchProfileRequest(userID: "u_42")
)
```

### Non-Idempotent `POST` with `Idempotency-Key` & `204 No Content`

`BlazeHTTPMethod` automatically enables safe retries for idempotent methods (`.get`, `.head`, `.put`, `.delete`, `.options`) and disables retries for `.post`/`.patch` unless an `idempotencyKey` (or `allowsRetry = true`) is provided. Use `BlazeEmptyResponse` for `204 No Content`, `205`, or `HEAD` endpoints:

```swift
struct CreateMessagePayload: Encodable, Sendable {
    let chatID: String
    let text: String
}

let sendReq = AnyBlazeRequest<BlazeEmptyResponse>(
    method: .post,
    path: "/v1/messages",
    body: .encodable(CreateMessagePayload(chatID: "c_1", text: "Hello!")),
    idempotencyKey: UUID().uuidString // Safely allows automatic retries on 5xx / timeout
)

let ack = try await apiClient.send(sendReq)
print("Sent with status \(ack.statusCode)") // 204
```

---

## 3. Headers, Query Builder, Content Types & Brotli Compression

### Isolated Multi-Value Headers (`BlazeHeaders`)

Headers are immutable value types merged per request—mutating headers on one request never leaks into `commonHeaders` or sibling requests:

```swift
var headers: BlazeHeaders = [
    "X-Trace-Id": UUID().uuidString
]
headers.set("Accept", value: "application/vnd.api+json") // Replaces existing key (case-insensitive)
headers.add("X-Feature-Flag", value: "liquid-glass")      // Appends repeated header values
headers.add("X-Feature-Flag", value: "stream-v2")
```

### Fluent Query Builder (`BlazeQueryBuilder`)

Automatically drops empty/whitespace key-value pairs, escapes `+` cleanly, and sorts query parameters alphabetically for deterministic cache keys:

```swift
let query = BlazeQueryBuilder()
    .addingPathComponent("v2")
    .addingPathComponent("search")
    .adding("q", "swift concurrency+actors")
    .adding("empty", "   ")          // Automatically dropped
    .adding("limit", 25)
    .setting("sort", "recent")

// -> /v2/search/items?limit=25&q=swift%20concurrency%2Bactors&sort=recent
let req = AnyBlazeRequest<[String]>(
    method: .get,
    path: "/items",
    query: query
)
```

### Content Types & Outbound Brotli Compression

Blaze supports JSON, untyped JSON object trees, URL-encoded forms, streaming multipart uploads, plain text, binary octets, and custom `BlazeBodyEncoder` implementations—plus per-request outbound Brotli (`Content-Encoding: br`):

```swift
// 1. Untyped JSON object tree with outbound Brotli body compression
let jsonTreeReq = AnyBlazeRequest<BlazeEmptyResponse>(
    method: .post,
    path: "/v1/telemetry",
    contentType: .json,
    body: .jsonObject([
        "event": .string("screen_view"),
        "durationMs": .int(142),
        "coldStart": .bool(false)
    ]),
    compressBody: true
)

// 2. URL-encoded form submission
let formReq = AnyBlazeRequest<AuthTokens>(
    method: .post,
    path: "/oauth/token",
    contentType: .formURLEncoded,
    body: .formFields([
        ("grant_type", "refresh_token"),
        ("refresh_token", savedRefreshToken)
    ])
)

// 3. Multipart form-data mixing JSON metadata and a disk file URL
let multipartReq = AnyBlazeRequest<UploadReceipt>(
    method: .post,
    path: "/v1/attachments",
    contentType: .multipartFormData(),
    body: .multipartParts([
        BlazeMultipartPart(name: "caption", data: Data("Architecture diagram".utf8)),
        BlazeMultipartPart(name: "file", filename: "diagram.png", mimeType: "image/png", fileURL: localImageURL)
    ])
)

// 4. Custom BlazeBodyEncoder (e.g., XML or MessagePack)
struct MessagePackEncoder: BlazeBodyEncoder {
    let contentTypeHeader = "application/msgpack"
    func encode(_ body: BlazeRequestBody) throws -> Data {
        guard case .data(let raw) = body else {
            throw BlazeError.encodingFailed("Expected binary MessagePack payload.")
        }
        return raw
    }
}

let customReq = AnyBlazeRequest<BlazeEmptyResponse>(
    method: .post,
    path: "/v1/binary-events",
    contentType: .custom(encoder: MessagePackEncoder()),
    body: .data(packedBytes)
)
```

You can also call `BlazeBrotliCodec.compress(_:)` / `BlazeBrotliCodec.decompress(_:)` directly when working with custom binary payloads.

---

## 4. Request Adaptation, Single-Flight 401 Auth Refresh & Coalescing

`BlazeRequestAdapter` injects fresh headers or signatures before every attempt, while `BlazeAuthRefreshHandler` ensures concurrent `401 Unauthorized` responses trigger **exactly one** token refresh before replaying every waiting caller:

```swift
final class AuthTokenAdapter: BlazeRequestAdapter, @unchecked Sendable {
    func adapt(_ urlRequest: URLRequest, context: BlazeAdapterContext) async throws -> URLRequest {
        var req = urlRequest
        if let token = await TokenStore.shared.accessToken {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        req.setValue(context.requestID.uuidString, forHTTPHeaderField: "X-Request-ID")
        return req
    }
}

final class AuthSessionRefresher: BlazeAuthRefreshHandler, @unchecked Sendable {
    func shouldAttemptRefresh(statusCode: Int, headers: BlazeHeaders, attempt: Int) -> Bool {
        statusCode == 401 && attempt == 0
    }

    func refreshCredentials() async throws {
        // Concurrent 401 failures automatically coalesce onto this single task
        try await TokenStore.shared.refreshAccessToken()
    }
}
```

When `enableRequestCoalescing: true` is set on `BlazeConfiguration`, identical concurrent `GET` requests share a single underlying network flight automatically.

---

## 5. Explicit Request Cancellation, Progress & Debouncing

### Cancellable Request Handles & Transfer Progress

Use `client.enqueue(_:)` to track progress, cancel by handle, cancel by `requestID`, cancel a group via `cancellationKey`, or cancel all active requests:

```swift
let handle = apiClient.enqueue(
    AnyBlazeRequest<[SearchResult]>(
        method: .get,
        path: "/v1/search",
        query: BlazeQueryBuilder().adding("q", "swift"),
        cancellationKey: "user-search"
    )
)

// Observe incremental byte progress
Task {
    for await progress in handle.progress {
        print("Progress: \(Int(progress.fractionCompleted * 100))%")
    }
}

// Cancel individually, by key, or globally:
handle.cancel()
// OR: apiClient.cancelRequest(id: handle.requestID)
// OR: await apiClient.cancelRequests(withKey: "user-search")
// OR: await apiClient.cancelAllRequests()

do {
    let response = try await handle.value
    print(response.value)
} catch BlazeError.cancelled {
    print("Search was superseded or cancelled.")
}
```

### Search-as-You-Type Debouncing (`sendDebounced`)

Collapses rapid bursts within a configurable `Duration`; superseded callers fail cleanly with `BlazeError.cancelled`, and only the final request hits the network:

```swift
func onSearchTextChanged(_ queryText: String) {
    Task {
        let req = AnyBlazeRequest<[SearchResult]>(
            method: .get,
            path: "/v1/search",
            query: BlazeQueryBuilder().adding("q", queryText),
            cancellationKey: "search-bar"
        )
        do {
            let response = try await apiClient.sendDebounced(
                req,
                key: "search-bar",
                duration: .milliseconds(300),
                cancelInFlight: true
            )
            updateUI(response.value)
        } catch BlazeError.cancelled {
            // Expected for superseded keystrokes
        }
    }
}
```

---

## 6. Two-Tier API Caching (RAM + Disk) & Backend Error Decoding

### API Caching (`BlazeAPICachePolicy`)

Enable `enablePersistentResponseCache: true` in `BlazeConfiguration` so cached API responses persist across cold launches and survive OOM RAM purges:

```swift
// Serve RAM cache (or disk cache after OOM/restart) if younger than 60s
let feedReq = AnyBlazeRequest<[FeedItem]>(
    method: .get,
    path: "/v1/feed",
    cachePolicy: .returnCacheDataElseLoad(maxAge: 60)
)

// Conditional ETag revalidation: sends If-None-Match and reuses cached payload on HTTP 304
let configReq = AnyBlazeRequest<RemoteConfig>(
    method: .get,
    path: "/v1/remote-config",
    cachePolicy: .revalidateETag
)

let feed = try await apiClient.request(feedReq)
```

### Structured Backend Error Decoding

When the server returns a non-2xx JSON error payload, `BlazeError.backendFailure` keeps the raw bytes strictly out of logs while letting callers decode them safely:

```swift
struct APIErrorEnvelope: Decodable {
    let code: String
    let message: String
}

do {
    _ = try await apiClient.send(submitOrderRequest)
} catch let error as BlazeError {
    if let serverError = error.decodeBackendError(as: APIErrorEnvelope.self) {
        showAlert(title: serverError.code, message: serverError.message)
    } else {
        print("Failed (\(error.errorType.rawValue)), status=\(error.statusCode ?? -1)")
    }
}
```

---

## 7. Resilience: Redirects, Retries, Circuit Breaker, Rate Limiting & Host Switching

### Policy & Connectivity Monitoring

- **Redirect Policies (`BlazeRedirectPolicy`)**: `.followAll`, `.followSameHostOnly`, `.deny`
- **Exponential Backoff (`BlazeExponentialBackoffPolicy`)**: Retries retryable `5xx`/`429`/`408` status codes with jitter and honors `Retry-After` headers (seconds or RFC 9110 HTTP-date).
- **Network Auto-Retry (`BlazeNetworkRetryPolicy`)**: Retries transient `URLError`s and can wait on `NWPathMonitor` when `.notConnectedToInternet` occurs.
- **Circuit Breaker (`BlazeCircuitBreakerPolicy`)**: Opens per host after consecutive failures and fails fast with `BlazeError.circuitBreakerOpen(host:)` until `cooldownDuration` elapses.
- **Rate Limiter (`BlazeRateLimiterPolicy`)**: Caps simultaneous in-flight requests and sliding-window request dispatch rate per host.

Monitor live reachability changes anywhere in your app with `BlazeConnectivityMonitor`:

```swift
let connectivity = BlazeConnectivityMonitor()

Task {
    for await status in connectivity.updates() {
        print("Connected=\(status.isConnected), interface=\(status.interfaceType.rawValue), constrained=\(status.isConstrained)")
    }
}
```

### Runtime Host & Base URL Switching

Switch regions, failover hosts, or staging environments atomically at runtime (or override per request):

```swift
// Global runtime switch
try apiClient.updateHost("api-eu.example.com")
// Or swap scheme + base URL completely
apiClient.updateBaseURL(URL(string: "https://staging-api.example.com")!)

// Per-request override without changing the global base URL
let regionalPing = AnyBlazeRequest<BlazeEmptyResponse>(
    method: .head,
    path: "/health",
    hostOverride: "edge-ap-south.example.com"
)
```

---

## 8. Lifecycle Metrics, Sanitized Interceptors & Dynamic User-Agent

### Metrics Tracking & UI Render Timing

Every `BlazeResponse` exposes its `BlazeAPIMetric` (`initTimeMs`, `networkTimeMs`, `parsingTimeMs`, `renderingTimeMs`, `retryCount`, and `BlazeTransportMetrics` with HTTP protocol `h3`/`h2`, DNS, TCP, TLS, TTFB, and wire bytes). You can also stream all metrics or measure SwiftUI/UIKit render latency:

```swift
// Stream all completed API & CDN metrics
Task {
    for await metric in await apiClient.metrics.metricsStream() {
        print("[\(metric.method.rawValue) \(metric.path)] net=\(metric.networkTimeMs)ms parse=\(metric.parsingTimeMs)ms proto=\(metric.transport?.networkProtocolName ?? "unknown")")
    }
}

// Measure and attach UI rendering latency back onto the request's metric
let response = try await apiClient.send(FetchProfileRequest(userID: "u_42"))
await apiClient.measureRender(requestID: response.requestID) {
    renderProfileView(with: response.value)
}
```

### Privacy-First Interceptor Logging & Custom Sinks

`BlazeNetworkLogger` logs **only** method, sanitized URL (redacting query keys like `token`, `api_key`, `secret`), outcome (`SUCCESS`/`FAILURE`), `errorType`, HTTP status code, and timings—**never request or response bodies**. Attach custom `BlazeInterceptor` or `BlazeLogOutput` handlers:

```swift
struct AnalyticsLogOutput: BlazeLogOutput {
    func write(_ entry: BlazeNetworkLogEntry) async {
        print(entry.formattedMessage)
    }
}
```

### Dynamic Global `User-Agent`

Blaze monitors `NWPathMonitor` / `CoreTelephony` (`WiFi`, `5G`, `4G`, `3G`, `2G`) to maintain an always-current `User-Agent` header, and lets you inject custom device/locale tokens at runtime:

```swift
// Requires `enableGlobalUserAgent: true` (or non-nil `userAgentConfiguration`)
apiClient.userAgentProvider?.addToken(key: "Device", value: "iPhone17,1")
apiClient.userAgentProvider?.addCustomSuffix("Scale/3.0")
```

---

## 9. Streaming Uploads, Resumable Downloads, SSE & WebSockets

### Memory-Safe Disk-to-Socket Multipart Uploads (`client.upload`)

Streams large files or multipart payloads directly from disk via `URLSession.uploadTask(with:fromFile:)` without buffering whole files in RAM:

```swift
let uploadReq = AnyBlazeRequest<UploadReceipt>(
    method: .post,
    path: "/v1/videos/upload",
    contentType: .multipartFormData(),
    body: .multipartParts([
        BlazeMultipartPart(name: "title", data: Data("Demo Clip".utf8)),
        BlazeMultipartPart(name: "video", filename: "clip.mp4", mimeType: "video/mp4", fileURL: videoFileURL)
    ]),
    executionPriority: .background
)

let uploadHandle = apiClient.upload(uploadReq)
Task {
    for await progress in uploadHandle.progress {
        print("Uploaded \(Int(progress.fractionCompleted * 100))%")
    }
}
let receipt = try await uploadHandle.value
```

### Resumable File Downloads & Background Sessions (`client.download`)

```swift
let downloadReq = AnyBlazeRequest<BlazeEmptyResponse>(
    method: .get,
    path: "/v1/exports/archive.zip"
)

let downloadHandle = apiClient.download(downloadReq, to: destinationFileURL)

// Pause cleanly and capture opaque resumeData
let resumeData = await downloadHandle.cancelProducingResumeData()

// Resume later from where it left off
let resumedHandle = apiClient.download(downloadReq, to: destinationFileURL, resumeData: resumeData)
let result = try await resumedHandle.value
print("Saved to \(result.fileURL.path)")

// Forward iOS AppDelegate background URLSession events when using `backgroundSessionIdentifier`
apiClient.handleBackgroundSessionEvents(completionHandler: systemCompletionHandler)
```

### Chunked Byte Streams & Server-Sent Events (`streamBytes` / `streamSSE`)

```swift
// Raw chunked byte stream
let streamReq = AnyBlazeRequest<Data>(method: .get, path: "/v1/logs/tail")
for try await chunk in apiClient.streamBytes(streamReq) {
    print("Received \(chunk.count) bytes")
}

// Server-Sent Events (text/event-stream) — ideal for LLM token streaming or live feeds
let sseReq = AnyBlazeRequest<Data>(
    method: .post,
    path: "/v1/ai/chat/stream",
    body: .jsonObject(["prompt": .string("Explain Swift actors")])
)
for try await event in apiClient.streamSSE(sseReq) {
    print("[\(event.event ?? "message") #\(event.id ?? "-")] \(event.data)")
}
```

### WebSockets (`BlazeWebSocketClient`)

Actor-isolated WebSocket client with heartbeat pings, `BlazeRequestAdapter` & single-flight `401` `authRefreshHandler` on every reconnect, and connectivity-aware exponential backoff:

```swift
let wsConfig = BlazeWebSocketConfiguration(
    url: URL(string: "wss://realtime.example.com/v1/ws")!,
    subprotocols: ["chat.v1"],
    pingInterval: 20,
    autoReconnect: true,
    maxReconnectAttempts: 5,
    waitForConnectivityBeforeReconnect: true,
    requestAdapters: [AuthTokenAdapter()],
    authRefreshHandler: AuthSessionRefresher()
)

let socket = BlazeWebSocketClient(configuration: wsConfig)
await socket.connect()

Task {
    for try await message in await socket.messages() {
        switch message {
        case .text(let jsonText):
            print("WS text:", jsonText)
        case .data(let binary):
            print("WS binary bytes:", binary.count)
        }
    }
}

struct ChatPing: Encodable { let type = "ping" }
try await socket.sendJSON(ChatPing())
try await socket.send(text: "Hello WebSocket!")
await socket.disconnect()
```

---

## 10. CDN Media Layer (`BlazeCDNClient` & `BlazeImage`)

`BlazeCDNClient` is **completely isolated** from `BlazeClient`—configured via `BlazeCDNClientConfiguring` (or `BlazeCDNConfiguration`) with optional caching, bucketing, HTTP/3, retries, metrics, User-Agent, and OOM purging all OFF by default. It maintains its own `URLSession` (`urlCache = nil` to avoid double disk caching alongside Nuke's `DataCache`), isolated CDN-only headers, and shares the unified resilience engine for adapters, `401` refresh, retries, and LRU disk cache eviction.

```swift
let cdnConfig = BlazeCDNConfiguration(
    baseURL: URL(string: "https://cdn.example.com")!,
    headers: ["X-CDN-Tenant": "staffbow"], // Strictly isolated from API headers
    bucketPolicy: BlazeImageBucketPolicy(
        buckets: [120, 240, 360, 480, 720, 1080, 1440],
        defaultQuality: 82
    ),
    defaultCachePolicy: .returnCacheDataElseLoad(maxAge: nil),
    diskCacheNamespace: "media-prod",
    memoryCacheSizeLimitBytes: 64 * 1024 * 1024,
    diskCacheSizeLimitBytes: 250 * 1024 * 1024,
    enableAutomaticMemoryWarningPurge: true
)

let cdnClient = BlazeCDNClient(configuration: cdnConfig)
```

### SwiftUI `BlazeImage` (Auto Pixel-Bucketing, AVIF/WebP & OOM Reload)

`BlazeImage` reads its exact rendered frame × `@Environment(\.displayScale)`, snaps into the nearest CDN width/height bucket, negotiates **`AVIF` on iOS 18+** (or **`WebP` below iOS 18**), releases offscreen bitmaps automatically on OOM warnings, and reloads seamlessly from disk when scrolling back on screen:

```swift
import Blaze
import SwiftUI

struct AvatarRow: View {
    let cdn: BlazeCDNClient

    var body: some View {
        BlazeImage(client: cdn, path: "/avatars/maya.png") {
            ProgressView()
        }
        .frame(width: 64, height: 64)
        .clipShape(Circle())
    }
}
```

### Programmatic Images, Animated GIFs, Zero-RAM MP4 (`avc1`), MP3 & Documents

```swift
// 1. Programmatic CDN Image (AVIF on iOS 18+, WebP < iOS 18, bucketed to 360px)
let imgResult = try await cdnClient.loadImage(
    BlazeCDNImageRequest(
        path: "/photos/cover",
        targetPixelSize: CGSize(width: 320, height: 320),
        priority: .userInitiated
    )
)
print("Loaded format=\(imgResult.selectedFormat.rawValue), bucketW=\(imgResult.bucketedSize.width ?? 0)")

// 2. Animated GIF via Nuke
let gifResult = try await cdnClient.loadGIF(path: "/stickers/celebrate.gif")
// Use gifResult.gifData with your GIF renderer, or gifResult.previewImage as a still frame

// 3. MP4 Video (H.264 / avc1) streamed directly to disk via URLSessionDownloadTask
//    Set loadDataIntoMemory: false for zero-RAM playback via AVPlayer(url:) or avAsset
let mp4Result = try await cdnClient.loadMP4(
    BlazeMP4AssetRequest(
        path: "/clips/intro.mp4",
        cachePolicy: .returnCacheDataElseLoad(maxAge: 3600),
        loadDataIntoMemory: false
    )
)
let playerItem = AVPlayerItem(asset: mp4Result.avAsset)
print("H.264 verified: \(mp4Result.usesH264Codec), cached at: \(mp4Result.localURL?.path ?? "-")")

// 4. MP3 Audio (disk-streamed, ETag revalidation)
let mp3Result = try await cdnClient.loadMP3(
    BlazeMP3AssetRequest(
        path: "/audio/voice_note.mp3",
        cachePolicy: .revalidateETag,
        loadDataIntoMemory: false
    )
)

// 5. PDF / Office Documents (pdf, txt, csv, json, doc, docx, xls, xlsx, ppt, pptx, zip, custom)
let pdfResult = try await cdnClient.loadDocument(
    BlazeDocumentRequest(
        path: "/docs/handbook.pdf",
        documentType: .pdf,
        cachePolicy: .revalidateETag,
        loadDataIntoMemory: false
    )
)
// Pass pdfResult.localURL directly to PDFKit / QuickLook without loading bytes into RAM
```

---

## 11. App-Launch & Action-Triggered Media Prefetching

Register launch assets (warmed to `.diskCache` at `.background` priority to avoid launch RAM spikes) and contextual action assets (warmed on user navigation):

```swift
@main
struct StaffBowApp: App {
    let cdnClient: BlazeCDNClient

    init() {
        let cdn = BlazeCDNClient(
            configuration: BlazeCDNConfiguration(baseURL: URL(string: "https://cdn.example.com")!)
        )
        self.cdnClient = cdn

        Task {
            let prefetcher = BlazeMediaPrefetchManager.shared
            await prefetcher.configure(with: cdn)
            await prefetcher.registerAppLaunchAssets([
                .image(BlazeCDNImageRequest(path: "/brand/logo", targetPixelSize: CGSize(width: 240, height: 240))),
                .mp3(BlazeMP3AssetRequest(path: "/sfx/chime.mp3", loadDataIntoMemory: false))
            ])
            await prefetcher.registerAction("open_chat_list", assets: [
                .image(BlazeCDNImageRequest(path: "/avatars/u1", targetPixelSize: CGSize(width: 120, height: 120))),
                .gif(path: "/stickers/wave.gif"),
                .document(BlazeDocumentRequest(path: "/docs/welcome.pdf", documentType: .pdf, loadDataIntoMemory: false))
            ])
            await prefetcher.runAppLaunchPrefetch()
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .onAppear {
                    // Fire-and-forget nonisolated helper for UI actions
                    BlazeMediaPrefetchManager.shared.scheduleActionPrefetch(for: "open_chat_list")
                }
        }
    }
}
```

---

## 12. Automatic OOM / Low-Memory Purging

When `enableAutomaticMemoryWarningPurge` is enabled (`true`, opt-in), both `BlazeClient` and `BlazeCDNClient` listen to `UIApplication.didReceiveMemoryWarningNotification` and kernel `DispatchSource` memory pressure events (`.warning` and `.critical`):

| Layer | Purged Immediately on OOM / Manual Purge | Preserved on Disk |
|---|---|---|
| **API (`BlazeClient`)** | In-memory `BlazeResponseCache`, `URLCache`, metric history | `BlazeAPIDiskCache` (`enablePersistentResponseCache`) |
| **CDN (`BlazeCDNClient`)** | Nuke `ImageCache`, active `ImagePrefetcher`, `URLCache`, metric history, offscreen `BlazeImage` bitmaps | Nuke `DataCache` & disk-cached `.mp4`/`.mp3`/`.pdf` files |

You can also trigger or observe purges manually:

```swift
// Manually free all in-memory caches while keeping disk caches intact
apiClient.purgeInMemoryAssets(reason: .manual)
cdnClient.purgeInMemoryAssets(reason: .manual)

// Observe purges anywhere (BlazeImage does this automatically for offscreen bitmaps)
NotificationCenter.default.addObserver(
    forName: BlazeCDNClient.didPurgeMemoryNotification,
    object: cdnClient,
    queue: .main
) { note in
    print("CDN purged RAM caches, reason:", note.userInfo?["reason"] ?? "unknown")
}
```

---

## 13. Testing & Mocking (`protocolClasses`)

Both `BlazeConfiguration` and `BlazeCDNConfiguration` expose `protocolClasses` so unit and UI tests can inject custom `URLProtocol` stubs without touching live servers:

```swift
let testConfig = BlazeConfiguration(
    baseURL: URL(string: "https://mock.blaze.test")!,
    enableMetricsTracking: true,
    enableInterceptorLogging: false,
    protocolClasses: [MockURLProtocol.self]
)

let testClient = BlazeClient(configuration: testConfig, startNetworkMonitor: false)
```

---

## License

Blaze is released under the MIT License. See [LICENSE](LICENSE) for details.
