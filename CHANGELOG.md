# Changelog

## [1.5.0] — 2026-12-25

Released as the [`1.5.0` GitHub release](https://github.com/jaindiv26/Blaze/releases/tag/1.5.0), distributed through Swift Package Manager.

### Added

- Absolute-URL debouncing now keys a request by the HTTP method and complete absolute URL when no explicit `cancellationKey` or debounce key is supplied.
- Streaming dispatch and cooldown tests cover deadline bounds, unsent permit refunds, response-callback cancellation, and isolated debounce behavior.

### Fixed

- Absolute-URL validation now requires a non-empty host and permits compatible custom query-builder options without accepting conflicting path, host, base-URL, credential, or query overrides.
- Streaming byte totals use overflow-safe arithmetic, decompression size limits reject negative and overflow cases consistently, and unsupported encodings remain pass-through.
- Response metadata callbacks remain registered without racing 429 hook completion or callback cancellation.
- Retry-After dispatch waits do not occupy idle permits; a request rechecks the cooldown after limiter handoff.
- Queued concurrency permits and sliding-window reservations are released when cooldown rechecks, deadlines, cancellation, or circuit-breaker rejection occur before the network attempt starts.

### Upgrade notes

- Pin version `1.5.0` to adopt these transport and resilience fixes; consumers may continue using the released `1.4.0` baseline if they do not need them.
- Existing `BlazeRequest` conformers remain source compatible. Absolute URLs must use HTTP(S), omit credentials, and provide a non-empty host.
- Shared `BlazeRetryAfterCoordinator` behavior remains opt-in and origin-scoped. It does not enable retries or cancel requests already in flight.

### Validation

The GitHub Actions CI run was skipped for this release. No 1.5.0 CI result is claimed; the historical 1.4.0 validation applies only to 1.4.0.

## [1.4.0] — 2026-12-22

Released through the [Blaze repository](https://github.com/jaindiv26/Blaze) as Git tag `1.4.0` and a GitHub release, distributed by Swift Package Manager. There is no separate registry upload.

### Added

- `BlazeRequest.absoluteURL` and `AnyBlazeRequest.absoluteURL` use a complete HTTP(S) URL without rebuilding its query. Query order, duplicate keys, empty values, flags, and percent encodings are preserved. Conflicting path, query, host, and base-URL overrides, non-HTTP(S) URLs, and URL credentials are rejected.
- Opt-in `captureResponseBody` retains the bytes passed to the decoder in `BlazeResponse.rawData`, including live responses, cache hits, 304 revalidation, and coalesced followers. Capture defaults to off, and requests with different capture preferences do not coalesce together.
- `streamBytes(_:maximumBytes:onResponse:)` exposes the actual response URL, status, and header values before body chunks, including empty and rejected responses and each retry attempt.
- Per-call stream byte limits enforce the tighter of the per-call `maximumBytes` value and the configured client cap, while receiving successful response bytes and after Blaze decompression. Zero allows an empty body; negative limits are rejected. Backend errors retain their separate bounded capture policy.
- Optional `BlazeRetryAfterCoordinator` injection shares HTTP 429 `Retry-After` cooldowns across requests and clients. Cooldowns use scheme, normalized host, and effective port; waits are monotonic and cancellable, and concurrent responses cannot shorten an active deadline.

### Fixed

- WebSocket delegate callbacks keep the client alive until the event-chain lock is released, preventing a last-reference teardown race that could recursively acquire the lock in `deinit`. Callback captures remain weak to avoid retain cycles.
- Successful byte streams reject a missing HTTP response rather than reporting a fabricated HTTP 200.
- Cooldown waits do not occupy idle rate-limiter permits. A request rechecks the cooldown after limiter queue handoff to honor a 429 received while it was queued.
- Release-gate compiler warnings: removed redundant modifiers and unused-result syntax, clarified multipart switch grouping without changing behavior, and replaced deprecated Foundation metrics test fixtures with value-based observations. No tests or warning gates were disabled.

### Earlier unreleased changes included in this version

The release candidate also includes **14 existing main-branch commits after `1.3.0`**, preserved before the compatibility work:

- AVIF decoding through `libavif`, producing 8-bit image output, and the added `libavif-Xcode` package dependency.
- AVIF decoder and ZippyJSON default enablement. The preferred CDN format remains AVIF on iOS 18+ and WebP on earlier supported iOS versions; ZippyJSON is enabled in both Debug and Release.
- Core, configuration, and transport protocol refactoring; cache, resilience, streaming, background-transfer, security, and media fixes; expanded documentation and regression coverage.

These are pre-existing unreleased changes, not additions authored solely by the compatibility patch. The [release preparation notes][1.4.0] list all 14 commits and the complete scope.

### Upgrade notes

- The new request properties have defaults for existing `BlazeRequest` conformers. Response-byte capture and shared cooldowns are opt-in.
- `rawData` contains decoded-source bytes after enabled decompression, not necessarily compressed wire bytes.
- The `onResponse` callback is synchronous on the URLSession delegate queue and receives unsanitized headers. Keep it brief, avoid logging sensitive headers, and synchronize shared state.
- Disabling Blaze stream decompression does not disable URLSession's own decoding. Request `Accept-Encoding: identity` when compressed bytes must be preserved; this is not a wire-byte guarantee if the server ignores that request.
- Use separate clients for unrelated backends. Absolute URLs still run client-level authentication adapters, refresh handlers, and policies.
- Shared cooldowns do not enable retries, change retry budgets, or cancel requests already in flight.
- Pagination, callable envelopes, method/path validation, vendor Accept headers, signing, and account-scoped cache isolation remain application responsibilities.
- Pin version `1.4.0` to reproduce this validated release. Swift 6 and iOS 17+ remain required.

### Validation

- Swift 6 iOS Simulator suite: **178 tests across 24 suites passed**.
- WebSocket suites: **20 repetitions of 10 test functions across two suites passed**, including controlled checks for open, close, and complete callbacks.
- Generic iOS Release build passed with code signing disabled; source/test warning and whitespace checks passed.
- An isolated negative control using the original, unfixed WebSocket source reproduced the recursive-lock process crash on repetition 3 with the identical concurrent regression body. This was not a timeout or an artificial assertion failure.

See the [release preparation notes][1.4.0] and [validation record](Releases/1.4.0-validation.json). Consumer adoption requires updating the package requirement and resolved version; application-specific transport layers can remain in place.

[1.4.0]: Releases/1.4.0.md
