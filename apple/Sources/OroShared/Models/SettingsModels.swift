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
    case zhCN = "zh-cn"
    case en

    public var id: String {
        rawValue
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
        fakeIPv4Range: String = OroConstants.defaultFakeIPv4,
        fakeIPv6Range: String = OroConstants.defaultFakeIPv6,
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
        conservativeMTU ? OroConstants.conservativeTunMTU : OroConstants.defaultIOSTunMTU
    }

    public init(
        tunStack: IOSTUNStack = .system,
        conservativeMTU: Bool = false,
        includeAllNetworks: Bool = false,
        excludeLocalNetworks: Bool = true,
        excludeAPNs: Bool = true,
        excludeCellularServices: Bool = true,
        onDemandEnabled: Bool = false,
        tunIPv4Address: String = OroConstants.defaultTunIPv4,
        tunIPv6Address: String = OroConstants.defaultTunIPv6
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
    public var onboardingCompleted: Bool

    public init(
        theme: ThemePreference = .system,
        language: AppLanguage = .zhCN,
        outboundMode: OutboundMode = .rule,
        rulesetCadence: RulesetCadence = .weekly,
        urlTestURL: String = OroConstants.defaultURLTest,
        logLevel: String = AppSettings.defaultLogLevel,
        dns: DNSSettings = DNSSettings(),
        mobileNetwork: MobileNetworkSettings = MobileNetworkSettings(),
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
        self.onboardingCompleted = onboardingCompleted
    }
}
