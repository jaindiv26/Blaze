import CryptoKit
import Foundation
import Security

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
