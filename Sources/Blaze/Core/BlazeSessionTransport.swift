import CryptoKit
import Foundation
import Security

/// Challenge handler hook invoked on `URLSession` authentication / TLS trust challenges.
public typealias BlazeAuthenticationChallengeHandler = @Sendable (URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?)

/// Opt-in SHA-256 certificate & SPKI pinning helper for `URLSession` server-trust challenges.
///
/// Enforces OS trust chain validation (`SecTrustEvaluateWithError`) first (with optional OCSP/CRL revocation),
/// then verifies that the server leaf or intermediate chain matches a pinned Base64-encoded SHA-256 hash.
/// Supports RSA, ECDSA (P-256/P-384/P-521), Ed25519 (and arbitrary X.509 SPKI via DER extraction),
/// wildcard hosts (`*.example.com`), leaf/chain certificate pinning modes, monotonic uptime expiration,
/// fail-closed host enforcement, and emergency kill switch.
public struct BlazeCertificatePinning: Sendable, Equatable {
    public enum PinningMode: Sendable, Equatable {
        /// Validates the Base64-encoded SHA-256 hash of `SubjectPublicKeyInfo` (recommended for key rotation).
        case spki
        /// Validates the Base64-encoded SHA-256 hash of the DER-encoded X.509 certificate.
        case certificate
        /// Matches either a pinned SPKI SHA-256 or a pinned full-certificate SHA-256.
        case both
    }

    public let spkiSHA256Pins: Set<String>
    public let pinnedHosts: Set<String>
    public let expirationDate: Date?
    public let isEnabled: Bool
    public let pinningMode: PinningMode
    public let allHostsMustBeEvaluated: Bool
    public let enforceMonotonicExpiration: Bool
    public let enforceRevocationCheck: Bool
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
            enforceRevocationCheck: false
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
        enforceRevocationCheck: Bool = false
    ) {
        self.spkiSHA256Pins = spkiSHA256Pins
        self.pinnedHosts = Set(pinnedHosts.map { $0.lowercased() }.filter { !$0.isEmpty })
        self.expirationDate = expirationDate
        self.isEnabled = isEnabled
        self.pinningMode = pinningMode
        self.allHostsMustBeEvaluated = allHostsMustBeEvaluated
        self.enforceMonotonicExpiration = enforceMonotonicExpiration
        self.enforceRevocationCheck = enforceRevocationCheck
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
        guard isEnabled, !spkiSHA256Pins.isEmpty else {
            return allHostsMustBeEvaluated ? (.cancelAuthenticationChallenge, nil) : (.performDefaultHandling, nil)
        }
        if let monotonicDeadlineUptime, currentUptime >= monotonicDeadlineUptime {
            return (.performDefaultHandling, nil)
        }
        if let expirationDate, !enforceMonotonicExpiration, now >= expirationDate {
            return (.performDefaultHandling, nil)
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

        for certificate in chain {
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

    struct StreamRegistration: Sendable {
        let continuation: AsyncThrowingStream<Data, Error>.Continuation
        let requiredContentTypePrefix: String?
        let onResponse: (@Sendable (HTTPURLResponse) -> Void)?
    }

    final class UploadRegistration: @unchecked Sendable {
        var response: HTTPURLResponse?
        var data = Data()
        private let continuationLock: BlazeLock<CheckedContinuation<(data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?), Error>?>

        init(continuation: CheckedContinuation<(data: Data, response: HTTPURLResponse, metrics: URLSessionTaskMetrics?), Error>) {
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
        let requestID: UUID
        let destinationURL: URL
        let progress: @Sendable (BlazeTransferProgress) -> Void
        var pendingResult: Result<BlazeDownloadResult, Error>?
        private let continuationLock: BlazeLock<CheckedContinuation<BlazeDownloadResult, Error>?>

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

    private let redirectPolicy: BlazeRedirectPolicy
    private let sensitiveRedirectHeaders: Set<String>
    private let authenticationChallengeHandler: BlazeAuthenticationChallengeHandler?
    private let onBackgroundDownloadCompleted: (@Sendable (BlazeDownloadResult) -> Void)?
    private let captureBackendErrorBody: Bool
    private let metricsByTaskID = BlazeLock<[Int: URLSessionTaskMetrics]>([:])
    private let activeTaskIDs = BlazeLock<Set<Int>>([])
    private let taintedCrossOriginTaskIDs = BlazeLock<Set<Int>>([])
    private let redirectPolicyByTaskID = BlazeLock<[Int: BlazeRedirectPolicy]>([:])
    private let progressHandlersByTaskID = BlazeLock<[Int: @Sendable (BlazeTransferProgress) -> Void]>([:])
    private let streamByTaskID = BlazeLock<[Int: StreamRegistration]>([:])
    private let uploadByTaskID = BlazeLock<[Int: UploadRegistration]>([:])
    private let dataByTaskID = BlazeLock<[Int: UploadRegistration]>([:])
    private let downloadByTaskID = BlazeLock<[Int: DownloadRegistration]>([:])
    private let backgroundHandlerLock = BlazeLock<(@Sendable () -> Void)?>(nil)

    init(
        redirectPolicy: BlazeRedirectPolicy = .followAll,
        additionalSensitiveRedirectHeaders: Set<String> = [],
        authenticationChallengeHandler: BlazeAuthenticationChallengeHandler? = nil,
        onBackgroundDownloadCompleted: (@Sendable (BlazeDownloadResult) -> Void)? = nil,
        captureBackendErrorBody: Bool = false
    ) {
        self.redirectPolicy = redirectPolicy
        self.sensitiveRedirectHeaders = Self.defaultSensitiveRedirectHeaders.union(
            additionalSensitiveRedirectHeaders.map { $0.lowercased() }
        )
        self.authenticationChallengeHandler = authenticationChallengeHandler
        self.onBackgroundDownloadCompleted = onBackgroundDownloadCompleted
        self.captureBackendErrorBody = captureBackendErrorBody
    }

    internal var pendingMetricsCountForTesting: Int {
        metricsByTaskID.value.count
    }

    func setBackgroundCompletionHandler(_ handler: @escaping @Sendable () -> Void) {
        backgroundHandlerLock.setValue(handler)
    }

    func registerProgressHandler(
        forTaskIdentifier identifier: Int,
        handler: @escaping @Sendable (BlazeTransferProgress) -> Void
    ) {
        activeTaskIDs.withLock { _ = $0.insert(identifier) }
        progressHandlersByTaskID.withLock { $0[identifier] = handler }
    }

    func registerRedirectPolicy(forTaskIdentifier identifier: Int, policy: BlazeRedirectPolicy) {
        redirectPolicyByTaskID.withLock { $0[identifier] = policy }
    }

    func registerDataTask(
        forTaskIdentifier identifier: Int,
        registration: UploadRegistration
    ) {
        activeTaskIDs.withLock { _ = $0.insert(identifier) }
        dataByTaskID.withLock { $0[identifier] = registration }
    }

    func removeDataTask(forTaskIdentifier identifier: Int) -> UploadRegistration? {
        activeTaskIDs.withLock { _ = $0.remove(identifier) }
        taintedCrossOriginTaskIDs.withLock { _ = $0.remove(identifier) }
        redirectPolicyByTaskID.withLock { _ = $0.removeValue(forKey: identifier) }
        return dataByTaskID.withLock { $0.removeValue(forKey: identifier) }
    }

    func consumeMetrics(forTaskIdentifier identifier: Int) -> URLSessionTaskMetrics? {
        activeTaskIDs.withLock { _ = $0.remove(identifier) }
        progressHandlersByTaskID.withLock { _ = $0.removeValue(forKey: identifier) }
        return metricsByTaskID.withLock { $0.removeValue(forKey: identifier) }
    }

    func registerStream(
        forTaskIdentifier identifier: Int,
        requiredContentTypePrefix: String? = nil,
        onResponse: (@Sendable (HTTPURLResponse) -> Void)? = nil,
        continuation: AsyncThrowingStream<Data, Error>.Continuation
    ) {
        activeTaskIDs.withLock { _ = $0.insert(identifier) }
        streamByTaskID.withLock {
            $0[identifier] = StreamRegistration(
                continuation: continuation,
                requiredContentTypePrefix: requiredContentTypePrefix?.lowercased(),
                onResponse: onResponse
            )
        }
    }

    func removeStream(forTaskIdentifier identifier: Int) {
        activeTaskIDs.withLock { _ = $0.remove(identifier) }
        taintedCrossOriginTaskIDs.withLock { _ = $0.remove(identifier) }
        redirectPolicyByTaskID.withLock { _ = $0.removeValue(forKey: identifier) }
        _ = metricsByTaskID.withLock { $0.removeValue(forKey: identifier) }
        _ = streamByTaskID.withLock { $0.removeValue(forKey: identifier) }
    }

    func registerUpload(
        forTaskIdentifier identifier: Int,
        registration: UploadRegistration
    ) {
        activeTaskIDs.withLock { _ = $0.insert(identifier) }
        uploadByTaskID.withLock { $0[identifier] = registration }
    }

    func removeUpload(forTaskIdentifier identifier: Int) -> UploadRegistration? {
        activeTaskIDs.withLock { _ = $0.remove(identifier) }
        taintedCrossOriginTaskIDs.withLock { _ = $0.remove(identifier) }
        redirectPolicyByTaskID.withLock { _ = $0.removeValue(forKey: identifier) }
        _ = metricsByTaskID.withLock { $0.removeValue(forKey: identifier) }
        return uploadByTaskID.withLock { $0.removeValue(forKey: identifier) }
    }

    func registerDownload(
        forTaskIdentifier identifier: Int,
        registration: DownloadRegistration
    ) {
        activeTaskIDs.withLock { _ = $0.insert(identifier) }
        downloadByTaskID.withLock { $0[identifier] = registration }
    }

    func removeDownload(forTaskIdentifier identifier: Int) -> DownloadRegistration? {
        activeTaskIDs.withLock { _ = $0.remove(identifier) }
        taintedCrossOriginTaskIDs.withLock { _ = $0.remove(identifier) }
        redirectPolicyByTaskID.withLock { _ = $0.removeValue(forKey: identifier) }
        _ = metricsByTaskID.withLock { $0.removeValue(forKey: identifier) }
        return downloadByTaskID.withLock { $0.removeValue(forKey: identifier) }
    }

    // MARK: TLS & Authentication Challenges

    private func handleChallenge(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if let authenticationChallengeHandler {
            let (disposition, credential) = authenticationChallengeHandler(challenge)
            completionHandler(disposition, credential)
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
        let effectivePolicy = redirectPolicyByTaskID.value[taskID] ?? redirectPolicy
        let hopSource = response.url ?? task.currentRequest?.url ?? task.originalRequest?.url
        let matchesOriginal = Self.isSameOrigin(original: task.originalRequest?.url, redirected: request.url)
        let matchesCurrent = Self.isSameOrigin(original: hopSource, redirected: request.url)
        let sameOrigin = matchesOriginal && matchesCurrent

        let isTainted = taintedCrossOriginTaskIDs.withLock { tainted -> Bool in
            if !sameOrigin {
                tainted.insert(taskID)
                return true
            }
            return tainted.contains(taskID)
        }

        switch effectivePolicy {
        case .followAll:
            if sameOrigin && !isTainted {
                completionHandler(request)
            } else {
                var sanitized = request
                if let fields = sanitized.allHTTPHeaderFields {
                    for key in fields.keys where sensitiveRedirectHeaders.contains(key.lowercased()) {
                        sanitized.setValue(nil, forHTTPHeaderField: key)
                    }
                }
                completionHandler(sanitized)
            }
        case .deny:
            completionHandler(nil)
        case .followSameHostOnly:
            completionHandler((sameOrigin && !isTainted) ? request : nil)
        }
    }

    // MARK: Metrics & Upload Progress

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        let taskID = task.taskIdentifier
        guard activeTaskIDs.value.contains(taskID) else {
            return
        }
        metricsByTaskID.withLock { $0[taskID] = metrics }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        let taskID = task.taskIdentifier
        if let handler = progressHandlersByTaskID.value[taskID] {
            handler(BlazeTransferProgress(
                bytesTransferred: totalBytesSent,
                totalBytesExpected: totalBytesExpectedToSend
            ))
        }
    }

    // MARK: Data / Upload / Streaming Delegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        if let dataReg = dataByTaskID.value[dataTask.taskIdentifier] {
            dataReg.response = response as? HTTPURLResponse
            completionHandler(.allow)
            return
        }
        if let uploadReg = uploadByTaskID.value[dataTask.taskIdentifier] {
            uploadReg.response = response as? HTTPURLResponse
            completionHandler(.allow)
            return
        }

        guard let reg = streamByTaskID.value[dataTask.taskIdentifier] else {
            completionHandler(.allow)
            return
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            streamByTaskID.withLock { _ = $0.removeValue(forKey: dataTask.taskIdentifier) }
            reg.continuation.finish(throwing: BlazeError.invalidResponse)
            completionHandler(.cancel)
            return
        }
        reg.onResponse?(httpResponse)
        guard (200..<300).contains(httpResponse.statusCode) else {
            let headers = BlazeHeaderExtractor.extract(from: httpResponse)
            streamByTaskID.withLock { _ = $0.removeValue(forKey: dataTask.taskIdentifier) }
            reg.continuation.finish(
                throwing: BlazeError.backendFailure(statusCode: httpResponse.statusCode, headers: headers)
            )
            completionHandler(.cancel)
            return
        }
        if let requiredPrefix = reg.requiredContentTypePrefix {
            let headers = BlazeHeaderExtractor.extract(from: httpResponse)
            if let contentType = headers["Content-Type"]?.lowercased(),
               !contentType.hasPrefix(requiredPrefix) {
                streamByTaskID.withLock { _ = $0.removeValue(forKey: dataTask.taskIdentifier) }
                reg.continuation.finish(throwing: BlazeError.invalidResponse)
                completionHandler(.cancel)
                return
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if let dataReg = dataByTaskID.value[dataTask.taskIdentifier] {
            dataReg.data.append(data)
            if let handler = progressHandlersByTaskID.value[dataTask.taskIdentifier] {
                handler(BlazeTransferProgress(
                    bytesTransferred: Int64(dataReg.data.count),
                    totalBytesExpected: dataTask.countOfBytesExpectedToReceive
                ))
            }
            return
        }
        if let uploadReg = uploadByTaskID.value[dataTask.taskIdentifier] {
            uploadReg.data.append(data)
            return
        }
        if let reg = streamByTaskID.value[dataTask.taskIdentifier] {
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
        if let reg = downloadByTaskID.value[downloadTask.taskIdentifier] {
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
        // Hold `registration` in `downloadByTaskID` until `didCompleteWithError` fires so `didFinishCollecting`
        // metrics and task completion errors are deterministically synchronized and cleaned up without leaking.
        let registration = downloadByTaskID.value[downloadTask.taskIdentifier]

        guard let registration else {
            if let desc = downloadTask.taskDescription,
               let fallbackDest = URL(string: desc),
               fallbackDest.isFileURL,
               let httpResponse = downloadTask.response as? HTTPURLResponse,
               (200..<300).contains(httpResponse.statusCode) {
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
            registration.pendingResult = .failure(BlazeError.invalidResponse)
            return
        }

        let responseHeaders = BlazeHeaderExtractor.extract(from: httpResponse)
        guard (200..<300).contains(httpResponse.statusCode) else {
            let bodyData: Data?
            if captureBackendErrorBody,
               let handle = try? FileHandle(forReadingFrom: location) {
                defer { try? handle.close() }
                bodyData = try? handle.read(upToCount: Self.maxDownloadErrorBodyBytes)
            } else {
                bodyData = nil
            }
            registration.pendingResult = .failure(
                BlazeError.backendFailure(
                    statusCode: httpResponse.statusCode,
                    headers: responseHeaders,
                    bodyData: bodyData
                )
            )
            return
        }

        do {
            try Self.moveDownloadedFile(from: location, to: registration.destinationURL)
            registration.pendingResult = .success(
                BlazeDownloadResult(
                    requestID: registration.requestID,
                    fileURL: registration.destinationURL,
                    statusCode: httpResponse.statusCode,
                    headers: responseHeaders,
                    sourceURL: httpResponse.url
                )
            )
        } catch {
            registration.pendingResult = .failure(BlazeError.classify(error))
        }
    }

    private static func moveDownloadedFile(from location: URL, to destinationURL: URL) throws {
        let fm = FileManager.default
        let parent = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        try fm.moveItem(at: location, to: destinationURL)
    }

    // MARK: Task Completion & Background Session

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let taskID = task.taskIdentifier

        if let dataReg = dataByTaskID.withLock({ $0.removeValue(forKey: taskID) }) {
            let metrics = consumeMetrics(forTaskIdentifier: taskID)
            taintedCrossOriginTaskIDs.withLock { _ = $0.remove(taskID) }
            redirectPolicyByTaskID.withLock { _ = $0.removeValue(forKey: taskID) }
            if let error {
                dataReg.resume(with: .failure(error))
            } else if let httpResponse = dataReg.response ?? (task.response as? HTTPURLResponse) {
                dataReg.resume(with: .success((dataReg.data, httpResponse, metrics)))
            } else {
                dataReg.resume(with: .failure(BlazeError.invalidResponse))
            }
            return
        }

        if let uploadReg = uploadByTaskID.withLock({ $0.removeValue(forKey: taskID) }) {
            let metrics = consumeMetrics(forTaskIdentifier: taskID)
            taintedCrossOriginTaskIDs.withLock { _ = $0.remove(taskID) }
            redirectPolicyByTaskID.withLock { _ = $0.removeValue(forKey: taskID) }
            if let error {
                uploadReg.resume(with: .failure(error))
            } else if let httpResponse = uploadReg.response ?? (task.response as? HTTPURLResponse) {
                uploadReg.resume(with: .success((uploadReg.data, httpResponse, metrics)))
            } else {
                uploadReg.resume(with: .failure(BlazeError.invalidResponse))
            }
            return
        }

        if let streamReg = streamByTaskID.withLock({ $0.removeValue(forKey: taskID) }) {
            _ = consumeMetrics(forTaskIdentifier: taskID)
            taintedCrossOriginTaskIDs.withLock { _ = $0.remove(taskID) }
            redirectPolicyByTaskID.withLock { _ = $0.removeValue(forKey: taskID) }
            if let error {
                streamReg.continuation.finish(throwing: BlazeError.classify(error))
            } else {
                streamReg.continuation.finish()
            }
            return
        }

        if let downloadReg = downloadByTaskID.withLock({ $0.removeValue(forKey: taskID) }) {
            let metrics = consumeMetrics(forTaskIdentifier: taskID)
            taintedCrossOriginTaskIDs.withLock { _ = $0.remove(taskID) }
            redirectPolicyByTaskID.withLock { _ = $0.removeValue(forKey: taskID) }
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

        _ = consumeMetrics(forTaskIdentifier: taskID)
        taintedCrossOriginTaskIDs.withLock { _ = $0.remove(taskID) }
        redirectPolicyByTaskID.withLock { _ = $0.removeValue(forKey: taskID) }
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
}
