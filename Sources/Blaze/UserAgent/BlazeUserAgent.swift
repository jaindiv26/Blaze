import Foundation
import Network
#if canImport(CoreTelephony) && !targetEnvironment(macCatalyst)
@preconcurrency import CoreTelephony
#endif

/// Configuration for building the global Blaze `User-Agent` header.
public struct BlazeUserAgentConfiguration: Sendable, Equatable {
    public var appName: String?
    public var appVersionOverride: String?
    public var buildVersionOverride: String?
    public var networkTypeOverride: String?
    public var additionalTokens: [String: String]
    public var rawCustomSuffixes: [String]

    public init(
        appName: String? = nil,
        appVersionOverride: String? = nil,
        buildVersionOverride: String? = nil,
        networkTypeOverride: String? = nil,
        additionalTokens: [String: String] = [:],
        rawCustomSuffixes: [String] = []
    ) {
        self.appName = appName
        self.appVersionOverride = appVersionOverride
        self.buildVersionOverride = buildVersionOverride
        self.networkTypeOverride = networkTypeOverride
        self.additionalTokens = additionalTokens
        self.rawCustomSuffixes = rawCustomSuffixes
    }

    public static let `default` = BlazeUserAgentConfiguration()
}

/// Observes live network transport type (`WiFi`, `5G`, `4G`, `3G`, `2G`, etc.)
/// and builds an extensible global `User-Agent` cached in memory with O(1) lock reads.
public final class BlazeUserAgentProvider: @unchecked Sendable {
    internal struct SystemMetadata: Sendable, Equatable {
        let bundleAppName: String
        let bundleAppVersion: String
        let bundleBuildVersion: String
        let osVersion: String
        let osBuild: String

        static let cached: SystemMetadata = BlazeUserAgentProvider.makeSystemMetadata(from: .main)
    }

    internal static func makeSystemMetadata(from bundle: Bundle) -> SystemMetadata {
        let appName = (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? ProcessInfo.processInfo.processName
        let appVersion = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            ?? "1.0.0"
        let buildVersion = (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
            ?? "1"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let osVersion = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        let osBuild = readOSBuildVersion()
        return SystemMetadata(
            bundleAppName: appName,
            bundleAppVersion: appVersion,
            bundleBuildVersion: buildVersion,
            osVersion: osVersion,
            osBuild: osBuild
        )
    }

    private struct ProviderState: Sendable {
        var config: BlazeUserAgentConfiguration
        var detectedNetworkType: String
        var isCellularActive: Bool
        var cachedHeaderString: String?
    }

    private struct UncheckedObserverToken: @unchecked Sendable {
        let raw: any NSObjectProtocol
    }

    private let stateLock: BlazeLock<ProviderState>
    private let monitor: NWPathMonitor
    private let monitorQueue = DispatchQueue(label: "com.blaze.useragent.nwpath", qos: .background)
    private let notificationTokensLock = BlazeLock<[UncheckedObserverToken]>([])
    #if canImport(CoreTelephony) && !targetEnvironment(macCatalyst)
    private static let telephonyLock = BlazeLock<CTTelephonyNetworkInfo?>(nil)

    private static func sharedTelephonyNetworkInfo() -> CTTelephonyNetworkInfo {
        telephonyLock.withLock { cached in
            if let existing = cached {
                return existing
            }
            let created = CTTelephonyNetworkInfo()
            cached = created
            return created
        }
    }
    #endif

    public init(configuration: BlazeUserAgentConfiguration = .default, startMonitoring: Bool = true) {
        let initialNet = configuration.networkTypeOverride ?? "4G"
        self.stateLock = BlazeLock(
            ProviderState(
                config: configuration,
                detectedNetworkType: initialNet,
                isCellularActive: false,
                cachedHeaderString: nil
            )
        )
        self.monitor = NWPathMonitor()

        if configuration.networkTypeOverride == nil && startMonitoring {
            let lock = self.stateLock
            self.monitor.pathUpdateHandler = { path in
                Self.applyPathStatus(
                    to: lock,
                    isSatisfied: path.status == .satisfied,
                    isWiFi: path.usesInterfaceType(.wifi),
                    isWiredEthernet: path.usesInterfaceType(.wiredEthernet),
                    isCellular: path.usesInterfaceType(.cellular)
                )
            }
            self.monitor.start(queue: monitorQueue)

            #if canImport(CoreTelephony) && !targetEnvironment(macCatalyst)
            _ = Self.sharedTelephonyNetworkInfo()
            let telephonyQueue = OperationQueue()
            telephonyQueue.name = "com.blaze.useragent.telephony"
            telephonyQueue.qualityOfService = .background
            telephonyQueue.maxConcurrentOperationCount = 1
            let token = NotificationCenter.default.addObserver(
                forName: .CTServiceRadioAccessTechnologyDidChange,
                object: nil,
                queue: telephonyQueue
            ) { [weak self] _ in
                self?.refreshCellularNetworkTypeIfActive()
            }
            self.notificationTokensLock.withLock { $0.append(UncheckedObserverToken(raw: token)) }
            #endif
        }
    }

    deinit {
        monitor.cancel()
        let tokens = notificationTokensLock.withLock { list -> [UncheckedObserverToken] in
            let copy = list
            list.removeAll()
            return copy
        }
        for token in tokens {
            NotificationCenter.default.removeObserver(token.raw)
        }
    }

    internal func applyPathStatus(
        isSatisfied: Bool,
        isWiFi: Bool,
        isWiredEthernet: Bool,
        isCellular: Bool
    ) {
        Self.applyPathStatus(
            to: stateLock,
            isSatisfied: isSatisfied,
            isWiFi: isWiFi,
            isWiredEthernet: isWiredEthernet,
            isCellular: isCellular
        )
    }

    private static func applyPathStatus(
        to lock: BlazeLock<ProviderState>,
        isSatisfied: Bool,
        isWiFi: Bool,
        isWiredEthernet: Bool,
        isCellular: Bool
    ) {
        let nextType = resolveNetworkType(
            isSatisfied: isSatisfied,
            isWiFi: isWiFi,
            isWiredEthernet: isWiredEthernet,
            isCellular: isCellular
        )
        let cellular = isSatisfied && !isWiFi && !isWiredEthernet && isCellular
        lock.withLock { state in
            state.isCellularActive = cellular
            guard state.detectedNetworkType != nextType else { return }
            state.detectedNetworkType = nextType
            state.cachedHeaderString = nil
        }
    }

    internal func refreshCellularNetworkTypeIfActive(resolvedCellularGeneration: String? = nil) {
        let shouldResolve = stateLock.withLock { state in
            state.config.networkTypeOverride == nil && state.isCellularActive
        }
        guard shouldResolve else { return }
        let nextType = resolvedCellularGeneration ?? Self.resolveCellularGeneration()
        stateLock.withLock { state in
            guard state.config.networkTypeOverride == nil,
                  state.isCellularActive,
                  state.detectedNetworkType != nextType else { return }
            state.detectedNetworkType = nextType
            state.cachedHeaderString = nil
        }
    }

    /// Dynamically adds or updates a structured key/value token (e.g., `"Device"` / `"iPhone17,1"`).
    public func addToken(key: String, value: String) {
        let trimmedKey = Self.sanitizeProductComponent(key)
        let trimmedValue = Self.sanitizeProductComponent(value)
        guard !trimmedKey.isEmpty, !trimmedValue.isEmpty else { return }
        stateLock.withLock { state in
            state.config.additionalTokens[trimmedKey] = trimmedValue
            state.cachedHeaderString = nil
        }
    }

    /// Appends a raw custom suffix token (e.g. `"Scale/3.0"`).
    public func addCustomSuffix(_ suffix: String) {
        let trimmed = Self.sanitizeToken(suffix)
        guard !trimmed.isEmpty else { return }
        stateLock.withLock { state in
            state.config.rawCustomSuffixes.append(trimmed)
            state.cachedHeaderString = nil
        }
    }

    /// Updates the full User-Agent configuration at runtime.
    public func updateConfiguration(_ update: (inout BlazeUserAgentConfiguration) -> Void) {
        stateLock.withLock { state in
            update(&state.config)
            if let override = state.config.networkTypeOverride {
                state.detectedNetworkType = Self.sanitizeProductComponent(override)
            }
            state.cachedHeaderString = nil
        }
    }

    /// Returns the detected or overridden network type string (e.g., `"WiFi"`, `"5G"`, `"4G"`).
    public var networkType: String {
        stateLock.withLock { state in
            state.config.networkTypeOverride ?? state.detectedNetworkType
        }
    }

    /// Returns the cached `User-Agent` header value, rebuilding only when inputs change.
    public func userAgentString() -> String {
        stateLock.withLock { state in
            if let cached = state.cachedHeaderString {
                return cached
            }
            let built = Self.formatUserAgent(
                config: state.config,
                detectedNetworkType: state.detectedNetworkType
            )
            state.cachedHeaderString = built
            return built
        }
    }

    /// Reads Darwin `kern.osversion` (cached once for the process lifetime).
    public static func osBuildVersion() -> String {
        SystemMetadata.cached.osBuild
    }

    private static func sanitizeToken(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Ensures product-token names and values contain no internal whitespace so RFC 9110 `User-Agent`
    /// tokens remain unambiguous.
    private static func sanitizeProductComponent(_ raw: String) -> String {
        sanitizeToken(raw)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: "_")
    }

    private static func formatUserAgent(
        config: BlazeUserAgentConfiguration,
        detectedNetworkType: String
    ) -> String {
        let sys = SystemMetadata.cached
        let resolvedAppName = sanitizeProductComponent(config.appName ?? sys.bundleAppName)
        let appVersion = sanitizeProductComponent(config.appVersionOverride ?? sys.bundleAppVersion)
        let buildVersion = sanitizeProductComponent(config.buildVersionOverride ?? sys.bundleBuildVersion)
        let netType = sanitizeProductComponent(config.networkTypeOverride ?? detectedNetworkType)

        var components: [String] = [
            "\(resolvedAppName)/\(appVersion)",
            "Build/\(buildVersion)",
            "Network/\(netType)",
            "iOS/\(sys.osVersion)",
            "iOSBuild/\(sys.osBuild)",
            "Blaze/\(BlazeMetadata.version)"
        ]

        if !config.additionalTokens.isEmpty {
            let sortedExtra = config.additionalTokens.keys.sorted()
            for key in sortedExtra {
                let safeKey = sanitizeProductComponent(key)
                if let rawVal = config.additionalTokens[key] {
                    let safeVal = sanitizeProductComponent(rawVal)
                    if !safeKey.isEmpty, !safeVal.isEmpty {
                        components.append("\(safeKey)/\(safeVal)")
                    }
                }
            }
        }

        for rawSuffix in config.rawCustomSuffixes {
            let suffix = sanitizeToken(rawSuffix)
            if !suffix.isEmpty {
                components.append(suffix)
            }
        }

        return components.joined(separator: " ")
    }

    private static func readOSBuildVersion() -> String {
        var size = 0
        sysctlbyname("kern.osversion", nil, &size, nil, 0)
        guard size > 0 else { return "Unknown" }
        var buffer = [CChar](repeating: 0, count: size)
        sysctlbyname("kern.osversion", &buffer, &size, nil, 0)
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    internal static func resolveNetworkType(
        isSatisfied: Bool,
        isWiFi: Bool,
        isWiredEthernet: Bool,
        isCellular: Bool
    ) -> String {
        guard isSatisfied else {
            return "Offline"
        }
        if isWiFi {
            return "WiFi"
        }
        if isWiredEthernet {
            return "Ethernet"
        }
        if isCellular {
            return resolveCellularGeneration()
        }
        return "4G"
    }

    internal static func selectRadioTechnology(
        dataServiceIdentifier: String?,
        radioTechnologiesByService: [String: String]?
    ) -> String? {
        if let dataID = dataServiceIdentifier, let preferred = radioTechnologiesByService?[dataID] {
            return preferred
        }
        return radioTechnologiesByService?.values.first
    }

    internal static func resolveCellularGeneration() -> String {
        #if canImport(CoreTelephony) && !targetEnvironment(macCatalyst)
        let info = sharedTelephonyNetworkInfo()
        let selectedTech = selectRadioTechnology(
            dataServiceIdentifier: info.dataServiceIdentifier,
            radioTechnologiesByService: info.serviceCurrentRadioAccessTechnology
        )
        return resolveCellularGeneration(radioTechnology: selectedTech)
        #else
        return "4G"
        #endif
    }

    internal static func resolveCellularGeneration(radioTechnology: String?) -> String {
        #if canImport(CoreTelephony) && !targetEnvironment(macCatalyst)
        if let tech = radioTechnology {
            if #available(iOS 14.1, *) {
                if tech == CTRadioAccessTechnologyNRNSA || tech == CTRadioAccessTechnologyNR {
                    return "5G"
                }
            }
            switch tech {
            case CTRadioAccessTechnologyLTE:
                return "4G"
            case CTRadioAccessTechnologyWCDMA,
                 CTRadioAccessTechnologyHSDPA,
                 CTRadioAccessTechnologyHSUPA,
                 CTRadioAccessTechnologyCDMAEVDORev0,
                 CTRadioAccessTechnologyCDMAEVDORevA,
                 CTRadioAccessTechnologyCDMAEVDORevB,
                 CTRadioAccessTechnologyeHRPD:
                return "3G"
            case CTRadioAccessTechnologyGPRS,
                 CTRadioAccessTechnologyEdge,
                 CTRadioAccessTechnologyCDMA1x:
                return "2G"
            default:
                return "4G"
            }
        }
        #endif
        return "4G"
    }
}
