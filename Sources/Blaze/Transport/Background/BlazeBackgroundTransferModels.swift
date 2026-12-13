import Foundation

/// Kind of persistent background transfer tracked by `BlazeBackgroundTransferManager`.
public enum BlazeBackgroundTransferKind: String, Codable, Sendable, Equatable {
    case download
    case upload
}

/// Logical sandbox base domain so persisted background transfer paths survive iOS container UUID rotations.
public enum BlazeSandboxBaseDomain: String, Codable, Sendable, Equatable {
    case documents
    case applicationSupport
    case caches
    case temporary
    case appGroup
}

/// Persistent metadata record saved to disk so background transfers survive app termination and relaunch.
public struct BlazeBackgroundTransferRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var taskIdentifier: Int
    public let kind: BlazeBackgroundTransferKind
    public let sourceURL: URL
    public let destinationURL: URL?
    public let stagingFileURL: URL?
    public let destinationBaseDomain: BlazeSandboxBaseDomain?
    public let destinationRelativePath: String?
    public let destinationAppGroupID: String?
    public let stagingFileName: String?
    public let createdAt: Date

    public init(
        id: UUID,
        taskIdentifier: Int,
        kind: BlazeBackgroundTransferKind,
        sourceURL: URL,
        destinationURL: URL?,
        stagingFileURL: URL?,
        destinationBaseDomain: BlazeSandboxBaseDomain? = nil,
        destinationRelativePath: String? = nil,
        destinationAppGroupID: String? = nil,
        stagingFileName: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.taskIdentifier = taskIdentifier
        self.kind = kind
        self.sourceURL = sourceURL
        self.destinationURL = destinationURL
        self.stagingFileURL = stagingFileURL
        self.destinationBaseDomain = destinationBaseDomain
        self.destinationRelativePath = destinationRelativePath
        self.destinationAppGroupID = destinationAppGroupID
        self.stagingFileName = stagingFileName
        self.createdAt = createdAt
    }

    internal func resolvedDestinationURL(fileManager: FileManager = .default) -> URL? {
        if let destinationBaseDomain, let destinationRelativePath {
            let root: URL?
            switch destinationBaseDomain {
            case .documents:
                root = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
            case .applicationSupport:
                root = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            case .caches:
                root = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            case .temporary:
                root = fileManager.temporaryDirectory
            case .appGroup:
                root = destinationAppGroupID.flatMap {
                    fileManager.containerURL(forSecurityApplicationGroupIdentifier: $0)
                }
            }
            if let root {
                return root.appendingPathComponent(destinationRelativePath)
            }
        }
        return destinationURL.map { BlazeRuntimeSupport.reresolvedContainerFileURL($0, fileManager: fileManager) }
    }

    internal func resolvedStagingFileURL(stagingDirectory: URL) -> URL? {
        if let stagingFileName, !stagingFileName.isEmpty {
            return stagingDirectory.appendingPathComponent(stagingFileName)
        }
        return stagingFileURL
    }

    internal static func decompose(
        url: URL,
        sharedContainerIdentifier: String?,
        fileManager: FileManager = .default
    ) -> (domain: BlazeSandboxBaseDomain?, relativePath: String?, appGroupID: String?) {
        guard url.isFileURL else { return (nil, nil, nil) }
        let standardizedPath = url.standardizedFileURL.path
        if let sharedContainerIdentifier,
           !sharedContainerIdentifier.isEmpty,
           let groupRoot = fileManager.containerURL(forSecurityApplicationGroupIdentifier: sharedContainerIdentifier)?.standardizedFileURL.path {
            let prefix = groupRoot.hasSuffix("/") ? groupRoot : (groupRoot + "/")
            if standardizedPath.hasPrefix(prefix) {
                return (.appGroup, String(standardizedPath.dropFirst(prefix.count)), sharedContainerIdentifier)
            }
        }
        let standardRoots: [(BlazeSandboxBaseDomain, URL?)] = [
            (.documents, fileManager.urls(for: .documentDirectory, in: .userDomainMask).first),
            (.applicationSupport, fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first),
            (.caches, fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first),
            (.temporary, fileManager.temporaryDirectory)
        ]
        for (domain, rootURL) in standardRoots {
            guard let rootPath = rootURL?.standardizedFileURL.path else { continue }
            let prefix = rootPath.hasSuffix("/") ? rootPath : (rootPath + "/")
            if standardizedPath.hasPrefix(prefix) {
                return (domain, String(standardizedPath.dropFirst(prefix.count)), nil)
            }
        }
        return (nil, nil, nil)
    }
}

/// Completion payload delivered when a background download or upload succeeds (including post-relaunch).
public struct BlazeBackgroundTransferCompletion: Sendable, Equatable {
    public let requestID: UUID
    public let taskIdentifier: Int
    public let kind: BlazeBackgroundTransferKind
    public let statusCode: Int
    public let headers: BlazeHeaders
    public let fileURL: URL?
    public let responseData: Data?
    public let sourceURL: URL?

    public init(
        requestID: UUID,
        taskIdentifier: Int,
        kind: BlazeBackgroundTransferKind,
        statusCode: Int,
        headers: BlazeHeaders,
        fileURL: URL?,
        responseData: Data?,
        sourceURL: URL?
    ) {
        self.requestID = requestID
        self.taskIdentifier = taskIdentifier
        self.kind = kind
        self.statusCode = statusCode
        self.headers = headers
        self.fileURL = fileURL
        self.responseData = responseData
        self.sourceURL = sourceURL
    }
}

/// Lifecycle event emitted by `BlazeBackgroundTransferManager`.
public enum BlazeBackgroundTransferEvent: Sendable {
    case progress(
        requestID: UUID,
        taskIdentifier: Int,
        kind: BlazeBackgroundTransferKind,
        progress: BlazeTransferProgress
    )
    case downloadCompleted(BlazeBackgroundTransferCompletion)
    case uploadCompleted(BlazeBackgroundTransferCompletion)
    case failed(
        requestID: UUID,
        taskIdentifier: Int,
        kind: BlazeBackgroundTransferKind,
        error: BlazeError
    )
}

/// Configuration for `BlazeBackgroundTransferManager`.
public struct BlazeBackgroundTransferConfiguration: Sendable {
    public var sessionIdentifier: String
    public var sharedContainerIdentifier: String?
    /// Optional explicit directory for manifest and upload staging storage (primarily for unit testing).
    public var storageDirectoryOverride: URL?
    public var isDiscretionary: Bool
    public var sessionSendsLaunchEvents: Bool
    public var allowsCellularAccess: Bool
    public var allowsExpensiveNetworkAccess: Bool
    public var allowsConstrainedNetworkAccess: Bool
    public var timeoutIntervalForResource: TimeInterval
    public var httpMaximumConnectionsPerHost: Int
    public var acceptableStatusCodes: ClosedRange<Int>
    public var redirectPolicy: BlazeRedirectPolicy
    public var additionalSensitiveRedirectHeaders: Set<String>
    public var authenticationChallengeHandler: BlazeAuthenticationChallengeHandler?
    /// Custom `URLProtocol` classes or test-mode ephemeral fallback.
    public var protocolClasses: [AnyClass]?
    internal var useEphemeralSessionForTesting: Bool

    public init(
        sessionIdentifier: String,
        sharedContainerIdentifier: String? = nil,
        storageDirectoryOverride: URL? = nil,
        isDiscretionary: Bool = false,
        sessionSendsLaunchEvents: Bool = true,
        allowsCellularAccess: Bool = true,
        allowsExpensiveNetworkAccess: Bool = true,
        allowsConstrainedNetworkAccess: Bool = true,
        timeoutIntervalForResource: TimeInterval = 60 * 60 * 24,
        httpMaximumConnectionsPerHost: Int = 4,
        acceptableStatusCodes: ClosedRange<Int> = 200...299,
        redirectPolicy: BlazeRedirectPolicy = .followAll,
        additionalSensitiveRedirectHeaders: Set<String> = [],
        authenticationChallengeHandler: BlazeAuthenticationChallengeHandler? = nil,
        protocolClasses: [AnyClass]? = nil
    ) {
        self.sessionIdentifier = sessionIdentifier
        self.sharedContainerIdentifier = sharedContainerIdentifier
        self.storageDirectoryOverride = storageDirectoryOverride
        self.isDiscretionary = isDiscretionary
        self.sessionSendsLaunchEvents = sessionSendsLaunchEvents
        self.allowsCellularAccess = allowsCellularAccess
        self.allowsExpensiveNetworkAccess = allowsExpensiveNetworkAccess
        self.allowsConstrainedNetworkAccess = allowsConstrainedNetworkAccess
        self.timeoutIntervalForResource = timeoutIntervalForResource
        self.httpMaximumConnectionsPerHost = max(1, httpMaximumConnectionsPerHost)
        self.acceptableStatusCodes = acceptableStatusCodes
        self.redirectPolicy = redirectPolicy
        self.additionalSensitiveRedirectHeaders = additionalSensitiveRedirectHeaders
        self.authenticationChallengeHandler = authenticationChallengeHandler
        self.protocolClasses = protocolClasses
        self.useEphemeralSessionForTesting = false
    }
}
