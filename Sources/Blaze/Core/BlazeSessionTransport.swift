import CryptoKit
import Foundation
import Security

/// Challenge handler hook invoked on `URLSession` authentication / TLS trust challenges.
public typealias BlazeAuthenticationChallengeHandler = @Sendable (URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?)

/// Custom HTTP redirect decision hook invoked after Blaze's cross-origin header sanitization.
/// Return the `URLRequest` to follow (possibly modified), or `nil` to refuse the redirect.
public typealias BlazeRedirectHandler = @Sendable (_ response: HTTPURLResponse, _ proposedRequest: URLRequest) -> URLRequest?

/// Opt-in SHA-256 certificate & SPKI pinning helper for `URLSession` server-trust challenges.
///
/// Enforces OS trust chain validation (`SecTrustEvaluateWithError`) first (with optional OCSP/CRL revocation),
/// then verifies that the server leaf or intermediate chain matches a pinned Base64-encoded SHA-256 hash.
/// Supports RSA, ECDSA (P-256/P-384/P-521), Ed25519 (and arbitrary X.509 SPKI via DER extraction),
/// wildcard hosts (`*.example.com`), leaf/chain certificate pinning modes, monotonic uptime expiration,
/// fail-closed host & expiration enforcement, and emergency kill switch.
public struct BlazeCertificatePinning: Sendable, Equatable {
    public enum PinningMode: Sendable, Equatable {
        /// Validates the Base64-encoded SHA-256 hash of `SubjectPublicKeyInfo` (recommended for key rotation).
        case spki
        /// Validates the Base64-encoded SHA-256 hash of the DER-encoded X.509 certificate.
        case certificate
        /// Matches either a pinned SPKI SHA-256 or a pinned full-certificate SHA-256.
        case both
    }

    public enum PinningScope: Sendable, Equatable {
        /// Matches pinned hashes against any certificate in the verified trust chain (leaf, intermediate, or root).
        case anyCertificateInChain
        /// Matches pinned hashes strictly against the server leaf certificate (`chain.first`).
        case leafOnly
    }

    public enum PinExpirationBehavior: Sendable, Equatable {
        /// Falls back to OS trust evaluation once the pin's `expirationDate` passes (avoids bricking old app builds).
        case performDefaultHandling
        /// Cancels TLS handshakes fail-closed once the pin's `expirationDate` passes.
        case failClosed
    }

    public let spkiSHA256Pins: Set<String>
    public let pinnedHosts: Set<String>
    public let expirationDate: Date?
    public let isEnabled: Bool
    public let pinningMode: PinningMode
    public let allHostsMustBeEvaluated: Bool
    public let enforceMonotonicExpiration: Bool
    public let enforceRevocationCheck: Bool
    public let pinningScope: PinningScope
    public let expirationBehavior: PinExpirationBehavior
    private let monotonicDeadlineUptime: TimeInterval?

    public init(
        spkiSHA256Pins: Set<String>,
        pinnedHosts: Set<String> = [],
        expirationDate: Date? = nil,
        isEnabled: Bool = true
    ) {
        self.init(
            spkiSHA256Pins: spkiSHA256Pins,
            pinnedHosts: pinnedHosts,
            expirationDate: expirationDate,
            isEnabled: isEnabled,
            pinningMode: .spki,
            allHostsMustBeEvaluated: false,
            enforceMonotonicExpiration: false,
            enforceRevocationCheck: false,
            pinningScope: .anyCertificateInChain,
            expirationBehavior: .performDefaultHandling
        )
    }

    public init(
        spkiSHA256Pins: Set<String>,
        pinnedHosts: Set<String> = [],
        expirationDate: Date? = nil,
        isEnabled: Bool = true,
        pinningMode: PinningMode = .spki,
        allHostsMustBeEvaluated: Bool = false,
        enforceMonotonicExpiration: Bool = false,
        enforceRevocationCheck: Bool = false,
        pinningScope: PinningScope = .anyCertificateInChain,
        expirationBehavior: PinExpirationBehavior = .performDefaultHandling
    ) {
        self.spkiSHA256Pins = spkiSHA256Pins
        self.pinnedHosts = Set(pinnedHosts.map { $0.lowercased() }.filter { !$0.isEmpty })
        self.expirationDate = expirationDate
        self.isEnabled = isEnabled
        self.pinningMode = pinningMode
        self.allHostsMustBeEvaluated = allHostsMustBeEvaluated
        self.enforceMonotonicExpiration = enforceMonotonicExpiration
        self.enforceRevocationCheck = enforceRevocationCheck
        self.pinningScope = pinningScope
        self.expirationBehavior = expirationBehavior
        if enforceMonotonicExpiration, let expirationDate {
            let delta = expirationDate.timeIntervalSinceNow
            self.monotonicDeadlineUptime = ProcessInfo.processInfo.systemUptime + delta
        } else {
            self.monotonicDeadlineUptime = nil
        }
    }

    /// Returns a `BlazeAuthenticationChallengeHandler` suitable for `BlazeConfiguration.authenticationChallengeHandler`.
    public func challengeHandler() -> BlazeAuthenticationChallengeHandler {
        { challenge in
            self.evaluate(challenge)
        }
    }

    /// Evaluates a `URLAuthenticationChallenge`.
    public func evaluate(_ challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            return (.performDefaultHandling, nil)
        }
        return evaluateTrust(trust, host: challenge.protectionSpace.host)
    }

    internal func matchesPinnedHost(_ host: String) -> Bool {
        let lowerHost = host.lowercased()
        if pinnedHosts.contains(lowerHost) {
            return true
        }
        for pattern in pinnedHosts where pattern.hasPrefix("*.") {
            let suffix = String(pattern.dropFirst(1)) // ".domain.com"
            if lowerHost.hasSuffix(suffix) && lowerHost.count > suffix.count {
                return true
            }
        }
        return false
    }

    internal func evaluateTrust(
        _ trust: SecTrust,
        host: String,
        now: Date = Date(),
        currentUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard isEnabled else {
            return (.performDefaultHandling, nil)
        }
        guard !spkiSHA256Pins.isEmpty else {
            return allHostsMustBeEvaluated ? (.cancelAuthenticationChallenge, nil) : (.performDefaultHandling, nil)
        }
        if let monotonicDeadlineUptime, currentUptime >= monotonicDeadlineUptime {
            return expirationBehavior == .failClosed
                ? (.cancelAuthenticationChallenge, nil)
                : (.performDefaultHandling, nil)
        }
        if let expirationDate, now >= expirationDate {
            return expirationBehavior == .failClosed
                ? (.cancelAuthenticationChallenge, nil)
                : (.performDefaultHandling, nil)
        }
        if !pinnedHosts.isEmpty && !matchesPinnedHost(host) {
            return allHostsMustBeEvaluated ? (.cancelAuthenticationChallenge, nil) : (.performDefaultHandling, nil)
        }

        if enforceRevocationCheck {
            let sslPolicy = SecPolicyCreateSSL(true, host as CFString)
            let revPolicy = SecPolicyCreateRevocation(kSecRevocationUseAnyAvailableMethod)
            SecTrustSetPolicies(trust, [sslPolicy, revPolicy] as CFArray)
        }

        var trustError: CFError?
        guard SecTrustEvaluateWithError(trust, &trustError) else {
            return (.cancelAuthenticationChallenge, nil)
        }

        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], !chain.isEmpty else {
            return (.cancelAuthenticationChallenge, nil)
        }

        let certificatesToEvaluate: ArraySlice<SecCertificate>
        switch pinningScope {
        case .anyCertificateInChain:
            certificatesToEvaluate = chain[...]
        case .leafOnly:
            certificatesToEvaluate = chain.prefix(1)
        }

        for certificate in certificatesToEvaluate {
            switch pinningMode {
            case .spki:
                if let pin = Self.spkiSHA256Base64(for: certificate),
                   spkiSHA256Pins.contains(pin) {
                    return (.useCredential, URLCredential(trust: trust))
                }
            case .certificate:
                let certPin = Self.certificateSHA256Base64(for: certificate)
                if spkiSHA256Pins.contains(certPin) {
                    return (.useCredential, URLCredential(trust: trust))
                }
            case .both:
                if let spkiPin = Self.spkiSHA256Base64(for: certificate),
                   spkiSHA256Pins.contains(spkiPin) {
                    return (.useCredential, URLCredential(trust: trust))
                }
                let certPin = Self.certificateSHA256Base64(for: certificate)
                if spkiSHA256Pins.contains(certPin) {
                    return (.useCredential, URLCredential(trust: trust))
                }
            }
        }
        return (.cancelAuthenticationChallenge, nil)
    }

    /// Computes the Base64-encoded SHA-256 hash of a full DER-encoded `SecCertificate`.
    public static func certificateSHA256Base64(for certificate: SecCertificate) -> String {
        let certData = SecCertificateCopyData(certificate) as Data
        return Data(SHA256.hash(data: certData)).base64EncodedString()
    }

    /// Computes the Base64-encoded SHA-256 hash of a `SecCertificate`'s ASN.1 SubjectPublicKeyInfo (SPKI).
    /// Extracts the authoritative SPKI directly from X.509 DER first (supporting RSA, ECDSA, Ed25519, Ed448, etc.),
    /// falling back to `SecCertificateCopyKey` SPKI reconstruction when needed.
    public static func spkiSHA256Base64(for certificate: SecCertificate) -> String? {
        let certData = SecCertificateCopyData(certificate) as Data
        if let derSPKI = extractSPKIFromX509CertificateDER(certData) {
            return Data(SHA256.hash(data: derSPKI)).base64EncodedString()
        }
        guard let publicKey = SecCertificateCopyKey(certificate) else {
            return nil
        }
        return spkiSHA256Base64(for: publicKey)
    }

    /// Computes the Base64-encoded SHA-256 hash of a `SecKey`'s ASN.1 SubjectPublicKeyInfo (SPKI).
    public static func spkiSHA256Base64(for publicKey: SecKey) -> String? {
        guard let spki = spkiData(for: publicKey) else {
            return nil
        }
        return Data(SHA256.hash(data: spki)).base64EncodedString()
    }

    internal static func extractSPKIFromX509CertificateDER(_ der: Data) -> Data? {
        let bytes = [UInt8](der)
        func parseTLV(at offset: Int) -> (tag: UInt8, contentStart: Int, totalEnd: Int)? {
            guard offset + 2 <= bytes.count else { return nil }
            let tag = bytes[offset]
            let lenByte = bytes[offset + 1]
            let contentStart: Int
            let contentLen: Int
            if lenByte < 0x80 {
                contentStart = offset + 2
                contentLen = Int(lenByte)
            } else {
                let lenOctets = Int(lenByte & 0x7F)
                guard lenOctets > 0, lenOctets <= 4, offset + 2 + lenOctets <= bytes.count else { return nil }
                var len = 0
                for i in 0..<lenOctets {
                    len = (len << 8) | Int(bytes[offset + 2 + i])
                }
                contentStart = offset + 2 + lenOctets
                contentLen = len
            }
            let totalEnd = contentStart + contentLen
            guard contentLen >= 0, totalEnd <= bytes.count else { return nil }
            return (tag, contentStart, totalEnd)
        }

        // Certificate ::= SEQUENCE { tbsCertificate SEQUENCE { ... } ... }
        guard let outerSeq = parseTLV(at: 0), outerSeq.tag == 0x30,
              let tbsSeq = parseTLV(at: outerSeq.contentStart), tbsSeq.tag == 0x30 else {
            return nil
        }

        var cursor = tbsSeq.contentStart
        guard let first = parseTLV(at: cursor), first.totalEnd <= tbsSeq.totalEnd else { return nil }
        if first.tag == 0xA0 { // [0] EXPLICIT version
            cursor = first.totalEnd
        }
        // Skip: serialNumber, signature, issuer, validity, subject (5 ASN.1 elements)
        for _ in 0..<5 {
            guard let elem = parseTLV(at: cursor), elem.totalEnd <= tbsSeq.totalEnd else { return nil }
            cursor = elem.totalEnd
        }
        // Next element is subjectPublicKeyInfo (SEQUENCE 0x30)
        guard let spki = parseTLV(at: cursor), spki.tag == 0x30, spki.totalEnd <= tbsSeq.totalEnd else {
            return nil
        }
        return Data(bytes[cursor..<spki.totalEnd])
    }

    internal static func spkiData(for publicKey: SecKey) -> Data? {
        guard let rawKey = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?,
              let attributes = SecKeyCopyAttributes(publicKey) as? [CFString: Any],
              let keyType = attributes[kSecAttrKeyType] as? String else {
            return nil
        }
        let keySizeBits = attributes[kSecAttrKeySizeInBits] as? Int ?? 0

        let algorithmIdentifier: [UInt8]
        switch keyType {
        case String(kSecAttrKeyTypeRSA):
            algorithmIdentifier = [
                0x30, 0x0d,
                0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01,
                0x05, 0x00
            ]
        case String(kSecAttrKeyTypeECSECPrimeRandom), String(kSecAttrKeyTypeEC):
            switch keySizeBits {
            case 256:
                algorithmIdentifier = [
                    0x30, 0x13,
                    0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
                    0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07
                ]
            case 384:
                algorithmIdentifier = [
                    0x30, 0x10,
                    0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
                    0x06, 0x05, 0x2b, 0x81, 0x04, 0x00, 0x22
                ]
            case 521:
                algorithmIdentifier = [
                    0x30, 0x10,
                    0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
                    0x06, 0x05, 0x2b, 0x81, 0x04, 0x00, 0x23
                ]
            default:
                if rawKey.count == 32 {
                    // Ed25519 (OID 1.3.101.112)
                    algorithmIdentifier = [0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70]
                } else {
                    return nil
                }
            }
        default:
            if rawKey.count == 32 && (keySizeBits == 256 || keySizeBits == 255) {
                // Ed25519 (OID 1.3.101.112)
                algorithmIdentifier = [0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70]
            } else {
                return nil
            }
        }

        var bitString = Data([0x03])
        bitString.append(contentsOf: derLengthBytes(1 + rawKey.count))
        bitString.append(0x00)
        bitString.append(rawKey)

        var spki = Data([0x30])
        spki.append(contentsOf: derLengthBytes(algorithmIdentifier.count + bitString.count))
        spki.append(contentsOf: algorithmIdentifier)
        spki.append(bitString)
        return spki
    }

    private static func derLengthBytes(_ length: Int) -> [UInt8] {
        if length < 0x80 {
            return [UInt8(length)]
        }
        var bytes: [UInt8] = []
        var value = length
        while value > 0 {
            bytes.insert(UInt8(value & 0xFF), at: 0)
            value >>= 8
        }
        return [0x80 | UInt8(bytes.count)] + bytes
    }
}

/// Utility for extracting normalized `BlazeHeaders` from `HTTPURLResponse` or raw header dictionaries.
internal enum BlazeHeaderExtractor {
    static func extract(from response: HTTPURLResponse) -> BlazeHeaders {
        var headers = BlazeHeaders()
        for (rawKey, rawValue) in response.allHeaderFields {
            headers.set(String(describing: rawKey), value: String(describing: rawValue))
        }
        return headers
    }

    static func extract(from fields: [String: String]?) -> BlazeHeaders {
        var headers = BlazeHeaders()
        guard let fields else { return headers }
        for (key, value) in fields {
            headers.set(key, value: value)
        }
        return headers
    }
}

/// Thread-safe runtime host/base URL manager allowing dynamic host switching.
public final class BlazeHostManager: @unchecked Sendable {
    private let baseURLLock: BlazeLock<URL>

    public init(baseURL: URL) {
        self.baseURLLock = BlazeLock(baseURL)
    }

    public var currentBaseURL: URL {
        baseURLLock.value
    }

    public var currentHost: String? {
        baseURLLock.value.host
    }

    /// Replaces the entire base URL used for subsequent requests.
    public func updateBaseURL(_ newBaseURL: URL) {
        baseURLLock.setValue(newBaseURL)
    }

    /// Updates only the host (and optional port/scheme) of the active base URL.
    public func updateHost(_ newHost: String, scheme: String? = nil, port: Int? = nil) throws {
        let trimmed = newHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw BlazeError.invalidURL(newHost)
        }
        try baseURLLock.withLock { url in
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                throw BlazeError.invalidURL(url.absoluteString)
            }
            components.host = trimmed
            if let scheme {
                components.scheme = scheme
            }
            if let port {
                components.port = port
            }
            guard let updated = components.url else {
                throw BlazeError.invalidURL(trimmed)
            }
            url = updated
        }
    }

    /// Resolves the effective base URL for a request considering runtime switches and per-request overrides.
    public func resolveBaseURL(
        baseURLOverride: URL?,
        hostOverride: String?
    ) throws -> URL {
        let base = baseURLOverride ?? baseURLLock.value
        guard let hostOverride,
              !hostOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return base
        }
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw BlazeError.invalidURL(base.absoluteString)
        }
        components.host = hostOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let resolved = components.url else {
            throw BlazeError.invalidURL(hostOverride)
        }
        return resolved
    }
}

/// URLSession delegate guaranteeing NO SSL pinning by default (standard OS TLS validation unless an explicit
/// `authenticationChallengeHandler` is supplied), while handling metrics collection, upload/download progress,
/// redirect policies (scheme, host, and port origin checks), delegate-based uploads (foreground & background sessions),
/// byte streaming, file downloads, and background session events.
internal final class BlazeDefaultTrustDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, URLSessionDataDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
    internal static let maxDownloadErrorBodyBytes = 1_048_576

    private static let defaultSensitiveRedirectHeaders: Set<String> = [
        "authorization",
        "proxy-authorization",
        "cookie",
        "x-api-key"
    ]

    private static let challengeQueue = DispatchQueue(
        label: "com.blaze.session.challenge",
        qos: .userInitiated,
        attributes: .concurrent
    )

    final class StreamRegistration: @unchecked Sendable {
        let continuation: AsyncThrowingStream<Data, Error>.Continuation
        let requiredContentTypePrefix: String?
        let acceptableStatusCodes: ClosedRange<Int>
        let acceptableContentTypes: Set<String>?
        let captureBackendErrorBody: Bool
        let maxBodyBytes: Int?
        var receivedBytes: Int = 0
        let onResponse: (@Sendable (HTTPURLResponse) -> Void)?
        let onMetrics: (@Sendable (BlazeTransportMetrics?) -> Void)?
        var errorResponse: HTTPURLResponse?
        var errorBuffer: Data?

        init(
            continuation: AsyncThrowingStream<Data, Error>.Continuation,
            requiredContentTypePrefix: String?,
            acceptableStatusCodes: ClosedRange<Int> = 200...299,
            acceptableContentTypes: Set<String>? = nil,
            captureBackendErrorBody: Bool = false,
            maxBodyBytes: Int? = nil,
            onResponse: (@Sendable (HTTPURLResponse) -> Void)?,
            onMetrics: (@Sendable (BlazeTransportMetrics?) -> Void)? = nil
        ) {
            self.continuation = continuation
            self.requiredContentTypePrefix = requiredContentTypePrefix
            self.acceptableStatusCodes = acceptableStatusCodes
            self.acceptableContentTypes = acceptableContentTypes
            self.captureBackendErrorBody = captureBackendErrorBody
            self.maxBodyBytes = maxBodyBytes
            self.onResponse = onResponse
            self.onMetrics = onMetrics
        }
    }

    final class UploadRegistration: @unchecked Sendable {
        var response: HTTPURLResponse?
        var data = Data()
        let maxBodyBytes: Int?
        var overflowError: Error?
        private let continuationLock: BlazeLock<CheckedContinuation<(data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?), Error>?>

        init(
            maxBodyBytes: Int? = nil,
            continuation: CheckedContinuation<(data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?), Error>
        ) {
            self.maxBodyBytes = maxBodyBytes
            self.continuationLock = BlazeLock(continuation)
        }

        @discardableResult
        func resume(with result: Result<(data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?), Error>) -> Bool {
            let continuation = continuationLock.withLock { current -> CheckedContinuation<(data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?), Error>? in
                let taken = current
                current = nil
                return taken
            }
            guard let continuation else { return false }
            continuation.resume(with: result)
            return true
        }
    }

    final class DownloadRegistration: @unchecked Sendable {
        private enum MoveState {
            case idle
            case moving
            case completed(Result<BlazeDownloadResult, Error>)
            case cancelled
        }

        let requestID: UUID
        let destinationURL: URL
        let progress: @Sendable (BlazeTransferProgress) -> Void
        private let moveLock = BlazeLock<MoveState>(.idle)
        private let continuationLock: BlazeLock<CheckedContinuation<BlazeDownloadResult, Error>?>

        var pendingResult: Result<BlazeDownloadResult, Error>? {
            moveLock.withLock { state in
                if case .completed(let result) = state {
                    return result
                }
                return nil
            }
        }

        init(
            requestID: UUID,
            destinationURL: URL,
            progress: @escaping @Sendable (BlazeTransferProgress) -> Void,
            continuation: CheckedContinuation<BlazeDownloadResult, Error>
        ) {
            self.requestID = requestID
            self.destinationURL = destinationURL
            self.progress = progress
            self.continuationLock = BlazeLock(continuation)
        }

        /// Executes `work` only if the download has not already been cancelled, without holding
        /// the spinlock across blocking filesystem I/O, and discards the output if cancelled mid-move.
        func performMoveIfNotCancelled(_ work: () -> Result<BlazeDownloadResult, Error>) {
            let shouldProceed = moveLock.withLock { state -> Bool in
                guard case .idle = state else { return false }
                state = .moving
                return true
            }
            guard shouldProceed else { return }

            let outcome = work()

            let cancelledDuringWork = moveLock.withLock { state -> Bool in
                if case .cancelled = state {
                    return true
                }
                state = .completed(outcome)
                return false
            }
            if cancelledDuringWork {
                if case .success(let res) = outcome {
                    try? FileManager.default.removeItem(at: res.fileURL)
                }
            }
        }

        @discardableResult
        func cancelAndResume() -> Bool {
            moveLock.withLock { state in
                state = .cancelled
            }
            return resume(with: .failure(BlazeError.cancelled))
        }

        @discardableResult
        func resume(with result: Result<BlazeDownloadResult, Error>) -> Bool {
            let continuation = continuationLock.withLock { current -> CheckedContinuation<BlazeDownloadResult, Error>? in
                let taken = current
                current = nil
                return taken
            }
            guard let continuation else { return false }
            continuation.resume(with: result)
            return true
        }
    }

    private struct TaskEntry: @unchecked Sendable {
        var isActive: Bool = false
        var metrics: URLSessionTaskMetrics?
        var isTaintedCrossOrigin: Bool = false
        var redirectPolicy: BlazeRedirectPolicy?
        var progressHandler: (@Sendable (BlazeTransferProgress) -> Void)?
        var dataReg: UploadRegistration?
        var uploadReg: UploadRegistration?
        var streamReg: StreamRegistration?
        var downloadReg: DownloadRegistration?
    }

    private let redirectPolicy: BlazeRedirectPolicy
    private let redirectHandler: BlazeRedirectHandler?
    private let sensitiveRedirectHeaders: Set<String>
    private let authenticationChallengeHandler: BlazeAuthenticationChallengeHandler?
    private let onBackgroundDownloadCompleted: (@Sendable (BlazeDownloadResult) -> Void)?
    private let captureBackendErrorBody: Bool
    private let tasksLock = BlazeLock<[Int: TaskEntry]>([:])
    private let backgroundHandlerLock = BlazeLock<(@Sendable () -> Void)?>(nil)

    init(
        redirectPolicy: BlazeRedirectPolicy = .followAll,
        redirectHandler: BlazeRedirectHandler? = nil,
        additionalSensitiveRedirectHeaders: Set<String> = [],
        authenticationChallengeHandler: BlazeAuthenticationChallengeHandler? = nil,
        onBackgroundDownloadCompleted: (@Sendable (BlazeDownloadResult) -> Void)? = nil,
        captureBackendErrorBody: Bool = false
    ) {
        self.redirectPolicy = redirectPolicy
        self.redirectHandler = redirectHandler
        self.sensitiveRedirectHeaders = Self.defaultSensitiveRedirectHeaders.union(
            additionalSensitiveRedirectHeaders.map { $0.lowercased() }
        )
        self.authenticationChallengeHandler = authenticationChallengeHandler
        self.onBackgroundDownloadCompleted = onBackgroundDownloadCompleted
        self.captureBackendErrorBody = captureBackendErrorBody
    }

    internal var pendingMetricsCountForTesting: Int {
        tasksLock.withLock { $0.values.count { $0.metrics != nil } }
    }

    func setBackgroundCompletionHandler(_ handler: @escaping @Sendable () -> Void) {
        backgroundHandlerLock.setValue(handler)
    }

    func registerProgressHandler(
        forTaskIdentifier identifier: Int,
        handler: @escaping @Sendable (BlazeTransferProgress) -> Void
    ) {
        tasksLock.withLock { map in
            var entry = map[identifier] ?? TaskEntry()
            entry.isActive = true
            entry.progressHandler = handler
            map[identifier] = entry
        }
    }

    func registerRedirectPolicy(forTaskIdentifier identifier: Int, policy: BlazeRedirectPolicy) {
        tasksLock.withLock { map in
            var entry = map[identifier] ?? TaskEntry()
            entry.redirectPolicy = policy
            map[identifier] = entry
        }
    }

    func registerDataTask(
        forTaskIdentifier identifier: Int,
        registration: UploadRegistration
    ) {
        tasksLock.withLock { map in
            var entry = map[identifier] ?? TaskEntry()
            entry.isActive = true
            entry.dataReg = registration
            map[identifier] = entry
        }
    }

    func removeDataTask(forTaskIdentifier identifier: Int) -> UploadRegistration? {
        tasksLock.withLock { map in
            guard let entry = map.removeValue(forKey: identifier) else { return nil }
            return entry.dataReg
        }
    }

    func consumeMetrics(forTaskIdentifier identifier: Int) -> URLSessionTaskMetrics? {
        tasksLock.withLock { map in
            guard var entry = map[identifier] else { return nil }
            let metrics = entry.metrics
            entry.isActive = false
            entry.metrics = nil
            entry.progressHandler = nil
            if entry.dataReg == nil, entry.uploadReg == nil, entry.streamReg == nil, entry.downloadReg == nil {
                map.removeValue(forKey: identifier)
            } else {
                map[identifier] = entry
            }
            return metrics
        }
    }

    func registerStream(
        forTaskIdentifier identifier: Int,
        requiredContentTypePrefix: String? = nil,
        acceptableStatusCodes: ClosedRange<Int> = 200...299,
        acceptableContentTypes: Set<String>? = nil,
        captureBackendErrorBody: Bool = false,
        maxBodyBytes: Int? = nil,
        onResponse: (@Sendable (HTTPURLResponse) -> Void)? = nil,
        onMetrics: (@Sendable (BlazeTransportMetrics?) -> Void)? = nil,
        continuation: AsyncThrowingStream<Data, Error>.Continuation
    ) {
        tasksLock.withLock { map in
            var entry = map[identifier] ?? TaskEntry()
            entry.isActive = true
            entry.streamReg = StreamRegistration(
                continuation: continuation,
                requiredContentTypePrefix: requiredContentTypePrefix?.lowercased(),
                acceptableStatusCodes: acceptableStatusCodes,
                acceptableContentTypes: acceptableContentTypes.map { Set($0.map { $0.lowercased() }) },
                captureBackendErrorBody: captureBackendErrorBody,
                maxBodyBytes: maxBodyBytes,
                onResponse: onResponse,
                onMetrics: onMetrics
            )
            map[identifier] = entry
        }
    }

    @discardableResult
    func removeStream(forTaskIdentifier identifier: Int) -> StreamRegistration? {
        tasksLock.withLock { $0.removeValue(forKey: identifier)?.streamReg }
    }

    func registerUpload(
        forTaskIdentifier identifier: Int,
        registration: UploadRegistration
    ) {
        tasksLock.withLock { map in
            var entry = map[identifier] ?? TaskEntry()
            entry.isActive = true
            entry.uploadReg = registration
            map[identifier] = entry
        }
    }

    func removeUpload(forTaskIdentifier identifier: Int) -> UploadRegistration? {
        tasksLock.withLock { map in
            map.removeValue(forKey: identifier)?.uploadReg
        }
    }

    func registerDownload(
        forTaskIdentifier identifier: Int,
        registration: DownloadRegistration
    ) {
        tasksLock.withLock { map in
            var entry = map[identifier] ?? TaskEntry()
            entry.isActive = true
            entry.downloadReg = registration
            map[identifier] = entry
        }
    }

    func removeDownload(forTaskIdentifier identifier: Int) -> DownloadRegistration? {
        tasksLock.withLock { map in
            map.removeValue(forKey: identifier)?.downloadReg
        }
    }

    // MARK: TLS & Authentication Challenges

    private func handleChallenge(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if let authenticationChallengeHandler {
            Self.challengeQueue.async {
                let (disposition, credential) = authenticationChallengeHandler(challenge)
                completionHandler(disposition, credential)
            }
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handleChallenge(challenge, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handleChallenge(challenge, completionHandler: completionHandler)
    }

    // MARK: Redirects

    internal static func isSameOrigin(original: URL?, redirected: URL?) -> Bool {
        guard let original, let redirected,
              let origScheme = original.scheme?.lowercased(),
              let newScheme = redirected.scheme?.lowercased(),
              origScheme == newScheme,
              let origHost = original.host?.lowercased(),
              let newHost = redirected.host?.lowercased(),
              origHost == newHost else {
            return false
        }
        let origPort = original.port ?? defaultPort(for: origScheme)
        let newPort = redirected.port ?? defaultPort(for: newScheme)
        return origPort == newPort
    }

    private static func defaultPort(for scheme: String) -> Int? {
        switch scheme {
        case "http", "ws":
            return 80
        case "https", "wss":
            return 443
        default:
            return nil
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let taskID = task.taskIdentifier
        let hopSource = response.url ?? task.currentRequest?.url ?? task.originalRequest?.url
        let matchesOriginal = Self.isSameOrigin(original: task.originalRequest?.url, redirected: request.url)
        let matchesCurrent = Self.isSameOrigin(original: hopSource, redirected: request.url)
        let sameOrigin = matchesOriginal && matchesCurrent

        let (effectivePolicy, isTainted) = tasksLock.withLock { map -> (BlazeRedirectPolicy, Bool) in
            var entry = map[taskID] ?? TaskEntry()
            let policy = entry.redirectPolicy ?? redirectPolicy
            let tainted: Bool
            if !sameOrigin {
                entry.isTaintedCrossOrigin = true
                tainted = true
                map[taskID] = entry
            } else {
                tainted = entry.isTaintedCrossOrigin
            }
            return (policy, tainted)
        }

        let resolvedRequest: URLRequest?
        switch effectivePolicy {
        case .followAll:
            if sameOrigin && !isTainted {
                resolvedRequest = request
            } else {
                var sanitized = request
                if let fields = sanitized.allHTTPHeaderFields {
                    for key in fields.keys where sensitiveRedirectHeaders.contains(key.lowercased()) {
                        sanitized.setValue(nil, forHTTPHeaderField: key)
                    }
                }
                if sanitized.httpBody != nil || sanitized.httpBodyStream != nil {
                    sanitized.httpBody = nil
                    sanitized.httpBodyStream = nil
                    sanitized.setValue(nil, forHTTPHeaderField: "Content-Length")
                    sanitized.setValue(nil, forHTTPHeaderField: "Content-Type")
                }
                resolvedRequest = sanitized
            }
        case .deny:
            resolvedRequest = nil
        case .followSameHostOnly:
            resolvedRequest = (sameOrigin && !isTainted) ? request : nil
        }

        if let redirectHandler {
            guard let candidate = resolvedRequest else {
                completionHandler(nil)
                return
            }
            completionHandler(redirectHandler(response, candidate))
        } else {
            completionHandler(resolvedRequest)
        }
    }

    // MARK: Metrics & Upload Progress

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        let taskID = task.taskIdentifier
        tasksLock.withLock { map in
            guard var entry = map[taskID], entry.isActive else { return }
            entry.metrics = metrics
            map[taskID] = entry
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        let handler = tasksLock.withLock { $0[task.taskIdentifier]?.progressHandler }
        handler?(BlazeTransferProgress(
            bytesTransferred: totalBytesSent,
            totalBytesExpected: totalBytesExpectedToSend
        ))
    }

    // MARK: Data / Upload / Streaming Delegate

    private static func isStreamContentTypeAcceptable(
        _ contentTypeHeader: String?,
        requiredPrefix: String?,
        acceptableContentTypes: Set<String>?
    ) -> Bool {
        let normalizedMime = contentTypeHeader?
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        if let requiredPrefix {
            guard let normalizedMime, normalizedMime.hasPrefix(requiredPrefix) else {
                return false
            }
        }
        if let acceptableContentTypes, !acceptableContentTypes.isEmpty {
            guard let normalizedMime else { return false }
            if acceptableContentTypes.contains(normalizedMime) { return true }
            if let slash = normalizedMime.firstIndex(of: "/") {
                let typeWildcard = String(normalizedMime[..<slash]) + "/*"
                if acceptableContentTypes.contains(typeWildcard) { return true }
            }
            return acceptableContentTypes.contains("*/*")
        }
        return true
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let entry = tasksLock.withLock { $0[dataTask.taskIdentifier] }
        if let dataReg = entry?.dataReg {
            let httpResponse = response as? HTTPURLResponse
            dataReg.response = httpResponse
            if let maxBytes = dataReg.maxBodyBytes,
               response.expectedContentLength > 0,
               response.expectedContentLength > Int64(maxBytes) {
                dataReg.overflowError = BlazeError.decodingFailed("Response body exceeded limit of \(maxBytes) bytes.")
                completionHandler(.cancel)
                return
            }
            completionHandler(.allow)
            return
        }
        if let uploadReg = entry?.uploadReg {
            uploadReg.response = response as? HTTPURLResponse
            if let maxBytes = uploadReg.maxBodyBytes,
               response.expectedContentLength > 0,
               response.expectedContentLength > Int64(maxBytes) {
                uploadReg.overflowError = BlazeError.decodingFailed("Response body exceeded limit of \(maxBytes) bytes.")
                completionHandler(.cancel)
                return
            }
            completionHandler(.allow)
            return
        }

        guard let reg = entry?.streamReg else {
            completionHandler(.allow)
            return
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            tasksLock.withLock { _ = $0.removeValue(forKey: dataTask.taskIdentifier) }
            reg.continuation.finish(throwing: BlazeError.invalidResponse)
            completionHandler(.cancel)
            return
        }
        reg.onResponse?(httpResponse)
        guard reg.acceptableStatusCodes.contains(httpResponse.statusCode) else {
            if reg.captureBackendErrorBody {
                reg.errorResponse = httpResponse
                reg.errorBuffer = Data()
                completionHandler(.allow)
            } else {
                let headers = BlazeHeaderExtractor.extract(from: httpResponse)
                tasksLock.withLock { _ = $0.removeValue(forKey: dataTask.taskIdentifier) }
                reg.continuation.finish(
                    throwing: BlazeError.backendFailure(statusCode: httpResponse.statusCode, headers: headers)
                )
                completionHandler(.cancel)
            }
            return
        }
        let headers = BlazeHeaderExtractor.extract(from: httpResponse)
        if !Self.isStreamContentTypeAcceptable(
            headers["Content-Type"],
            requiredPrefix: reg.requiredContentTypePrefix,
            acceptableContentTypes: reg.acceptableContentTypes
        ) {
            tasksLock.withLock { _ = $0.removeValue(forKey: dataTask.taskIdentifier) }
            reg.continuation.finish(throwing: BlazeError.invalidResponse)
            completionHandler(.cancel)
            return
        }
        if let maxBytes = reg.maxBodyBytes,
           httpResponse.expectedContentLength > 0,
           httpResponse.expectedContentLength > Int64(maxBytes) {
            tasksLock.withLock { _ = $0.removeValue(forKey: dataTask.taskIdentifier) }
            reg.continuation.finish(
                throwing: BlazeError.decodingFailed("Response body exceeded limit of \(maxBytes) bytes.")
            )
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let entry = tasksLock.withLock { $0[dataTask.taskIdentifier] }
        if let dataReg = entry?.dataReg {
            if let maxBytes = dataReg.maxBodyBytes,
               dataReg.data.count + data.count > maxBytes {
                dataReg.overflowError = BlazeError.decodingFailed("Response body exceeded limit of \(maxBytes) bytes.")
                dataReg.data.removeAll(keepingCapacity: false)
                dataTask.cancel()
                return
            }
            dataReg.data.append(data)
            if let handler = entry?.progressHandler {
                handler(BlazeTransferProgress(
                    bytesTransferred: Int64(dataReg.data.count),
                    totalBytesExpected: dataTask.countOfBytesExpectedToReceive
                ))
            }
            return
        }
        if let uploadReg = entry?.uploadReg {
            let cap = uploadReg.maxBodyBytes ?? (16 * 1024 * 1024)
            if uploadReg.data.count + data.count > cap {
                uploadReg.overflowError = BlazeError.decodingFailed("Response body exceeded limit of \(cap) bytes.")
                uploadReg.data.removeAll(keepingCapacity: false)
                dataTask.cancel()
                return
            }
            uploadReg.data.append(data)
            return
        }
        if let reg = entry?.streamReg {
            if reg.errorResponse != nil {
                var buf = reg.errorBuffer ?? Data()
                let remaining = Self.maxDownloadErrorBodyBytes - buf.count
                if remaining > 0 {
                    buf.append(data.prefix(remaining))
                    reg.errorBuffer = buf
                }
                if buf.count >= Self.maxDownloadErrorBodyBytes {
                    dataTask.cancel()
                }
                return
            }
            if let maxBytes = reg.maxBodyBytes {
                reg.receivedBytes += data.count
                if reg.receivedBytes > maxBytes {
                    tasksLock.withLock { _ = $0.removeValue(forKey: dataTask.taskIdentifier) }
                    reg.continuation.finish(
                        throwing: BlazeError.decodingFailed("Response body exceeded limit of \(maxBytes) bytes.")
                    )
                    dataTask.cancel()
                    return
                }
            }
            reg.continuation.yield(data)
        }
    }

    // MARK: Download Delegate

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if let reg = tasksLock.withLock({ $0[downloadTask.taskIdentifier]?.downloadReg }) {
            reg.progress(
                BlazeTransferProgress(
                    bytesTransferred: totalBytesWritten,
                    totalBytesExpected: totalBytesExpectedToWrite
                )
            )
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let registration = tasksLock.withLock { $0[downloadTask.taskIdentifier]?.downloadReg }

        guard let registration else {
            if let desc = downloadTask.taskDescription,
               let rawFallback = URL(string: desc),
               rawFallback.isFileURL,
               let httpResponse = downloadTask.response as? HTTPURLResponse,
               (200..<300).contains(httpResponse.statusCode) {
                let fallbackDest = BlazeRuntimeSupport.reresolvedContainerFileURL(rawFallback)
                if (try? Self.moveDownloadedFile(from: location, to: fallbackDest)) != nil {
                    let result = BlazeDownloadResult(
                        requestID: UUID(),
                        fileURL: fallbackDest,
                        statusCode: httpResponse.statusCode,
                        headers: BlazeHeaderExtractor.extract(from: httpResponse),
                        sourceURL: httpResponse.url
                    )
                    onBackgroundDownloadCompleted?(result)
                }
            }
            return
        }

        guard let httpResponse = downloadTask.response as? HTTPURLResponse else {
            registration.performMoveIfNotCancelled { .failure(BlazeError.invalidResponse) }
            return
        }

        let responseHeaders = BlazeHeaderExtractor.extract(from: httpResponse)
        guard (200..<300).contains(httpResponse.statusCode) else {
            registration.performMoveIfNotCancelled {
                let bodyData: Data?
                if captureBackendErrorBody,
                   let handle = try? FileHandle(forReadingFrom: location) {
                    defer { try? handle.close() }
                    bodyData = try? handle.read(upToCount: Self.maxDownloadErrorBodyBytes)
                } else {
                    bodyData = nil
                }
                return .failure(
                    BlazeError.backendFailure(
                        statusCode: httpResponse.statusCode,
                        headers: responseHeaders,
                        bodyData: bodyData
                    )
                )
            }
            return
        }

        registration.performMoveIfNotCancelled {
            do {
                try Self.moveDownloadedFile(from: location, to: registration.destinationURL)
                return .success(
                    BlazeDownloadResult(
                        requestID: registration.requestID,
                        fileURL: registration.destinationURL,
                        statusCode: httpResponse.statusCode,
                        headers: responseHeaders,
                        sourceURL: httpResponse.url
                    )
                )
            } catch {
                return .failure(BlazeError.classify(error))
            }
        }
    }

    internal static func moveDownloadedFile(from location: URL, to destinationURL: URL) throws {
        let fm = FileManager.default
        let parent = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        if fm.fileExists(atPath: destinationURL.path) {
            _ = try fm.replaceItemAt(destinationURL, withItemAt: location)
        } else {
            do {
                try fm.moveItem(at: location, to: destinationURL)
            } catch CocoaError.fileWriteFileExists {
                _ = try fm.replaceItemAt(destinationURL, withItemAt: location)
            }
        }
    }

    // MARK: Task Completion & Background Session

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let taskID = task.taskIdentifier
        guard let entry = tasksLock.withLock({ $0.removeValue(forKey: taskID) }) else {
            return
        }
        let metrics = entry.metrics

        if let dataReg = entry.dataReg {
            if let overflow = dataReg.overflowError {
                dataReg.resume(with: .failure(overflow))
            } else if let error {
                dataReg.resume(with: .failure(error))
            } else if let httpResponse = dataReg.response ?? (task.response as? HTTPURLResponse) {
                dataReg.resume(with: .success((dataReg.data, httpResponse, metrics)))
            } else {
                dataReg.resume(with: .failure(BlazeError.invalidResponse))
            }
            return
        }

        if let uploadReg = entry.uploadReg {
            if let overflow = uploadReg.overflowError {
                uploadReg.resume(with: .failure(overflow))
            } else if let error {
                uploadReg.resume(with: .failure(error))
            } else if let httpResponse = uploadReg.response ?? (task.response as? HTTPURLResponse) {
                uploadReg.resume(with: .success((uploadReg.data, httpResponse, metrics)))
            } else {
                uploadReg.resume(with: .failure(BlazeError.invalidResponse))
            }
            return
        }

        if let streamReg = entry.streamReg {
            streamReg.onMetrics?(metrics.map { BlazeTransportMetrics.from($0) })
            if let errorResponse = streamReg.errorResponse {
                let headers = BlazeHeaderExtractor.extract(from: errorResponse)
                streamReg.continuation.finish(
                    throwing: BlazeError.backendFailure(
                        statusCode: errorResponse.statusCode,
                        headers: headers,
                        bodyData: streamReg.errorBuffer
                    )
                )
            } else if let error {
                streamReg.continuation.finish(throwing: BlazeError.classify(error))
            } else {
                streamReg.continuation.finish()
            }
            return
        }

        if let downloadReg = entry.downloadReg {
            if let pending = downloadReg.pendingResult {
                if case .success(var res) = pending {
                    if let metrics {
                        res = BlazeDownloadResult(
                            requestID: res.requestID,
                            fileURL: res.fileURL,
                            statusCode: res.statusCode,
                            headers: res.headers,
                            sourceURL: res.sourceURL,
                            transport: BlazeTransportMetrics.from(metrics)
                        )
                    }
                    downloadReg.resume(with: .success(res))
                } else {
                    downloadReg.resume(with: pending)
                }
            } else if let error {
                downloadReg.resume(with: .failure(BlazeError.classify(error)))
            } else {
                downloadReg.resume(with: .failure(BlazeError.invalidResponse))
            }
            return
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let handler = backgroundHandlerLock.withLock { current -> (@Sendable () -> Void)? in
            let copy = current
            current = nil
            return copy
        }
        if let handler {
            DispatchQueue.main.async {
                handler()
            }
        }
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: (any Error)?) {
        let entries = tasksLock.withLock { map -> [TaskEntry] in
            let copy = Array(map.values)
            map.removeAll()
            return copy
        }
        let terminalError = error.map { BlazeError.classify($0) } ?? BlazeError.cancelled
        for entry in entries {
            if let dataReg = entry.dataReg {
                dataReg.resume(with: .failure(terminalError))
            } else if let uploadReg = entry.uploadReg {
                uploadReg.resume(with: .failure(terminalError))
            } else if let streamReg = entry.streamReg {
                streamReg.continuation.finish(throwing: terminalError)
            } else if let downloadReg = entry.downloadReg {
                if error != nil {
                    downloadReg.resume(with: .failure(terminalError))
                } else {
                    downloadReg.cancelAndResume()
                }
            }
        }
        let handler = backgroundHandlerLock.withLock { current -> (@Sendable () -> Void)? in
            let copy = current
            current = nil
            return copy
        }
        if let handler {
            DispatchQueue.main.async {
                handler()
            }
        }
    }
}
