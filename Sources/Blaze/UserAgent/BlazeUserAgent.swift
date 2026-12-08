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
    private struct SystemMetadata: Sendable {
        let bundleAppName: String
        let bundleAppVersion: String
        let bundleBuildVersion: String
        let osVersion: String
        let osBuild: String

        static let cached: SystemMetadata = {
            let bundle = Bundle.main
            let appName = (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                ?? ProcessInfo.processInfo.processName
            let appVersion = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
                ?? "1.0.0"
            let buildVersion = (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
                ?? "1"
            let os = ProcessInfo.processInfo.operatingSystemVersion
            let osVersion = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
            let osBuild = BlazeUserAgentProvider.readOSBuildVersion()
            return SystemMetadata(
                bundleAppName: appName,
                bundleAppVersion: appVersion,
                bundleBuildVersion: buildVersion,
                osVersion: osVersion,
                osBuild: osBuild
            )
        }()
    }

    private struct ProviderState: Sendable {
        var config: BlazeUserAgentConfiguration
        var detectedNetworkType: String
        var cachedHeaderString: String?
    }

    private let stateLock: BlazeLock<ProviderState>
    private let monitor: NWPathMonitor
    private let monitorQueue = DispatchQueue(label: "com.blaze.useragent.nwpath", qos: .background)
    #if canImport(CoreTelephony) && !targetEnvironment(macCatalyst)
    private static let telephonyLock = BlazeLock<CTTelephonyNetworkInfo?>(nil)
    #endif

    public init(configuration: BlazeUserAgentConfiguration = .default, startMonitoring: Bool = true) {
        let initialNet = configuration.networkTypeOverride ?? "4G"
        self.stateLock = BlazeLock(
            ProviderState(
                config: configuration,
                detectedNetworkType: initialNet,
                cachedHeaderString: nil
            )
        )
        self.monitor = NWPathMonitor()

        if configuration.networkTypeOverride == nil && startMonitoring {
            let lock = self.stateLock
            self.monitor.pathUpdateHandler = { path in
                let nextType = Self.resolveNetworkType(for: path)
                lock.withLock { state in
                    guard state.detectedNetworkType != nextType else { return }
                    state.detectedNetworkType = nextType
                    state.cachedHeaderString = nil
                }
            }
            self.monitor.start(queue: monitorQueue)
        }
    }

    deinit {
        monitor.cancel()
    }

    /// Dynamically adds or updates a structured key/value token (e.g., `"Device"` / `"iPhone17,1"`).
    public func addToken(key: String, value: String) {
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty, !trimmedValue.isEmpty else { return }
        stateLock.withLock { state in
            state.config.additionalTokens[trimmedKey] = trimmedValue
            state.cachedHeaderString = nil
        }
    }

    /// Appends a raw custom suffix token (e.g. `"Scale/3.0"`).
    public func addCustomSuffix(_ suffix: String) {
        let trimmed = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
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
                state.detectedNetworkType = override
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

    private static func formatUserAgent(
        config: BlazeUserAgentConfiguration,
        detectedNetworkType: String
    ) -> String {
        let sys = SystemMetadata.cached
        let resolvedAppName = config.appName ?? sys.bundleAppName
        let appVersion = config.appVersionOverride ?? sys.bundleAppVersion
        let buildVersion = config.buildVersionOverride ?? sys.bundleBuildVersion
        let netType = config.networkTypeOverride ?? detectedNetworkType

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
                if let value = config.additionalTokens[key], !value.isEmpty {
                    components.append("\(key)/\(value)")
                }
            }
        }

        for suffix in config.rawCustomSuffixes where !suffix.isEmpty {
            components.append(suffix)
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

    private static func resolveNetworkType(for path: NWPath) -> String {
        resolveNetworkType(
            isSatisfied: path.status == .satisfied,
            isWiFi: path.usesInterfaceType(.wifi),
            isWiredEthernet: path.usesInterfaceType(.wiredEthernet),
            isCellular: path.usesInterfaceType(.cellular)
        )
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

    internal static func resolveCellularGeneration() -> String {
        #if canImport(CoreTelephony) && !targetEnvironment(macCatalyst)
        let technologies: Dictionary<String, String>.Values? = telephonyLock.withLock { cached in
            if cached == nil {
                cached = CTTelephonyNetworkInfo()
            }
            return cached?.serviceCurrentRadioAccessTechnology?.values
        }
        return resolveCellularGeneration(radioTechnology: technologies?.first)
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
