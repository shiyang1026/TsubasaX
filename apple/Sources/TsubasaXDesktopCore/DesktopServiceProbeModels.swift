import Foundation

public enum ServiceCheckKind: String, Sendable, Equatable {
    case reachability204
    case reachability200
    case cloudflareTraceAI
    case geminiWeb
    case netflixTitle
    case disneyWeb
    case regionText
}

public struct ServiceProbeSpec: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let badge: String
    public let urlString: String
    public let kind: ServiceCheckKind
    public let pinnedOnOverview: Bool

    public init(
        id: String,
        name: String,
        badge: String,
        urlString: String,
        kind: ServiceCheckKind,
        pinnedOnOverview: Bool
    ) {
        self.id = id
        self.name = name
        self.badge = badge
        self.urlString = urlString
        self.kind = kind
        self.pinnedOnOverview = pinnedOnOverview
    }
}

public enum ServiceProbeStatus: Sendable, Equatable {
    case untested
    case checking
    case available(latencyMS: Int)
    case originalsOnly(latencyMS: Int)
    case regionUnsupported
    case blocked
    case failed

    public var isIssue: Bool {
        switch self {
        case .regionUnsupported, .blocked, .failed:
            return true
        case .untested, .checking, .available, .originalsOnly:
            return false
        }
    }

    public var supportsExitBackfill: Bool {
        switch self {
        case .available, .originalsOnly, .regionUnsupported:
            return true
        case .untested, .checking, .blocked, .failed:
            return false
        }
    }

    public var displayText: String {
        switch self {
        case .untested:
            return "—"
        case .checking:
            return "检测中"
        case let .available(latencyMS):
            return "\(latencyMS) ms"
        case let .originalsOnly(latencyMS):
            return "仅自制 · \(latencyMS) ms"
        case .regionUnsupported:
            return "地区不支持"
        case .blocked:
            return "已被封禁"
        case .failed:
            return "不可达"
        }
    }
}

public struct ServiceProbeResult: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let badge: String
    public let pinnedOnOverview: Bool
    public var status: ServiceProbeStatus
    public var region: String?
    public var exitIP: String?

    public init(
        id: String,
        name: String,
        badge: String,
        pinnedOnOverview: Bool,
        status: ServiceProbeStatus = .untested,
        region: String? = nil,
        exitIP: String? = nil
    ) {
        self.id = id
        self.name = name
        self.badge = badge
        self.pinnedOnOverview = pinnedOnOverview
        self.status = status
        self.region = region
        self.exitIP = exitIP
    }
}

public struct ServiceProbeClassification: Sendable, Equatable {
    public let status: ServiceProbeStatus
    public let region: String?
    public let exitIP: String?
}

public extension DesktopServiceProbe {
    static let defaultServices: [ServiceProbeSpec] = [
        ServiceProbeSpec(
            id: "google",
            name: "Google",
            badge: "G",
            urlString: "https://www.google.com/generate_204",
            kind: .reachability204,
            pinnedOnOverview: true
        ),
        ServiceProbeSpec(
            id: "github",
            name: "GitHub",
            badge: "GH",
            urlString: "https://github.com/robots.txt",
            kind: .reachability200,
            pinnedOnOverview: true
        ),
        ServiceProbeSpec(
            id: "youtube",
            name: "YouTube",
            badge: "YT",
            urlString: "https://www.youtube.com/generate_204",
            kind: .reachability204,
            pinnedOnOverview: true
        ),
        ServiceProbeSpec(
            id: "chatgpt",
            name: "ChatGPT",
            badge: "AI",
            urlString: "https://chatgpt.com/cdn-cgi/trace",
            kind: .cloudflareTraceAI,
            pinnedOnOverview: true
        ),
        ServiceProbeSpec(
            id: "claude",
            name: "Claude",
            badge: "CL",
            urlString: "https://claude.ai/cdn-cgi/trace",
            kind: .cloudflareTraceAI,
            pinnedOnOverview: false
        ),
        ServiceProbeSpec(
            id: "gemini",
            name: "Gemini",
            badge: "GM",
            urlString: "https://gemini.google.com/",
            kind: .geminiWeb,
            pinnedOnOverview: false
        ),
        ServiceProbeSpec(
            id: "netflix",
            name: "Netflix",
            badge: "N",
            urlString: "https://www.netflix.com/title/81280792",
            kind: .netflixTitle,
            pinnedOnOverview: false
        ),
        ServiceProbeSpec(
            id: "disney",
            name: "Disney+",
            badge: "D+",
            urlString: "https://www.disneyplus.com/",
            kind: .disneyWeb,
            pinnedOnOverview: false
        ),
        ServiceProbeSpec(
            id: "spotify",
            name: "Spotify",
            badge: "SP",
            urlString: "https://open.spotify.com/",
            kind: .regionText,
            pinnedOnOverview: false
        ),
        ServiceProbeSpec(
            id: "tiktok",
            name: "TikTok",
            badge: "TT",
            urlString: "https://www.tiktok.com/",
            kind: .regionText,
            pinnedOnOverview: false
        ),
        ServiceProbeSpec(
            id: "discord",
            name: "Discord",
            badge: "DC",
            urlString: "https://discord.com/api/v10/gateway",
            kind: .reachability200,
            pinnedOnOverview: false
        ),
        ServiceProbeSpec(
            id: "bilibili",
            name: "Bilibili",
            badge: "BL",
            urlString: "https://api.bilibili.com/x/web-interface/nav",
            kind: .reachability200,
            pinnedOnOverview: false
        ),
    ]

    static func initialResults() -> [ServiceProbeResult] {
        defaultServices.map {
            ServiceProbeResult(
                id: $0.id,
                name: $0.name,
                badge: $0.badge,
                pinnedOnOverview: $0.pinnedOnOverview
            )
        }
    }

    static func findSpec(id: String) -> ServiceProbeSpec? {
        defaultServices.first { $0.id == id }
    }
}
