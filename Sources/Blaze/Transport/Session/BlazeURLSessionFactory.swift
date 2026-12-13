import Foundation

internal enum BlazeURLSessionFactory {
    static func makeConfiguration(
        backgroundIdentifier: String? = nil,
        sharedContainerIdentifier: String? = nil,
        requestTimeout: TimeInterval,
        resourceTimeout: TimeInterval,
        waitsForConnectivity: Bool,
        allowsConstrainedNetworkAccess: Bool,
        allowsUltraConstrainedNetworkAccess: Bool = true,
        allowsExpensiveNetworkAccess: Bool,
        allowsCellularAccess: Bool,
        httpMaximumConnectionsPerHost: Int,
        protocolClasses: [AnyClass]? = nil,
        isDiscretionary: Bool = false,
        sessionSendsLaunchEvents: Bool = true,
        modifier: (@Sendable (URLSessionConfiguration) -> Void)? = nil
    ) -> URLSessionConfiguration {
        let sessionConfig: URLSessionConfiguration
        if let backgroundIdentifier, !backgroundIdentifier.isEmpty {
            sessionConfig = URLSessionConfiguration.background(withIdentifier: backgroundIdentifier)
            sessionConfig.sessionSendsLaunchEvents = sessionSendsLaunchEvents
            sessionConfig.isDiscretionary = isDiscretionary
            if let sharedContainerIdentifier, !sharedContainerIdentifier.isEmpty {
                sessionConfig.sharedContainerIdentifier = sharedContainerIdentifier
            }
        } else {
            sessionConfig = URLSessionConfiguration.ephemeral
        }

        sessionConfig.timeoutIntervalForRequest = requestTimeout
        sessionConfig.timeoutIntervalForResource = resourceTimeout
        sessionConfig.waitsForConnectivity = waitsForConnectivity
        sessionConfig.allowsConstrainedNetworkAccess = allowsConstrainedNetworkAccess
        if #available(iOS 26.1, *) {
            sessionConfig.allowsUltraConstrainedNetworkAccess = allowsUltraConstrainedNetworkAccess
        }
        sessionConfig.allowsExpensiveNetworkAccess = allowsExpensiveNetworkAccess
        sessionConfig.allowsCellularAccess = allowsCellularAccess
        sessionConfig.httpMaximumConnectionsPerHost = max(1, httpMaximumConnectionsPerHost)
        sessionConfig.urlCache = nil
        sessionConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let protocolClasses, !protocolClasses.isEmpty {
            sessionConfig.protocolClasses = protocolClasses
        }
        modifier?(sessionConfig)
        return sessionConfig
    }
}
