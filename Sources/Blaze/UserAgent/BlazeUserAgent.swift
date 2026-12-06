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
/// and builds an extensible global `User-Agent` containing app version, build version,
/// network type, iOS OS & build version, and caller-supplied custom tokens.
public final class BlazeUserAgentProvider: @unchecked Sendable {
    private let configuration: BlazeLock<BlazeUserAgentConfiguration>
    private let currentNetworkType = BlazeLock<String>("4G")
    private let monitor: NWPathMonitor
    private let monitorQueue = DispatchQueue(label: "com.blaze.useragent.nwpath", qos: .background)
    #if canImport(CoreTelephony) && !targetEnvironment(macCatalyst)
    private static let telephonyLock = BlazeLock<CTTelephonyNetworkInfo?>(nil)
    #endif

    public init(configuration: BlazeUserAgentConfiguration = .default, startMonitoring: Bool = true) {
        self.configuration = BlazeLock(configuration)
        self.monitor = NWPathMonitor()

        if let override = configuration.networkTypeOverride {
            self.currentNetworkType.setValue(override)
        } else if startMonitoring {
            let networkLock = self.currentNetworkType
            self.monitor.pathUpdateHandler = { path in
                networkLock.setValue(Self.resolveNetworkType(for: path))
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
        configuration.withLock { config in
            config.additionalTokens[trimmedKey] = trimmedValue
        }
    }

    /// Appends a raw custom suffix token (e.g. `"Scale/3.0"`).
    public func addCustomSuffix(_ suffix: String) {
        let trimmed = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        configuration.withLock { config in
            config.rawCustomSuffixes.append(trimmed)
        }
    }

    /// Updates the full User-Agent configuration at runtime.
    public func updateConfiguration(_ update: (inout BlazeUserAgentConfiguration) -> Void) {
        configuration.withLock { config in
            update(&config)
            if let override = config.networkTypeOverride {
                currentNetworkType.setValue(override)
            }
        }
    }

    /// Returns the detected or overridden network type string (e.g., `"WiFi"`, `"5G"`, `"4G"`).
    public var networkType: String {
        if let override = configuration.value.networkTypeOverride {
            return override
        }
        return currentNetworkType.value
    }

    /// Builds the complete `User-Agent` header value.
    public func userAgentString() -> String {
        let config = configuration.value
        let bundle = Bundle.main

        let resolvedAppName = config.appName
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? ProcessInfo.processInfo.processName

        let appVersion = config.appVersionOverride
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            ?? "1.0.0"

        let buildVersion = config.buildVersionOverride
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
            ?? "1"

        let os = ProcessInfo.processInfo.operatingSystemVersion
        let osVersion = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        let osBuild = Self.osBuildVersion()
        let netType = config.networkTypeOverride ?? currentNetworkType.value

        var components: [String] = [
            "\(resolvedAppName)/\(appVersion)",
            "Build/\(buildVersion)",
            "Network/\(netType)",
            "iOS/\(osVersion)",
            "iOSBuild/\(osBuild)",
            "Blaze/\(BlazeMetadata.version)"
        ]

        let sortedExtra = config.additionalTokens.keys.sorted()
        for key in sortedExtra {
            if let value = config.additionalTokens[key], !value.isEmpty {
                components.append("\(key)/\(value)")
            }
        }

        for suffix in config.rawCustomSuffixes where !suffix.isEmpty {
            components.append(suffix)
        }

        return components.joined(separator: " ")
    }

    /// Reads Darwin `kern.osversion` (e.g. `22C152`).
    public static func osBuildVersion() -> String {
        var size = 0
        sysctlbyname("kern.osversion", nil, &size, nil, 0)
        guard size > 0 else { return "Unknown" }
        var buffer = [CChar](repeating: 0, count: size)
        sysctlbyname("kern.osversion", &buffer, &size, nil, 0)
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func resolveNetworkType(for path: NWPath) -> String {
        guard path.status == .satisfied else {
            return "Offline"
        }
        if path.usesInterfaceType(.wifi) {
            return "WiFi"
        }
        if path.usesInterfaceType(.wiredEthernet) {
            return "Ethernet"
        }
        if path.usesInterfaceType(.cellular) {
            return resolveCellularGeneration()
        }
        return "4G"
    }

    private static func resolveCellularGeneration() -> String {
        #if canImport(CoreTelephony) && !targetEnvironment(macCatalyst)
        let technologies: Dictionary<String, String>.Values? = telephonyLock.withLock { cached in
            if cached == nil {
                cached = CTTelephonyNetworkInfo()
            }
            return cached?.serviceCurrentRadioAccessTechnology?.values
        }
        if let tech = technologies?.first {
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
