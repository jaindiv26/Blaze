import Foundation

/// Challenge handler hook invoked on `URLSession` authentication / TLS trust challenges.
public typealias BlazeAuthenticationChallengeHandler = @Sendable (URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?)

internal enum BlazeAuthChallengeDispatcher {
    private static let challengeQueue = DispatchQueue(
        label: "com.blaze.auth.challenge",
        qos: .userInitiated,
        attributes: .concurrent
    )

    static func dispatch(
        _ challenge: URLAuthenticationChallenge,
        handler: BlazeAuthenticationChallengeHandler?,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard let handler else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        challengeQueue.async {
            let (disposition, credential) = handler(challenge)
            completionHandler(disposition, credential)
        }
    }
}
