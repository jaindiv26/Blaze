import Foundation

// MARK: - Shared HTTP Cache Evaluation (RFC 9111 Helpers)

internal enum BlazeHTTPCacheEvaluator: Sendable {
    private static let httpDateFormatters = BlazeLock<[DateFormatter]>(makeHTTPDateFormatters())

    private static func makeHTTPDateFormatters() -> [DateFormatter] {
        let patterns = [
            "EEE, dd MMM yyyy HH:mm:ss 'GMT'", // IMF-fixdate
            "EEEE, dd-MMM-yy HH:mm:ss 'GMT'",  // obsolete RFC 850
            "EEE MMM d HH:mm:ss yyyy"          // ANSI C asctime()
        ]
        return patterns.map { pattern in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = pattern
            return formatter
        }
    }

    static func parseHTTPDate(_ raw: String?) -> Date? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return httpDateFormatters.withLock { formatters in
            for formatter in formatters {
                if let date = formatter.date(from: trimmed) {
                    return date
                }
            }
            return nil
        }
    }

    static func cacheDirectives(from headers: BlazeHeaders) -> [String] {
        guard let raw = headers["Cache-Control"] else { return [] }
        return raw
            .lowercased()
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    static func numericDirective(_ name: String, from directives: [String]) -> TimeInterval? {
        let prefix = "\(name.lowercased())="
        for directive in directives where directive.hasPrefix(prefix) {
            let rawValue = String(directive.dropFirst(prefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if let seconds = TimeInterval(rawValue) {
                return max(0, seconds)
            }
        }
        return nil
    }

    static func hasVaryWildcard(in headers: BlazeHeaders) -> Bool {
        guard let vary = headers["Vary"] else { return false }
        return vary
            .split(separator: ",")
            .contains { $0.trimmingCharacters(in: .whitespacesAndNewlines) == "*" }
    }

    static func captureVaryHeaders(
        responseHeaders: BlazeHeaders,
        requestHeaders: BlazeHeaders
    ) -> [String: String]? {
        guard let vary = responseHeaders["Vary"], !vary.isEmpty else { return nil }
        var captured: [String: String] = [:]
        for token in vary.split(separator: ",") {
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "*" else { continue }
            let normalizedName = trimmed.lowercased()
            captured[normalizedName] = requestHeaders[normalizedName] ?? ""
        }
        return captured.isEmpty ? nil : captured
    }

    static func matchesVaryHeaders(
        _ varyHeaders: [String: String]?,
        incomingHeaders: BlazeHeaders
    ) -> Bool {
        guard let varyHeaders, !varyHeaders.isEmpty else { return true }
        for (headerName, expectedValue) in varyHeaders {
            if (incomingHeaders[headerName] ?? "") != expectedValue {
                return false
            }
        }
        return true
    }

    static func ageHeaderOffset(from headers: BlazeHeaders) -> TimeInterval {
        guard let raw = headers["Age"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              let seconds = TimeInterval(raw) else {
            return 0
        }
        return max(0, seconds)
    }

    static func isCacheableStatusCode(_ statusCode: Int, directives: [String], hasValidExpires: Bool) -> Bool {
        if statusCode == 200 || statusCode == 203 {
            return true
        }
        if statusCode == 204 || statusCode == 300 || statusCode == 301 || statusCode == 404 || statusCode == 410 {
            return numericDirective("max-age", from: directives) != nil || hasValidExpires
        }
        return false
    }

    static func shouldSkipStorage(
        headers: BlazeHeaders,
        statusCode: Int,
        allowConditionalRevalidation: Bool,
        now: Date = Date()
    ) -> Bool {
        if hasVaryWildcard(in: headers) {
            return true
        }
        let directives = cacheDirectives(from: headers)
        let expiresDate = parseHTTPDate(headers["Expires"])
        guard isCacheableStatusCode(statusCode, directives: directives, hasValidExpires: expiresDate != nil) else {
            return true
        }
        if directives.contains("no-store") {
            return true
        }
        if directives.contains("no-cache") {
            return !allowConditionalRevalidation
        }
        if numericDirective("max-age", from: directives) == 0 {
            let swrWindow = numericDirective("stale-while-revalidate", from: directives) ?? 0
            let allowsSWR = swrWindow > 0 && !directives.contains("must-revalidate")
            if !allowsSWR {
                return !allowConditionalRevalidation
            }
        }
        if directives.isEmpty,
           let pragma = headers["Pragma"]?.lowercased(),
           pragma.contains("no-cache") {
            return !allowConditionalRevalidation
        }
        if numericDirective("max-age", from: directives) == nil,
           headers["Expires"] != nil {
            guard let expiresDate, expiresDate > now else {
                return !allowConditionalRevalidation
            }
        }
        return false
    }

    static func isWithinStaleWhileRevalidateWindow(
        headers: BlazeHeaders,
        cachedAt: Date,
        clientMaxAge: TimeInterval?,
        now: Date = Date()
    ) -> Bool {
        let directives = cacheDirectives(from: headers)
        if directives.contains("no-store") || directives.contains("no-cache") || directives.contains("must-revalidate") {
            return false
        }
        guard let swrWindow = numericDirective("stale-while-revalidate", from: directives), swrWindow > 0 else {
            return false
        }
        let initialAge = ageHeaderOffset(from: headers)
        let elapsedSinceCache = max(0, now.timeIntervalSince(cachedAt))
        let effectiveAge = initialAge + elapsedSinceCache
        if let clientMaxAge, effectiveAge > clientMaxAge + swrWindow {
            return false
        }
        if let headerMaxAge = numericDirective("max-age", from: directives) {
            return effectiveAge <= headerMaxAge + swrWindow
        }
        if let expiresDate = parseHTTPDate(headers["Expires"]) {
            return now < expiresDate.addingTimeInterval(swrWindow)
        }
        return false
    }

    static func isEntryFresh(
        headers: BlazeHeaders,
        cachedAt: Date,
        clientMaxAge: TimeInterval?,
        now: Date = Date()
    ) -> Bool {
        let directives = cacheDirectives(from: headers)
        if directives.contains("no-store") || directives.contains("no-cache") {
            return false
        }
        if directives.isEmpty,
           let pragma = headers["Pragma"]?.lowercased(),
           pragma.contains("no-cache") {
            return false
        }

        let initialAge = ageHeaderOffset(from: headers)
        let elapsedSinceCache = max(0, now.timeIntervalSince(cachedAt))
        let effectiveAge = initialAge + elapsedSinceCache

        if let clientMaxAge, effectiveAge > clientMaxAge {
            return false
        }

        if let headerMaxAge = numericDirective("max-age", from: directives) {
            if headerMaxAge == 0 || effectiveAge > headerMaxAge {
                return false
            }
            return true
        }

        if let rawExpires = headers["Expires"] {
            guard let expiresDate = parseHTTPDate(rawExpires) else {
                // RFC 9111 Section 5.3: invalid Expires format must be treated as already expired.
                return false
            }
            if now >= expiresDate {
                return false
            }
            return true
        }
        if directives.contains("must-revalidate") {
            return false
        }
        return true
    }

    struct StoragePolicy: Sendable {
        let isCacheable: Bool
        let mustRevalidate: Bool
        let freshUntil: Date?
        let initialAge: TimeInterval?
        let staleWhileRevalidate: TimeInterval?
        let staleIfError: TimeInterval?
    }

    static func evaluateStoragePolicy(
        headers: BlazeHeaders,
        statusCode: Int,
        allowConditionalRevalidation: Bool,
        now: Date = Date()
    ) -> StoragePolicy {
        if hasVaryWildcard(in: headers) {
            return StoragePolicy(isCacheable: false, mustRevalidate: false, freshUntil: nil, initialAge: nil, staleWhileRevalidate: nil, staleIfError: nil)
        }
        let directives = cacheDirectives(from: headers)
        let parsedExpires = parseHTTPDate(headers["Expires"])
        guard isCacheableStatusCode(statusCode, directives: directives, hasValidExpires: parsedExpires != nil) else {
            return StoragePolicy(isCacheable: false, mustRevalidate: false, freshUntil: nil, initialAge: nil, staleWhileRevalidate: nil, staleIfError: nil)
        }
        if directives.contains("no-store") {
            return StoragePolicy(isCacheable: false, mustRevalidate: false, freshUntil: nil, initialAge: nil, staleWhileRevalidate: nil, staleIfError: nil)
        }
        let ageOffset = ageHeaderOffset(from: headers)
        let initialAge: TimeInterval? = ageOffset > 0 ? ageOffset : nil
        let swr = numericDirective("stale-while-revalidate", from: directives)
        let sie = numericDirective("stale-if-error", from: directives)

        if directives.contains("no-cache") || numericDirective("max-age", from: directives) == 0 {
            return StoragePolicy(
                isCacheable: allowConditionalRevalidation,
                mustRevalidate: true,
                freshUntil: Date.distantPast,
                initialAge: initialAge,
                staleWhileRevalidate: swr,
                staleIfError: sie
            )
        }
        if directives.isEmpty,
           let pragma = headers["Pragma"]?.lowercased(),
           pragma.contains("no-cache") {
            return StoragePolicy(
                isCacheable: allowConditionalRevalidation,
                mustRevalidate: true,
                freshUntil: Date.distantPast,
                initialAge: initialAge,
                staleWhileRevalidate: swr,
                staleIfError: sie
            )
        }
        let hasMustRevalidate = directives.contains("must-revalidate")
        if let headerMaxAge = numericDirective("max-age", from: directives) {
            let remaining = max(0, headerMaxAge - ageOffset)
            return StoragePolicy(
                isCacheable: true,
                mustRevalidate: hasMustRevalidate,
                freshUntil: now.addingTimeInterval(remaining),
                initialAge: initialAge,
                staleWhileRevalidate: swr,
                staleIfError: sie
            )
        }
        if let rawExpires = headers["Expires"] {
            let parsed = parseHTTPDate(rawExpires) ?? Date.distantPast
            return StoragePolicy(
                isCacheable: true,
                mustRevalidate: hasMustRevalidate,
                freshUntil: parsed,
                initialAge: initialAge,
                staleWhileRevalidate: swr,
                staleIfError: sie
            )
        }
        return StoragePolicy(
            isCacheable: true,
            mustRevalidate: hasMustRevalidate,
            freshUntil: nil,
            initialAge: initialAge,
            staleWhileRevalidate: swr,
            staleIfError: sie
        )
    }
}
