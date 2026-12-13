import Foundation
import Security

internal final class BlazeHTTP3CooldownStore: Sendable {
    private let cooldownByHost = BlazeLock<[String: ContinuousClock.Instant]>([:])
    private let cooldownDuration: TimeInterval

    init(cooldownDuration: TimeInterval) {
        self.cooldownDuration = max(0, cooldownDuration)
    }

    func isHTTP3Allowed(forHost host: String?) -> Bool {
        guard let host = host?.lowercased(), !host.isEmpty else { return true }
        let now = ContinuousClock.now
        return cooldownByHost.withLock { map in
            guard let expiry = map[host] else { return true }
            if now >= expiry {
                map.removeValue(forKey: host)
                return true
            }
            return false
        }
    }

    func recordFallbackCooldown(forHost host: String?) {
        guard cooldownDuration > 0, let host = host?.lowercased(), !host.isEmpty else { return }
        let now = ContinuousClock.now
        let expiry = now + .seconds(cooldownDuration)
        cooldownByHost.withLock { map in
            if map.count >= 64 {
                map = map.filter { now < $0.value }
            }
            map[host] = expiry
        }
    }

    static func isRequestIdempotentForFallback(_ request: URLRequest) -> Bool {
        let methodString = (request.httpMethod ?? "GET").uppercased()
        if let method = BlazeHTTPMethod(rawValue: methodString), method.isIdempotent {
            return true
        }
        if let idempotencyKey = request.value(forHTTPHeaderField: "Idempotency-Key"), !idempotencyKey.isEmpty {
            return true
        }
        if let xIdempotencyKey = request.value(forHTTPHeaderField: "X-Idempotency-Key"), !xIdempotencyKey.isEmpty {
            return true
        }
        return false
    }

    static func shouldTriggerFallback(_ error: Error) -> Bool {
        if error is BlazeError {
            return false
        }
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .timedOut,
             .cannotConnectToHost,
             .networkConnectionLost:
            return true
        case .secureConnectionFailed:
            // Do not blindly retry if an explicit TLS pinning/trust cancellation rejected the peer.
            let nsError = urlError as NSError
            if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
               underlying.code == Int(errSecAuthFailed) || underlying.domain == NSOSStatusErrorDomain {
                return false
            }
            return true
        default:
            return false
        }
    }

    func performWithFallback<T: Sendable>(
        _ adapted: URLRequest,
        operation: @escaping @Sendable (URLRequest) async throws -> T
    ) async throws -> T {
        do {
            return try await operation(adapted)
        } catch {
            guard adapted.assumesHTTP3Capable,
                  Self.isRequestIdempotentForFallback(adapted),
                  Self.shouldTriggerFallback(error) else {
                throw error
            }
            recordFallbackCooldown(forHost: adapted.url?.host)
            var fallbackRequest = adapted
            fallbackRequest.assumesHTTP3Capable = false
            return try await operation(fallbackRequest)
        }
    }
}
