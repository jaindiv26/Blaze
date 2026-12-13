import Foundation

internal extension BlazeDefaultTrustDelegate {
    // MARK: - TLS & Authentication Challenges

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        BlazeAuthChallengeDispatcher.dispatch(
            challenge,
            handler: authenticationChallengeHandler,
            completionHandler: completionHandler
        )
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        BlazeAuthChallengeDispatcher.dispatch(
            challenge,
            handler: authenticationChallengeHandler,
            completionHandler: completionHandler
        )
    }

    // MARK: - Redirects

    internal static func isSameOrigin(original: URL?, redirected: URL?) -> Bool {
        BlazeRedirectSanitizer.isSameOrigin(original: original, redirected: redirected)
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

        let (effectivePolicy, alreadyTainted) = tasksLock.withLock { map -> (BlazeRedirectPolicy, Bool) in
            let entry = map[taskID] ?? TaskEntry()
            return (entry.redirectPolicy ?? redirectPolicy, entry.isTaintedCrossOrigin)
        }

        let evaluation = BlazeRedirectSanitizer.evaluate(
            originalRequestURL: task.originalRequest?.url,
            hopSourceURL: hopSource,
            proposedRequest: request,
            policy: effectivePolicy,
            sensitiveHeaders: sensitiveRedirectHeaders,
            alreadyTainted: alreadyTainted,
            markTainted: {
                tasksLock.withLock { map in
                    var entry = map[taskID] ?? TaskEntry()
                    entry.isTaintedCrossOrigin = true
                    map[taskID] = entry
                }
            }
        )

        if let redirectHandler {
            guard let candidate = evaluation.resolvedRequest else {
                completionHandler(nil)
                return
            }
            completionHandler(redirectHandler(response, candidate))
        } else {
            completionHandler(evaluation.resolvedRequest)
        }
    }
}
