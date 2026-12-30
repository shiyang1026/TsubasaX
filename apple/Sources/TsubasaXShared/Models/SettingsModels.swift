import Foundation

public enum ThemePreference: String, Codable, Sendable, CaseIterable, Identifiable {
    case system
    case light
    case dark

    public var id: String {
        rawValue
    }
}

public enum AppLanguage: String, Codable, Sendable, CaseIterable, Identifiable {
    case system
    case zhCN = "zh-cn"
    case en
    case ja

    public var id: String {
        rawValue
    }

    public var displayTitle: String {
        switch self {
        case .system: return "跟随系统"
        case .zhCN: return "简体中文"
        case .en: return "English"
        case .ja: return "日本語"
        }
    }

    public var localeIdentifier: String? {
        switch self {
        case .system: return nil
        case .zhCN: return "zh-Hans"
        case .en: return "en"
        case .ja: return "ja"
        }
    }

    public var resolvedCode: String {
        switch self {
        case .zhCN:
            return "zh-Hans"
        case .en:
            return "en"
        case .ja:
            return "ja"
        case .system:
            let preferred = Locale.preferredLanguages.first?.lowercased() ?? "zh-hans"
            if preferred.hasPrefix("ja") { return "ja" }
            if preferred.hasPrefix("en") { return "en" }
            return "zh-Hans"
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self))?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            ?? ""
        switch raw {
        case "system": self = .system
        case "en", "en-us", "en-gb": self = .en
        case "ja", "ja-jp": self = .ja
        case "zh-cn", "zh-hans", "zh_cn", "zh": self = .zhCN
        default: self = .system
        }
    }
}

public enum OutboundMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case rule
    case global
    case direct

    public var id: String {
        rawValue
    }

    public var clashModeName: String {
        switch self {
        case .rule:
            return "Rule"
        case .global:
            return "Global"
        case .direct:
            return "Direct"
        }
    }

    public static func fromClashMode(_ raw: String) -> OutboundMode {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "global":
            return .global
        case "direct":
            return .direct
        default:
            return .rule
        }
    }
}

public enum SubscriptionCadence: String, Codable, Sendable, CaseIterable, Identifiable {
    case manual
    case every6Hours = "every_6_hours"
    case daily
    case weekly

    public var id: String {
        rawValue
    }

    public var intervalSeconds: TimeInterval? {
        switch self {
        case .manual:
            return nil
        case .every6Hours:
            return 6 * 3600
        case .daily:
            return 24 * 3600
        case .weekly:
            return 7 * 24 * 3600
        }
    }
}

public enum RulesetCadence: String, Codable, Sendable, CaseIterable, Identifiable {
    case manual
    case daily
    case weekly

    public var id: String {
        rawValue
    }

    public var intervalSeconds: TimeInterval? {
        switch self {
        case .manual:
            return nil
        case .daily:
            return 24 * 3600
        case .weekly:
            return 7 * 24 * 3600
        }
    }
}

public enum RemoteDNSProtocol: String, Codable, Sendable, CaseIterable, Identifiable {
    case doh
    case dot
    case doq

    public var id: String {
        rawValue
    }
}

public enum DirectDNSProtocol: String, Codable, Sendable, CaseIterable, Identifiable {
    case doh
    case dot
    case udp
    case local

    public var id: String {
        rawValue
    }
}

public enum IOSTUNStack: String, Codable, Sendable, CaseIterable, Identifiable {
    case gvisor
    case system

    public var id: String {
        rawValue
    }
}

public struct DNSSettings: Codable, Sendable, Equatable {
    public var disableFakeIP: Bool
    public var fakeIPv4Range: String
    public var fakeIPv6Range: String
    public var remoteProtocol: RemoteDNSProtocol
    public var remoteServer: String
    public var directProtocol: DirectDNSProtocol
    public var directServer: String
    public var bootstrapServer: String
    public var enableIPv6: Bool

    public init(
        disableFakeIP: Bool = false,
        fakeIPv4Range: String = TsubasaXConstants.defaultFakeIPv4,
        fakeIPv6Range: String = TsubasaXConstants.defaultFakeIPv6,
        remoteProtocol: RemoteDNSProtocol = .doh,
        remoteServer: String = "1.1.1.1",
        directProtocol: DirectDNSProtocol = .doh,
        directServer: String = "223.5.5.5",
        bootstrapServer: String = "",
        enableIPv6: Bool = false
    ) {
        self.disableFakeIP = disableFakeIP
        self.fakeIPv4Range = fakeIPv4Range
        self.fakeIPv6Range = fakeIPv6Range
        self.remoteProtocol = remoteProtocol
        self.remoteServer = remoteServer
        self.directProtocol = directProtocol
        self.directServer = directServer
        self.bootstrapServer = bootstrapServer
        self.enableIPv6 = enableIPv6
    }
}

public struct MobileNetworkSettings: Codable, Sendable, Equatable {
    public var tunStack: IOSTUNStack
    public var conservativeMTU: Bool
    public var includeAllNetworks: Bool
    public var excludeLocalNetworks: Bool
    public var excludeAPNs: Bool
    public var excludeCellularServices: Bool
    public var onDemandEnabled: Bool
    public var tunIPv4Address: String
    public var tunIPv6Address: String

    public var effectiveMTU: UInt32 {
        conservativeMTU ? TsubasaXConstants.conservativeTunMTU : TsubasaXConstants.defaultIOSTunMTU
    }

    public init(
        tunStack: IOSTUNStack = .system,
        conservativeMTU: Bool = false,
        includeAllNetworks: Bool = false,
        excludeLocalNetworks: Bool = true,
        excludeAPNs: Bool = true,
        excludeCellularServices: Bool = true,
        onDemandEnabled: Bool = false,
        tunIPv4Address: String = TsubasaXConstants.defaultTunIPv4,
        tunIPv6Address: String = TsubasaXConstants.defaultTunIPv6
    ) {
        self.tunStack = tunStack
        self.conservativeMTU = conservativeMTU
        self.includeAllNetworks = includeAllNetworks
        self.excludeLocalNetworks = excludeLocalNetworks
        self.excludeAPNs = excludeAPNs
        self.excludeCellularServices = excludeCellularServices
        self.onDemandEnabled = onDemandEnabled
        self.tunIPv4Address = tunIPv4Address
        self.tunIPv6Address = tunIPv6Address
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tunStack = try c.decodeIfPresent(IOSTUNStack.self, forKey: .tunStack) ?? .system
        conservativeMTU = try c.decodeIfPresent(Bool.self, forKey: .conservativeMTU) ?? false
        includeAllNetworks = try c.decodeIfPresent(Bool.self, forKey: .includeAllNetworks) ?? false
        excludeLocalNetworks = try c.decodeIfPresent(Bool.self, forKey: .excludeLocalNetworks) ?? true
        excludeAPNs = try c.decodeIfPresent(Bool.self, forKey: .excludeAPNs) ?? true
        excludeCellularServices = try c.decodeIfPresent(Bool.self, forKey: .excludeCellularServices) ?? true
        onDemandEnabled = try c.decodeIfPresent(Bool.self, forKey: .onDemandEnabled) ?? false
        tunIPv4Address = try c.decodeIfPresent(String.self, forKey: .tunIPv4Address) ?? TsubasaXConstants.defaultTunIPv4
        tunIPv6Address = try c.decodeIfPresent(String.self, forKey: .tunIPv6Address) ?? TsubasaXConstants.defaultTunIPv6
    }
}

public enum DesktopInboundMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case off
    case systemProxy = "system_proxy"
    case tun

    public var id: String {
        rawValue
    }
}

public enum ShellExportFormat: String, Codable, Sendable, CaseIterable, Identifiable {
    case zshBash = "zsh_bash"
    case fish

    public var id: String {
        rawValue
    }
}

public struct DesktopNetworkSettings: Codable, Sendable, Equatable {
    public static let defaultBypassDomains: [String] = [
        "127.0.0.1",
        "::1",
        "localhost",
        "*.localhost",
        "*.local",
        "*.home.arpa",
        "*.lan",
        "10.0.0.0/8",
        "172.16.0.0/12",
        "192.168.0.0/16",
        "169.254.0.0/16",
        "100.64.0.0/10",
        "captive.apple.com",
        "timestamp.apple.com",
    ]

    public static let defaultMacOSTUNExcludeIPv4: [String] = [
        "10.0.0.0/8",
        "100.64.0.0/10",
        "127.0.0.0/8",
        "169.254.0.0/16",
        "172.16.0.0/12",
        "192.168.0.0/16",
        "224.0.0.0/4",
        "255.255.255.255/32",
    ]

    public static let defaultMacOSTUNExcludeIPv6: [String] = [
        "fd00::/8",
        "fe80::/10",
        "ff00::/8",
    ]

    public var inboundMode: DesktopInboundMode
    public var mixedPort: UInt16
    public var allowLAN: Bool
    public var lanDevices: [LANDeviceKey]
    public var lanAllowCIDRs: [String]
    public var systemProxyBypassDomains: [String]
    public var excludeLocalAndContinuityInTUN: Bool
    public var tunStrictRoute: Bool
    public var tunMTU: UInt16
    public var tunInterfaceName: String

    public init(
        inboundMode: DesktopInboundMode = .systemProxy,
        mixedPort: UInt16 = 7890,
        allowLAN: Bool = false,
        lanDevices: [LANDeviceKey] = [],
        lanAllowCIDRs: [String] = [],
        systemProxyBypassDomains: [String] = DesktopNetworkSettings.defaultBypassDomains,
        excludeLocalAndContinuityInTUN: Bool = true,
        tunStrictRoute: Bool = true,
        tunMTU: UInt16 = 1500,
        tunInterfaceName: String = "utun"
    ) {
        self.inboundMode = inboundMode
        self.mixedPort = mixedPort
        self.allowLAN = allowLAN
        self.lanDevices = lanDevices
        self.lanAllowCIDRs = lanAllowCIDRs
        self.systemProxyBypassDomains = systemProxyBypassDomains
        self.excludeLocalAndContinuityInTUN = excludeLocalAndContinuityInTUN
        self.tunStrictRoute = tunStrictRoute
        self.tunMTU = tunMTU
        self.tunInterfaceName = tunInterfaceName
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        inboundMode = try c.decodeIfPresent(DesktopInboundMode.self, forKey: .inboundMode) ?? .systemProxy
        mixedPort = try c.decodeIfPresent(UInt16.self, forKey: .mixedPort) ?? 7890
        allowLAN = try c.decodeIfPresent(Bool.self, forKey: .allowLAN) ?? false
        lanDevices = try c.decodeIfPresent([LANDeviceKey].self, forKey: .lanDevices) ?? []
        lanAllowCIDRs = try c.decodeIfPresent([String].self, forKey: .lanAllowCIDRs) ?? []
        systemProxyBypassDomains = try c.decodeIfPresent([String].self, forKey: .systemProxyBypassDomains)
            ?? DesktopNetworkSettings.defaultBypassDomains
        excludeLocalAndContinuityInTUN = try c.decodeIfPresent(Bool.self, forKey: .excludeLocalAndContinuityInTUN)
            ?? true
        tunStrictRoute = try c.decodeIfPresent(Bool.self, forKey: .tunStrictRoute) ?? true
        tunMTU = try c.decodeIfPresent(UInt16.self, forKey: .tunMTU) ?? 1500
        tunInterfaceName = try c.decodeIfPresent(String.self, forKey: .tunInterfaceName) ?? "utun"
    }
}

public struct DesktopPreferences: Codable, Sendable, Equatable {
    public var hideDockOnWindowClose: Bool
    public var showMenuBarSpeed: Bool
    public var launchAtLogin: Bool
    public var confirmQuitWhenActive: Bool
    public var shellExportFormat: ShellExportFormat
    public var autoCheckUpdates: Bool
    public var autoDownloadUpdates: Bool

    public init(
        hideDockOnWindowClose: Bool = true,
        showMenuBarSpeed: Bool = false,
        launchAtLogin: Bool = false,
        confirmQuitWhenActive: Bool = false,
        shellExportFormat: ShellExportFormat = .zshBash,
        autoCheckUpdates: Bool = true,
        autoDownloadUpdates: Bool = false
    ) {
        self.hideDockOnWindowClose = hideDockOnWindowClose
        self.showMenuBarSpeed = showMenuBarSpeed
        self.launchAtLogin = launchAtLogin
        self.confirmQuitWhenActive = confirmQuitWhenActive
        self.shellExportFormat = shellExportFormat
        self.autoCheckUpdates = autoCheckUpdates
        self.autoDownloadUpdates = autoDownloadUpdates
    }
}

public struct AppSettings: Codable, Sendable, Equatable {
    public static let defaultLogLevel = "warn"

    public var theme: ThemePreference
    public var language: AppLanguage
    public var outboundMode: OutboundMode
    public var rulesetCadence: RulesetCadence
    public var urlTestURL: String
    public var logLevel: String
    public var dns: DNSSettings
    public var mobileNetwork: MobileNetworkSettings
    public var desktopNetwork: DesktopNetworkSettings
    public var desktopPreferences: DesktopPreferences
    public var protocolDefaults: TsubasaProtocolOptions?
    public var mesh: MeshSettings
    public var onboardingCompleted: Bool

    public init(
        theme: ThemePreference = .system,
        language: AppLanguage = .zhCN,
        outboundMode: OutboundMode = .rule,
        rulesetCadence: RulesetCadence = .weekly,
        urlTestURL: String = TsubasaXConstants.defaultURLTest,
        logLevel: String = AppSettings.defaultLogLevel,
        dns: DNSSettings = DNSSettings(),
        mobileNetwork: MobileNetworkSettings = MobileNetworkSettings(),
        desktopNetwork: DesktopNetworkSettings = DesktopNetworkSettings(),
        desktopPreferences: DesktopPreferences = DesktopPreferences(),
        protocolDefaults: TsubasaProtocolOptions? = nil,
        mesh: MeshSettings = MeshSettings(),
        onboardingCompleted: Bool = false
    ) {
        self.theme = theme
        self.language = language
        self.outboundMode = outboundMode
        self.rulesetCadence = rulesetCadence
        self.urlTestURL = urlTestURL
        self.logLevel = logLevel
        self.dns = dns
        self.mobileNetwork = mobileNetwork
        self.desktopNetwork = desktopNetwork
        self.desktopPreferences = desktopPreferences
        self.protocolDefaults = protocolDefaults
        self.mesh = mesh
        self.onboardingCompleted = onboardingCompleted
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        theme = try container.decodeIfPresent(ThemePreference.self, forKey: .theme) ?? .system
        language = try container.decodeIfPresent(AppLanguage.self, forKey: .language) ?? .zhCN
        outboundMode = try container.decodeIfPresent(OutboundMode.self, forKey: .outboundMode) ?? .rule
        rulesetCadence = try container.decodeIfPresent(RulesetCadence.self, forKey: .rulesetCadence) ?? .weekly
        urlTestURL = try container.decodeIfPresent(String.self, forKey: .urlTestURL) ?? TsubasaXConstants.defaultURLTest
        logLevel = try container.decodeIfPresent(String.self, forKey: .logLevel) ?? Self.defaultLogLevel
        dns = try container.decodeIfPresent(DNSSettings.self, forKey: .dns) ?? DNSSettings()
        mobileNetwork = try container.decodeIfPresent(MobileNetworkSettings.self, forKey: .mobileNetwork)
            ?? MobileNetworkSettings()
        desktopNetwork = try container.decodeIfPresent(DesktopNetworkSettings.self, forKey: .desktopNetwork)
            ?? DesktopNetworkSettings()
        desktopPreferences = try container.decodeIfPresent(DesktopPreferences.self, forKey: .desktopPreferences)
            ?? DesktopPreferences()
        protocolDefaults = try container.decodeIfPresent(TsubasaProtocolOptions.self, forKey: .protocolDefaults)
        mesh = try container.decodeIfPresent(MeshSettings.self, forKey: .mesh) ?? MeshSettings()
        onboardingCompleted = try container.decodeIfPresent(Bool.self, forKey: .onboardingCompleted) ?? false
    }
}
