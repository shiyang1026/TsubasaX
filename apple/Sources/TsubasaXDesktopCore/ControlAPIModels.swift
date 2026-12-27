import Foundation
import TsubasaXShared

public enum ControlAPIError: LocalizedError, Sendable {
    case invalidURL(String)
    case httpStatus(code: Int, body: String)
    case decodingFailed(String)
    case transport(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidURL(raw):
            return "无效的控制接口地址：\(raw)"
        case let .httpStatus(code, body):
            return body.isEmpty ? "控制接口返回 HTTP \(code)" : "控制接口返回 HTTP \(code)：\(body)"
        case let .decodingFailed(reason):
            return "控制接口响应解析失败：\(reason)"
        case let .transport(reason):
            return "控制接口通信失败：\(reason)"
        }
    }

    public var isUnauthorized: Bool {
        if case let .httpStatus(code, _) = self {
            return code == 401
        }
        return false
    }

    public var isRouteUnavailable: Bool {
        if case let .httpStatus(code, _) = self {
            return code == 404 || code == 405
        }
        return false
    }
}

public struct DesktopConnectionMetadata: Codable, Sendable, Equatable {
    public let network: String
    public let connType: String
    public let sourceIP: String
    public let destinationIP: String
    public let sourcePort: String
    public let destinationPort: String
    public let host: String
    public let processPath: String
    public let process: String

    enum CodingKeys: String, CodingKey {
        case network
        case connType = "type"
        case sourceIP
        case destinationIP
        case sourcePort
        case destinationPort
        case host
        case processPath
        case process
    }

    public init(
        network: String = "",
        connType: String = "",
        sourceIP: String = "",
        destinationIP: String = "",
        sourcePort: String = "",
        destinationPort: String = "",
        host: String = "",
        processPath: String = "",
        process: String = ""
    ) {
        self.network = network
        self.connType = connType
        self.sourceIP = sourceIP
        self.destinationIP = destinationIP
        self.sourcePort = sourcePort
        self.destinationPort = destinationPort
        self.host = host
        self.processPath = processPath
        self.process = process
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        network = try c.decodeIfPresent(String.self, forKey: .network) ?? ""
        connType = try c.decodeIfPresent(String.self, forKey: .connType) ?? ""
        sourceIP = try c.decodeIfPresent(String.self, forKey: .sourceIP) ?? ""
        destinationIP = try c.decodeIfPresent(String.self, forKey: .destinationIP) ?? ""
        sourcePort = try c.decodeIfPresent(String.self, forKey: .sourcePort) ?? ""
        destinationPort = try c.decodeIfPresent(String.self, forKey: .destinationPort) ?? ""
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        processPath = try c.decodeIfPresent(String.self, forKey: .processPath) ?? ""
        process = try c.decodeIfPresent(String.self, forKey: .process) ?? ""
    }

    // sing-box appends " (<user>)" or " (<uid>)" to processPath on desktop platforms.
    public var sanitizedProcessPath: String {
        let trimmed = processPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix(")"),
              let openIdx = trimmed.lastIndex(of: "("),
              openIdx > trimmed.startIndex
        else {
            return trimmed
        }
        let beforeParen = trimmed.index(before: openIdx)
        guard trimmed[beforeParen] == " " else {
            return trimmed
        }
        if let lastSlash = trimmed.lastIndex(of: "/"), openIdx < lastSlash {
            return trimmed
        }
        return String(trimmed[..<beforeParen])
    }
}

public struct DesktopActiveConnection: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let metadata: DesktopConnectionMetadata
    public let upload: UInt64
    public let download: UInt64
    public let start: String
    public let chains: [String]
    public let rule: String
    public let rulePayload: String

    public init(
        id: String,
        metadata: DesktopConnectionMetadata = DesktopConnectionMetadata(),
        upload: UInt64 = 0,
        download: UInt64 = 0,
        start: String = "",
        chains: [String] = [],
        rule: String = "",
        rulePayload: String = ""
    ) {
        self.id = id
        self.metadata = metadata
        self.upload = upload
        self.download = download
        self.start = start
        self.chains = chains
        self.rule = rule
        self.rulePayload = rulePayload
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        metadata = try c.decodeIfPresent(DesktopConnectionMetadata.self, forKey: .metadata)
            ?? DesktopConnectionMetadata()
        upload = try c.decodeIfPresent(UInt64.self, forKey: .upload) ?? 0
        download = try c.decodeIfPresent(UInt64.self, forKey: .download) ?? 0
        start = try c.decodeIfPresent(String.self, forKey: .start) ?? ""
        chains = try c.decodeIfPresent([String].self, forKey: .chains) ?? []
        rule = try c.decodeIfPresent(String.self, forKey: .rule) ?? ""
        rulePayload = try c.decodeIfPresent(String.self, forKey: .rulePayload) ?? ""
    }

    public var displayTarget: String {
        let targetHost = metadata.host.isEmpty ? metadata.destinationIP : metadata.host
        if metadata.destinationPort.isEmpty {
            return targetHost
        }
        return "\(targetHost):\(metadata.destinationPort)"
    }

    public var displayHostOnly: String {
        metadata.host.isEmpty ? metadata.destinationIP : metadata.host
    }

    public var displayProcess: String {
        if !metadata.process.isEmpty {
            return metadata.process
        }
        let cleanPath = metadata.sanitizedProcessPath
        if !cleanPath.isEmpty {
            return URL(fileURLWithPath: cleanPath).lastPathComponent
        }
        return "—"
    }

    public var displayRule: String {
        rulePayload.isEmpty ? rule : "\(rule) (\(rulePayload))"
    }

    public var primaryOutbound: String {
        chains.first ?? TsubasaXConstants.outboundDirect
    }

    public var isDirect: Bool {
        let lower = primaryOutbound.lowercased()
        return lower == "direct" || lower == "国内直连"
    }

    public var totalTraffic: UInt64 {
        download &+ upload
    }
}

public struct DesktopConnectionsSnapshot: Codable, Sendable, Equatable {
    public let downloadTotal: UInt64
    public let uploadTotal: UInt64
    public let connections: [DesktopActiveConnection]

    public init(
        downloadTotal: UInt64 = 0,
        uploadTotal: UInt64 = 0,
        connections: [DesktopActiveConnection] = []
    ) {
        self.downloadTotal = downloadTotal
        self.uploadTotal = uploadTotal
        self.connections = connections
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        downloadTotal = try c.decodeIfPresent(UInt64.self, forKey: .downloadTotal) ?? 0
        uploadTotal = try c.decodeIfPresent(UInt64.self, forKey: .uploadTotal) ?? 0
        connections = try c.decodeIfPresent([DesktopActiveConnection].self, forKey: .connections) ?? []
    }
}

public struct LiveTrafficTick: Codable, Sendable, Equatable {
    public let up: UInt64
    public let down: UInt64

    public init(up: UInt64 = 0, down: UInt64 = 0) {
        self.up = up
        self.down = down
    }
}

public struct StreamLogEvent: Codable, Sendable, Equatable {
    public let level: String
    public let payload: String

    enum CodingKeys: String, CodingKey {
        case level = "type"
        case payload
    }

    public init(level: String = "info", payload: String = "") {
        self.level = level
        self.payload = payload
    }
}

public struct CoreRulesetRecord: Codable, Sendable, Equatable, Identifiable {
    public let tag: String
    public let path: String
    public let url: String
    public let origin: String
    public let sha256: String
    public let etag: String
    public let size: Int64
    public let updatedAt: String
    public let lastAttemptAt: String
    public let lastError: String

    public var id: String {
        tag
    }

    enum CodingKeys: String, CodingKey {
        case tag
        case path
        case url
        case origin
        case sha256
        case etag
        case size
        case updatedAt = "updated_at"
        case lastAttemptAt = "last_attempt_at"
        case lastError = "last_error"
    }

    public init(
        tag: String,
        path: String = "",
        url: String = "",
        origin: String = "",
        sha256: String = "",
        etag: String = "",
        size: Int64 = 0,
        updatedAt: String = "",
        lastAttemptAt: String = "",
        lastError: String = ""
    ) {
        self.tag = tag
        self.path = path
        self.url = url
        self.origin = origin
        self.sha256 = sha256
        self.etag = etag
        self.size = size
        self.updatedAt = updatedAt
        self.lastAttemptAt = lastAttemptAt
        self.lastError = lastError
    }

    public init(record: RulesetRecord) {
        self.init(
            tag: record.tag,
            path: record.path,
            url: record.url,
            origin: record.origin,
            sha256: record.sha256,
            etag: record.etag ?? "",
            size: record.size,
            updatedAt: record.updatedAt.ISO8601Format(),
            lastAttemptAt: record.lastAttemptAt?.ISO8601Format() ?? "",
            lastError: record.lastError ?? ""
        )
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tag = try c.decode(String.self, forKey: .tag)
        path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        origin = try c.decodeIfPresent(String.self, forKey: .origin) ?? ""
        sha256 = try c.decodeIfPresent(String.self, forKey: .sha256) ?? ""
        etag = try c.decodeIfPresent(String.self, forKey: .etag) ?? ""
        size = try c.decodeIfPresent(Int64.self, forKey: .size) ?? 0
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? ""
        lastAttemptAt = try c.decodeIfPresent(String.self, forKey: .lastAttemptAt) ?? ""
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError) ?? ""
    }
}

public struct CoreRulesetsSnapshot: Codable, Sendable, Equatable {
    public let cadence: String
    public let rulesets: [CoreRulesetRecord]

    public init(cadence: String = "", rulesets: [CoreRulesetRecord] = []) {
        self.cadence = cadence
        self.rulesets = rulesets
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cadence = try c.decodeIfPresent(String.self, forKey: .cadence) ?? ""
        rulesets = try c.decodeIfPresent([CoreRulesetRecord].self, forKey: .rulesets) ?? []
    }
}
