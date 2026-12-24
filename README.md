<div align="center">

# Blaze

**A Swift 6, strict-concurrency networking, streaming, and CDN media SDK for iOS 17+.**

[![Swift 6.0](https://img.shields.io/badge/Swift-6.0-orange.svg)](https://swift.org)
[![Platforms](https://img.shields.io/badge/Platforms-iOS%2017%2B-blue.svg)](https://developer.apple.com/ios/)
[![Strict Concurrency](https://img.shields.io/badge/Concurrency-Strict-brightgreen.svg)](https://docs.swift.org/swift-book/documentation/the-swift-programming-language/concurrency/)
[![License](https://img.shields.io/badge/License-MIT-lightgrey.svg)](LICENSE)

[30-Second Quick Start](#quick-start) • [Architecture](#architecture) • [API Client](#core-api-client) • [Streaming & WebSockets](#streaming-downloads-sse--websockets) • [CDN & Prefetching](#cdn-media-layer--prefetching) • [Testing](#testing--mocking)

</div>

---

Blaze separates your **REST / Streaming / WebSocket traffic** ([`BlazeClient`](Sources/Blaze/Core/Client/BlazeClient.swift), [`BlazeWebSocketClient`](Sources/Blaze/Streaming/WebSocket/BlazeWebSocketClient.swift)) from your **Nuke-backed CDN media pipeline** ([`BlazeCDNClient`](Sources/Blaze/CDN/BlazeCDNClient.swift), [`BlazeImage`](Sources/Blaze/CDN/UI/BlazeImageView.swift), [`BlazeMediaPrefetchManager`](Sources/Blaze/CDN/BlazeMediaPrefetcher.swift)). Caching, encryption at rest, retries, Brotli, HTTP/3, circuit breaking, rate limiting, metrics, and OOM purging are opt-in and configurable through segregated protocols. ZippyJSON decoding is enabled by default; the CDN pipeline includes the AVIF decoder and prefers AVIF on iOS 18+ and WebP on earlier supported iOS versions.

---

## v1.5.0 — Released

- Harden absolute-URL validation, including non-empty HTTP(S) hosts and compatibility with custom query-building options.
- Make debouncing absolute URLs deterministic and isolate streamed-byte accounting, decompression limits, and Retry-After dispatch reservations.
- Refund unsent rate-limiter and retry-dispatch reservations after cooldown, cancellation, deadlines, or breaker rejection, preventing permit and quota leaks.
- Preserve response-callback registration around 429 handling and harden streaming overflow and decompression-finalize behavior.

Released as [Git tag 1.5.0](https://github.com/jaindiv26/Blaze/releases/tag/1.5.0) through Swift Package Manager. See [CHANGELOG.md](CHANGELOG.md) and [the 1.5.0 release notes](Releases/1.5.0.md). The earlier 1.4.0 release remains documented in [its release notes](Releases/1.4.0.md) and [validation JSON](Releases/1.4.0-validation.json).

---

## Design Scope & Intentional Non-Goals

Blaze makes two intentional architectural choices by design:

- **Strictly iOS-Only (`iOS 17+`):** Blaze is purpose-built exclusively for iOS (`UIKit`, `CoreTelephony`, iOS `UIApplication` background `URLSession` lifecycle, and iOS `SwiftUI`). Supporting macOS, tvOS, watchOS, visionOS, or Linux is an **explicit non-goal**, keeping the SDK lean, free of cross-platform `#if canImport` shims, and tightly tuned for iOS memory and network characteristics.
- **No Built-In SSL Pinning:** Blaze **intentionally does not include or enable built-in SSL/certificate pinning** (`sslPinningEnabled == false`). TLS validation is delegated to the iOS operating system trust store (ATS + system root CAs) to avoid production outages from certificate rotation and pin expiry. Callers needing custom per-session `URLSession` authentication challenges can supply an explicit `authenticationChallengeHandler` closure on `BlazeConfiguration` or `BlazeCDNConfiguration`.

---

## Feature Matrix

| Pillar | What Blaze Gives You | Jump To |
| :--- | :--- | :--- |
| **Strict Isolation** | Per-request headers and separate API/CDN sessions; isolate backend authentication with separate clients | [Headers & Builders](#requests-headers-queries--compression) |
| **SOLID & Default-Off** | Protocol-segregated `BlazeClientConfiguring` / `BlazeCDNClientConfiguring` + DIP testability | [Configuration](#configuration--architecture) |
| **Auth & Coalescing** | Single-flight `401` token refresh, request adaptation, and identical `GET` flight sharing | [Auth & Cancellation](#auth-coalescing-cancellation--debouncing) |
| **Encrypted Caching** | RAM + Disk LRU API cache with `ETag` (`304`), `cacheScope`, and optional AES-GCM encryption | [Caching & Errors](#two-tier-encrypted-caching--error-decoding) |
| **Resilience** | Exponential backoff + `Retry-After`, per-host circuit breaker, rate limiter, cross-origin scrubbing | [Resilience & Routing](#resilience--runtime-routing) |
| **Real-Time & Transfers** | Disk-streamed multipart uploads, resumable/background downloads, SSE (`Last-Event-ID`), WebSockets | [Streaming & WS](#streaming-downloads-sse--websockets) |
| **CDN & SwiftUI Media** | Auto pixel-bucketed `BlazeImage` (`AVIF` iOS 18+ / `WebP`), GIF, zero-RAM `avc1` MP4, MP3, PDF | [CDN Media](#cdn-media-layer--prefetching) |
| **OOM & Telemetry** | Automatic RAM cache purge on memory pressure + DNS/TCP/TLS/TTFB/HTTP3/render metrics | [Observability](#observability--privacy) · [OOM](#automatic-oom-purging) |

---

## Installation

Add **Blaze** in Xcode (**File → Add Package Dependencies…**) or in `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/jaindiv26/Blaze.git", from: "1.5.0")
],
targets: [
    .target(
        name: "YourApp",
        dependencies: [.product(name: "Blaze", package: "Blaze")]
    )
]
```

> **Requirements:** Swift 6.0+ · iOS 17.0+ · Zero SSL pinning (`sslPinningEnabled == false`).

---

## Quick Start

Go from zero to strongly-typed networking and pixel-bucketed SwiftUI CDN images in a few lines:

```swift
import Blaze
import SwiftUI

// 1. Minimal client (only baseURL required — all optional features start OFF)
struct APIConfig: BlazeClientConfiguring {
    let baseURL = URL(string: "https://api.example.com")!
}
let api = BlazeClient(configuration: APIConfig())

// 2. Define a typed endpoint
struct User: Decodable, Sendable {
    let id: String
    let name: String
}

struct FetchUser: BlazeRequest {
    typealias Response = User
    let id: String
    let method: BlazeHTTPMethod = .get
    var path: String { "/v1/users/\(id)" }
}

// 3. Call with async/await (response metadata or unwrapped model)
let response = try await api.send(FetchUser(id: "42"))
let user: User = try await api.request(FetchUser(id: "42"))

// 4. Ad-hoc one-liner with 204 No Content
_ = try await api.send(AnyBlazeRequest<BlazeEmptyResponse>(
    method: .post,
    path: "/v1/ping",
    idempotencyKey: UUID().uuidString
))

// 5. Drop-in SwiftUI CDN Image (auto displayScale pixel bucketing + AVIF/WebP + OOM reload)
let cdn = BlazeCDNClient(configuration: BlazeCDNConfiguration(
    baseURL: URL(string: "https://cdn.example.com")!,
    bucketPolicy: .default
))

struct ProfileAvatar: View {
    var body: some View {
        BlazeImage(client: cdn, path: "/avatars/42.png") {
            ProgressView()
        }
        .frame(width: 64, height: 64)
        .clipShape(Circle())
    }
}
```

---

## Architecture

```mermaid
flowchart LR
    Req["BlazeRequest / CDN Request"] --> Build["Headers + QueryBuilder + Encoders + Brotli"]
    Build --> Flight["Debouncer / In-Flight Coalescer"]
    Flight --> Cache{"Two-Tier Cache / Nuke Cache"}
    Cache -- "Fresh Hit" --> Out["BlazeResponse + Metrics"]
    Cache -- "Miss / Stale / 304" --> Guard["CircuitBreaker + RateLimiter"]
    Guard --> Exec["BlazeResilientExecutor (Adapters + Retries + Single-Flight 401)"]
    Exec --> Wire["Isolated URLSession / BlazeNetworkTransport"]
    Wire --> Decode["Brotli Decode + JSON / ZippyJSON / Media"]
    Decode --> Out
    Exec -.-> Obs["BlazeMetricTracker + Redacted BlazeNetworkLogger"]
```

---

## Core API Client

### Configuration & Architecture

Configure transport essentials (`baseURL`, headers, timeouts, priority, redirect policy) with `BlazeConfiguration`, or compose a custom configuration with `BlazeClientConfiguring`. ZippyJSON decoding is enabled by default in Debug and Release; caching, retries, compression, and the other resilience/telemetry options shown below remain opt-in:

```swift
import Blaze
import CryptoKit

let prodConfig = BlazeConfiguration(
    baseURL: URL(string: "https://api.example.com")!,
    commonHeaders: ["X-App-Platform": "iOS"],
    enableBrotliCompression: true,                 // Accept-Encoding & response br decoding
    enableZippyJSON: true,                         // Enabled by default in Debug and Release; false selects Foundation
    jsonDecodingOptions: BlazeJSONDecodingOptions(
        keyDecodingStrategy: .convertFromSnakeCase,
        dateDecodingStrategy: .iso8601
    ),
    enableMetricsTracking: true,
    enableInterceptorLogging: true,                // Logs URL/status/timings only — never bodies
    enableExponentialBackoffRetry: true,
    enableNetworkAutoRetry: true,
    enableGlobalUserAgent: true,
    enableHTTP3: true,
    enableRequestCoalescing: true,
    responseCacheMemoryLimitBytes: 16 * 1024 * 1024,
    enablePersistentResponseCache: true,
    responseCacheDiskLimitBytes: 50 * 1024 * 1024,
    cacheEncryptionKey: SymmetricKey(size: .bits256), // Optional AES-GCM encryption at rest
    enableAutomaticMemoryWarningPurge: true,
    redirectPolicy: .followSameHostOnly,
    circuitBreakerPolicy: BlazeCircuitBreakerPolicy(failureThreshold: 5, cooldownDuration: 30),
    rateLimiterPolicy: BlazeRateLimiterPolicy(maxConcurrentRequestsPerHost: 6, maxRequestsPerWindow: 30, windowDuration: 1.0),
    captureBackendErrorBody: true,
    requestAdapters: [AuthTokenAdapter()],
    authRefreshHandler: AuthSessionRefresher(),
    logOutputs: [BlazeOSLogOutput(subsystem: "com.example.app", category: "Network")],
    metricSinks: [AnalyticsMetricSink()]
)

// Pass `startNetworkMonitor: true` if dynamic User-Agent network-type detection is enabled
let apiClient = BlazeClient(configuration: prodConfig, startNetworkMonitor: true)
```

<details>
<summary><strong>Explore: Segregated Configuration Protocols (ISP) & Custom Injection (DIP)</strong></summary>

`BlazeClientConfiguring` composes 11 opt-in capability protocols (`BlazeBaseConfiguring`, `BlazeTransportProtocolConfiguring`, `BlazeCompressionConfiguring`, `BlazeDecodingConfiguring`, `BlazeRetryConfiguring`, `BlazeCachingConfiguring`, `BlazeResilienceConfiguring`, `BlazeAuthConfiguring`, `BlazeObservabilityConfiguring`, `BlazeUserAgentConfiguring`, `BlazeBackgroundSessionConfiguring`). Similarly, `BlazeCDNClientConfiguring` composes 10 CDN-specific protocols.

You can also swap core engine components via `BlazeClient.init`:

```swift
let customClient = BlazeClient(
    configuration: APIConfig(),
    jsonDecoder: CustomJSONDecoder(),       // conforms to BlazeJSONDecoding
    compressor: CustomBrotliCompressor(), // conforms to BlazePayloadCompressing
    responseCache: CustomResponseCache(), // conforms to BlazeAPIResponseCaching
    circuitBreaker: customBreaker,        // conforms to BlazeCircuitBreaking
    rateLimiter: customLimiter,           // conforms to BlazeRateLimiting
    metricsTracker: customTracker,        // conforms to BlazeMetricsTracking
    transport: customTransport            // conforms to BlazeNetworkTransport
)
```

</details>

---

### Requests, Headers, Queries & Compression

- **Safe Retry Rules:** `BlazeHTTPMethod` retries idempotent verbs (`.get`, `.head`, `.put`, `.delete`, `.options`) automatically and skips `.post`/`.patch` unless an `idempotencyKey` (or `allowsRetry = true`) is provided.
- **Injection-Safe Headers (`BlazeHeaders`):** Case-insensitive value type isolated per request; strips `\r`, `\n`, and `\0` automatically.
- **Deterministic Queries (`BlazeQueryBuilder`):** Drops empty/whitespace values, escapes `+`, sorts query items alphabetically for maximum cache hits.
- **Brotli Codec (`BlazeBrotliCodec`):** Compresses outbound bodies (`compressBody: true`) and enforces `defaultMaxDecompressedSize` (64 MB) decompression-bomb protection.

```swift
var headers: BlazeHeaders = ["X-Trace-Id": UUID().uuidString]
headers.set("Accept", value: "application/vnd.api+json") // replaces case-insensitively
headers.add("X-Flag", value: "a")                      // appends multi-value header
headers.add("X-Flag", value: "b")

let query = BlazeQueryBuilder()
    .addingPathComponent("v2")
    .adding("q", "swift actors+async")
    .adding("unused", "   ") // dropped automatically
    .setting("limit", "25")

// JSON object tree + outbound Brotli compression
let eventReq = AnyBlazeRequest<BlazeEmptyResponse>(
    method: .post,
    path: "/events",
    headers: headers,
    query: query,
    body: .jsonObject(["event": .string("open"), "ms": .int(120)]),
    compressBody: true
)
```

<details>
<summary><strong>Explore: Form-URLEncoded, Multipart Uploads & Custom Encoders</strong></summary>

```swift
// 1. URL-encoded form submission
let loginReq = AnyBlazeRequest<AuthTokens>(
    method: .post,
    path: "/oauth/token",
    contentType: .formURLEncoded,
    body: .formFields([("grant_type", "refresh_token"), ("refresh_token", token)])
)

// 2. Multipart form-data (streamed from disk via client.upload without loading files into RAM)
let uploadReq = AnyBlazeRequest<UploadReceipt>(
    method: .post,
    path: "/v1/attachments",
    contentType: .multipartFormData(),
    body: .multipartParts([
        BlazeMultipartPart(name: "caption", data: Data("Diagram".utf8)),
        BlazeMultipartPart(name: "file", filename: "diagram.png", mimeType: "image/png", fileURL: imageURL)
    ])
)

// 3. Custom BlazeBodyEncoder (e.g. MessagePack / Protobuf / XML)
struct MessagePackEncoder: BlazeBodyEncoder {
    let contentTypeHeader = "application/msgpack"
    func encode(_ body: BlazeRequestBody) throws -> Data {
        guard case .data(let raw) = body else {
            throw BlazeError.encodingFailed("Expected binary payload.")
        }
        return raw
    }
}

let binaryReq = AnyBlazeRequest<BlazeEmptyResponse>(
    method: .post,
    path: "/v1/telemetry",
    contentType: .custom(encoder: MessagePackEncoder()),
    body: .data(packedBytes)
)
```

</details>

---

### Auth, Coalescing, Cancellation & Debouncing

1. **Adapters & Single-Flight `401` Refresh:** Concurrent `401 Unauthorized` responses coalesce onto a single `refreshCredentials()` task, then replay all queued callers cleanly.
2. **In-Flight Coalescing (`enableRequestCoalescing: true`):** Concurrent identical `GET` requests share one network task; cancelling one caller leaves other callers alive, and only cancels the upstream task if *all* callers cancel.
3. **Cancellation Handles & Debouncing:** Cancel by `handle.cancel()`, `cancelRequest(id:)`, `cancelRequests(withKey:)`, or `cancelAllRequests()`, or collapse search keystrokes via `sendDebounced(...)`. Debounce keys default to `cancellationKey`, then method plus absolute URL for absolute-URL requests, or method plus path for regular requests.

```swift
// Search-as-you-type: superseded keystrokes fail cleanly with BlazeError.cancelled
func search(_ queryText: String) {
    Task {
        let req = AnyBlazeRequest<[SearchResult]>(
            path: "/v1/search",
            query: BlazeQueryBuilder().adding("q", queryText),
            cancellationKey: "search-bar"
        )
        do {
            let results = try await apiClient.sendDebounced(
                req,
                key: "search-bar",
                duration: .milliseconds(300),
                cancelInFlight: true
            )
            render(results.value)
        } catch BlazeError.cancelled { /* superseded */ }
    }
}
```

<details>
<summary><strong>Explore: AuthAdapter, Single-Flight 401 Refresher & Enqueue Progress</strong></summary>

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
        try await TokenStore.shared.refreshAccessToken()
    }
}

// Track live transfer progress and cancel anytime
let handle = apiClient.enqueue(AnyBlazeRequest<[Item]>(path: "/v1/items", cancellationKey: "feed"))
Task {
    for await p in handle.progress { print("\(Int(p.fractionCompleted * 100))%") }
}
// handle.cancel()  |  await apiClient.cancelRequests(withKey: "feed")  |  await apiClient.cancelAllRequests()
let response = try await handle.value
```

</details>

---

### Two-Tier Encrypted Caching & Error Decoding

Persist API responses across cold launches and OOM RAM purges (`enablePersistentResponseCache: true`), optionally encrypted with CryptoKit AES-GCM (`cacheEncryptionKey`) and isolated per account (`cacheScope`), and safely decode structured non-2xx backend errors without leaking payloads to logs:

```swift
// Cache hit if younger than 60s, scoped per signed-in user
let feed = try await apiClient.request(AnyBlazeRequest<[FeedItem]>(
    path: "/v1/feed",
    cachePolicy: .returnCacheDataElseLoad(maxAge: 60),
    cacheScope: currentUserID
))

// Conditional ETag revalidation (sends If-None-Match, reuses cached body on 304 Not Modified)
let config = try await apiClient.request(AnyBlazeRequest<RemoteConfig>(
    path: "/v1/config",
    cachePolicy: .revalidateETag
))

// Structured backend error decoding
struct APIErrorEnvelope: Decodable { let code: String; let message: String }

do {
    _ = try await apiClient.send(submitOrderRequest)
} catch let error as BlazeError {
    if let apiError = error.decodeBackendError(as: APIErrorEnvelope.self) {
        showAlert(title: apiError.code, message: apiError.message)
    } else {
        print("Error: \(error.errorType.rawValue) status=\(error.statusCode ?? -1)")
    }
}
```

---

### Resilience & Runtime Routing

- **Cross-Origin Redirect Protection:** `BlazeRedirectPolicy.followAll` automatically strips `Authorization`, `Cookie`, and `Proxy-Authorization` headers on cross-origin hops; `.followSameHostOnly` and `.deny` restrict hops further.
- **Retry & Congestion Control:** Exponential backoff honors `Retry-After` (seconds or RFC 9110 dates); `BlazeCircuitBreaker` fails fast with `BlazeError.circuitBreakerOpen(host:)`; `BlazeRateLimiter` bounds concurrent and sliding-window calls per host.
- **Runtime Failover & Connectivity:** Swap hosts atomically or observe live reachability via `BlazeConnectivityMonitor`.

```swift
// Global failover or staging switch at runtime
try apiClient.updateHost("api-eu.example.com")
apiClient.updateBaseURL(URL(string: "https://staging-api.example.com")!)

// Per-request edge override without mutating shared baseURL
let ping = AnyBlazeRequest<BlazeEmptyResponse>(method: .head, path: "/health", hostOverride: "edge-ap.example.com")

// Live reachability stream
let connectivity = BlazeConnectivityMonitor()
Task {
    for await status in connectivity.updates() {
        print("connected=\(status.isConnected) via \(status.interfaceType.rawValue)")
    }
}
```

---

## Transport Compatibility (v1.5.0)

Import `Foundation` and `Blaze`. For typed requests, configure a client and send an absolute URL as shown below:

```swift
import Foundation
import Blaze

struct Report: Decodable, Sendable {
    let id: String
}

let configuration = BlazeConfiguration(
    baseURL: URL(string: "https://reports.example.com")!,
    enableZippyJSON: false,
    redirectPolicy: .deny
)
let client = BlazeClient(
    configuration: configuration,
    retryAfterCoordinator: BlazeRetryAfterCoordinator()
)
let opaqueURL = URL(string: "https://reports.example.com/report?z=%2F&empty=&z=2")!
let request = AnyBlazeRequest<Report>(
    path: "",
    allowsRetry: false,
    absoluteURL: opaqueURL,
    captureResponseBody: true
)
let response = try await client.send(request)
let report = response.value
let sourceBytes = response.rawData
```

An `absoluteURL` bypasses query rebuilding; do not combine it with path, query, host, base-URL, or credential overrides. It must contain a non-empty host and use HTTP or HTTPS. Client authentication adapters and policies still apply. Use separate clients for unrelated backends. `captureResponseBody` is opt-in and `rawData` contains decoded-source bytes, not necessarily compressed wire bytes; retention also applies to cached, 304, and coalesced responses.

For a separate binary-download backend, deny redirects and request identity encoding if preserving compressed bytes matters:

```swift
let downloadConfiguration = BlazeConfiguration(
    baseURL: URL(string: "https://downloads.example.com")!,
    redirectPolicy: .deny
)
let downloadClient = BlazeClient(configuration: downloadConfiguration)
let downloadURL = URL(string: "https://downloads.example.com/archive.bin")!
let download = AnyBlazeRequest<Data>(
    path: "",
    headers: ["Accept-Encoding": "identity"],
    allowsRetry: false,
    streamDecompressionEnabled: false,
    absoluteURL: downloadURL
)
var downloadedByteCount = 0
for try await chunk in downloadClient.streamBytes(
    download,
    maximumBytes: 50_000_000
) {
    downloadedByteCount += chunk.count
    // A real download can forward each chunk to a file or application-owned sink.
}
```

`streamBytes` can deliver response metadata through its optional `onResponse` callback before chunks, including for empty or rejected responses and each retry. The synchronous callback runs on the session delegate queue and receives unsanitized headers; keep it brief and avoid logging sensitive headers. Capture only `Sendable`-safe values and synchronize any shared state. The successful-body cap is the tighter of the per-call and client caps and applies while receiving and decompressing; the error-body cap is separate. A zero cap allows an empty body; negative caps are invalid. Disabling Blaze decompression does not guarantee compressed wire bytes because URLSession may decompress independently; the server must honor `Accept-Encoding: identity` for that request.

Inject a `BlazeRetryAfterCoordinator` with `BlazeClient(configuration:retryAfterCoordinator:)` to let HTTP 429 `Retry-After` responses delay later requests to the same origin (scheme, normalized host, and effective port). Share an instance only across clients that should share cooldowns. Cooldown deadlines use monotonic time, are cancellable, and are never shortened. They do not cancel in-flight requests, enable retries, or reserve idle permits. Requests recheck the cooldown after acquiring a rate-limiter permit so a 429 received during queueing is honored. Pagination, callable envelopes, schema validation, signing, and cache-account scoping remain application responsibilities.

## Streaming, Downloads, SSE & WebSockets

Stream large uploads straight from disk, pause/resume downloads with opaque `resumeData`, consume `text/event-stream` (`Last-Event-ID` auto-reconnect), or connect with the actor-isolated [`BlazeWebSocketClient`](Sources/Blaze/Streaming/WebSocket/BlazeWebSocketClient.swift):

```swift
// 1. Disk-streamed multipart upload (zero whole-file RAM buffering)
let upload = apiClient.upload(multipartUploadRequest)
let receipt = try await upload.value
// Call `apiClient.cleanupStaleTemporaryUploadFiles()` on launch to reap orphaned crash temp files

// 2. Pause & resume large file downloads
let download = apiClient.download(fileRequest, to: destinationURL)
let resumeData = await download.cancelProducingResumeData()
let resumed = apiClient.download(fileRequest, to: destinationURL, resumeData: resumeData)
let saved = try await resumed.value

// 3. Server-Sent Events (LLM token streams, live tickers) with Last-Event-ID auto-reconnect
for try await event in apiClient.streamSSE(sseRequest, autoReconnect: true, maxReconnectAttempts: 5) {
    print("[\(event.event ?? "message")] \(event.data)")
}

// 4. WebSocket client (heartbeat pings + offline buffer + 401 refresh on reconnect)
let socket = BlazeWebSocketClient(configuration: BlazeWebSocketConfiguration(
    url: URL(string: "wss://realtime.example.com/ws")!,
    pingInterval: 20,
    autoReconnect: true,
    waitForConnectivityBeforeReconnect: true,
    requestAdapters: [AuthTokenAdapter()],
    authRefreshHandler: AuthSessionRefresher()
))
await socket.connect()
try await socket.sendJSON(ChatPing())
for try await msg in await socket.messages() { print(msg) }
```

<details>
<summary><strong>Explore: Background URLSession Wiring (`AppDelegate`)</strong></summary>

Configure `backgroundSessionIdentifier` (and optional `sharedContainerIdentifier` / `onBackgroundDownloadCompleted`) on `BlazeConfiguration`, then forward system wakeups in `AppDelegate`:

```swift
func application(
    _ application: UIApplication,
    handleEventsForBackgroundURLSession identifier: String,
    completionHandler: @escaping () -> Void
) {
    if identifier == apiClient.configuration.backgroundSessionIdentifier {
        apiClient.handleBackgroundSessionEvents(completionHandler: completionHandler)
    }
}
```

</details>

---

## Observability & Privacy

- **Zero Body Logging:** `BlazeNetworkLogger` records **only** method, query-redacted URL (`token`, `api_key`, `secret`, `password`, etc.), outcome, `errorType`, status code, and stage timings.
- **Full Transport Telemetry:** `BlazeAPIMetric` breaks down `initTimeMs`, `networkTimeMs`, `parsingTimeMs`, `renderingTimeMs`, `retryCount`, and `BlazeTransportMetrics` (`h3`/`h2`, DNS, TCP, TLS, TTFB, wire bytes).
- **Dynamic `User-Agent`:** Inject custom runtime metadata (`addToken` / `addCustomSuffix`) alongside live network-type tokens (`WiFi`, `5G`, `4G`).

```swift
// Custom metric sink + UI render timing
struct AnalyticsMetricSink: BlazeMetricSink {
    func didRecord(_ metric: BlazeAPIMetric) async {
        print("[\(metric.method.rawValue) \(metric.path)] proto=\(metric.transport?.networkProtocolName ?? "-") total=\(metric.totalTimeMs)ms")
    }
}

let response = try await apiClient.send(FetchUser(id: "42"))
await apiClient.measureRender(requestID: response.requestID) {
    renderProfile(response.value)
}

// Stream all completed metrics directly from the default tracker
if let tracker = apiClient.metrics as? BlazeMetricTracker {
    Task {
        for await metric in await tracker.metricsStream() { print(metric) }
    }
}
```

---

## CDN Media Layer & Prefetching

`BlazeCDNClient` owns an **isolated** `URLSession` (`urlCache = nil`, zero cookie/header sharing with `BlazeClient`), a Nuke `ImagePipeline` + `DataCache`, disk-streamed binary delivery for MP4/MP3/Documents, and shares `BlazeResilientExecutor` for retries, adapters, `401` refresh, and metrics:

```swift
let cdn = BlazeCDNClient(configuration: BlazeCDNConfiguration(
    baseURL: URL(string: "https://cdn.example.com")!,
    headers: ["X-CDN-Tenant": "staffbow"], // Strictly isolated from API headers
    bucketPolicy: .default,                // Snaps dimensions into [120, 240, 360, 480, 720, 1080, 1440]
    defaultCachePolicy: .returnCacheDataElseLoad(maxAge: nil),
    cacheKeyProvider: { url in
        // Strip signed query params (?sig=...&exp=...) so cache entries stay stable
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false)
        c?.queryItems = c?.queryItems?.filter { $0.name != "sig" && $0.name != "exp" }
        return c?.url?.absoluteString ?? url.absoluteString
    },
    memoryCacheSizeLimitBytes: 64 * 1024 * 1024,
    diskCacheSizeLimitBytes: 250 * 1024 * 1024,
    enableAutomaticMemoryWarningPurge: true
))
```

```swift
// Programmatic Images (AVIF on iOS 18+, WebP < iOS 18), GIFs, Zero-RAM H.264 MP4s, MP3 & PDFs
let img = try await cdn.loadImage(BlazeCDNImageRequest(path: "/cover.png", targetPixelSize: CGSize(width: 320, height: 320)))
let gif = try await cdn.loadGIF(path: "/stickers/wave.gif")
let mp4 = try await cdn.loadMP4(BlazeMP4AssetRequest(path: "/clips/intro.mp4", loadDataIntoMemory: false)) // stream via mp4.avAsset
let pdf = try await cdn.loadDocument(BlazeDocumentRequest(path: "/docs/guide.pdf", documentType: .pdf, loadDataIntoMemory: false))

// App-Launch (disk-only, background priority) & Action-Triggered Prefetching
await BlazeMediaPrefetchManager.shared.configure(with: cdn)
await BlazeMediaPrefetchManager.shared.registerAppLaunchAssets([
    .image(BlazeCDNImageRequest(path: "/brand/logo", targetPixelSize: CGSize(width: 240, height: 240))),
    .mp3(BlazeMP3AssetRequest(path: "/sfx/chime.mp3", loadDataIntoMemory: false))
])
await BlazeMediaPrefetchManager.shared.registerAction("open_chat", assets: [
    .gif(path: "/stickers/wave.gif"),
    .document(BlazeDocumentRequest(path: "/docs/welcome.pdf", documentType: .pdf, loadDataIntoMemory: false))
])

BlazeMediaPrefetchManager.shared.scheduleAppLaunchPrefetch()
BlazeMediaPrefetchManager.shared.scheduleActionPrefetch(for: "open_chat")
```

---

## Automatic OOM Purging

When `enableAutomaticMemoryWarningPurge: true` is opted into, Blaze observes `UIApplication.didReceiveMemoryWarningNotification` and kernel `DispatchSource` memory-pressure events (`.warning` / `.critical`) to drop RAM while keeping disk caches intact:

| Layer | Purged Immediately on OOM / Manual Purge | Preserved on Disk |
| :--- | :--- | :--- |
| **API (`BlazeClient`)** | In-memory `BlazeResponseCache`, metric history | `BlazeAPIDiskCache` (`enablePersistentResponseCache`) |
| **CDN (`BlazeCDNClient`)** | Nuke `ImageCache`, active `ImagePrefetcher`, metric history, offscreen `BlazeImage` bitmaps | Nuke `DataCache` & disk-cached `.mp4` / `.mp3` / `.pdf` files |

```swift
apiClient.purgeInMemoryAssets(reason: .manual)
cdnClient.purgeInMemoryAssets(reason: .manual)
```

---

## Testing & Mocking

Use pure-Swift [`BlazeNetworkTransport`](Sources/Blaze/Core/Configuration/BlazeAbstractions.swift) injection for parallel, zero-global-state unit tests—or `protocolClasses` (`[MockURLProtocol.self]`) when exercising the full `URLSession` stack:

```swift
// Option 1: Pure-Swift `BlazeNetworkTransport` mock (concurrency-safe, no global URLProtocol)
struct StubTransport: BlazeNetworkTransport {
    let stub: @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)

    func executeDataTask(
        _ urlRequest: URLRequest,
        priority: BlazeExecutionPriority,
        progressHandler: @escaping @Sendable (BlazeTransferProgress) -> Void
    ) async throws -> (data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?) {
        let (data, response) = try stub(urlRequest)
        return (data, response, nil)
    }
}

let stubClient = BlazeClient(
    configuration: APIConfig(),
    transport: StubTransport { req in
        (Data(#"{"id":"42","name":"Maya"}"#.utf8),
         HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
)

// Option 2: `URLProtocol` stubbing on BlazeConfiguration or BlazeCDNConfiguration
let urlProtocolClient = BlazeClient(
    configuration: BlazeConfiguration(
        baseURL: URL(string: "https://mock.blaze.test")!,
        protocolClasses: [MockURLProtocol.self]
    )
)
```

---

## License

Blaze is released under the MIT License. See [LICENSE](LICENSE) for details.
