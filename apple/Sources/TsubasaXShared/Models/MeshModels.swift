import Foundation

public struct MeshExitConfig: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var tag: String
    public var exitNode: String
    public var viaNode: String
    public var enabled: Bool

    public init(
        id: UUID = UUID(),
        tag: String,
        exitNode: String,
        viaNode: String = "",
        enabled: Bool = true
    ) {
        self.id = id
        self.tag = tag
        self.exitNode = exitNode
        self.viaNode = viaNode
        self.enabled = enabled
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        tag = try container.decode(String.self, forKey: .tag)
        exitNode = try container.decode(String.self, forKey: .exitNode)
        viaNode = try container.decodeIfPresent(String.self, forKey: .viaNode) ?? ""
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }

    public var routeSummary: String {
        let trimmedVia = viaNode.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedVia.isEmpty {
            return "直连 -> \(exitNode).internal"
        }
        return "经 \(trimmedVia) 中转 -> \(exitNode).internal"
    }
}

public struct MeshSettings: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var transport: String
    public var enableDHT: Bool
    public var exposeLocalPorts: Bool
    public var allowRemoteManage: Bool
    public var exits: [MeshExitConfig]

    public init(
        enabled: Bool = false,
        transport: String = "udp",
        enableDHT: Bool = TsubasaXConstants.defaultMeshEnableDHT,
        exposeLocalPorts: Bool = false,
        allowRemoteManage: Bool = false,
        exits: [MeshExitConfig] = []
    ) {
        self.enabled = enabled
        self.transport = transport
        self.enableDHT = enableDHT
        self.exposeLocalPorts = exposeLocalPorts
        self.allowRemoteManage = allowRemoteManage
        self.exits = exits
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        transport = try container.decodeIfPresent(String.self, forKey: .transport) ?? "udp"
        enableDHT = try container.decodeIfPresent(Bool.self, forKey: .enableDHT)
            ?? TsubasaXConstants.defaultMeshEnableDHT
        exposeLocalPorts = try container.decodeIfPresent(Bool.self, forKey: .exposeLocalPorts) ?? false
        allowRemoteManage = try container.decodeIfPresent(Bool.self, forKey: .allowRemoteManage) ?? false
        exits = try container.decodeIfPresent([MeshExitConfig].self, forKey: .exits) ?? []
    }
}

public struct MeshGivenGrant: Codable, Sendable, Equatable, Hashable {
    public let of: String
    public let what: String

    public init(of: String, what: String) {
        self.of = of
        self.what = what
    }
}

public struct MeshLinkView: Codable, Sendable, Equatable {
    public let to: String
    public let name: String
    public let rttMS: Double
    public let loss: Double
    public let rateMbps: Double
    public let via: Bool
    public let by: String?

    enum CodingKeys: String, CodingKey {
        case to
        case name
        case rttMS = "rtt_ms"
        case loss
        case rateMbps = "rate_mbps"
        case via
        case by
    }

    public init(
        to: String,
        name: String = "",
        rttMS: Double = 0,
        loss: Double = 0,
        rateMbps: Double = 0,
        via: Bool = false,
        by: String? = nil
    ) {
        self.to = to
        self.name = name
        self.rttMS = rttMS
        self.loss = loss
        self.rateMbps = rateMbps
        self.via = via
        self.by = by
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        to = try c.decodeIfPresent(String.self, forKey: .to) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        rttMS = try c.decodeIfPresent(Double.self, forKey: .rttMS) ?? 0
        loss = try c.decodeIfPresent(Double.self, forKey: .loss) ?? 0
        rateMbps = try c.decodeIfPresent(Double.self, forKey: .rateMbps) ?? 0
        via = try c.decodeIfPresent(Bool.self, forKey: .via) ?? false
        by = try c.decodeIfPresent(String.self, forKey: .by)
    }
}

public struct MeshNodeView: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let can: String
    public let rank: Int
    public let by: String
    public let inside: String
    public let behind: [String]
    public let signedAt: [String]
    public let at: [String]
    public let runs: String
    public let said: Int64
    public let links: [MeshLinkView]
    public let guest: Bool
    public let only: [MeshGivenGrant]

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case can
        case rank
        case by
        case inside
        case behind
        case signedAt = "signed_at"
        case at
        case runs
        case said
        case links
        case guest
        case only
    }

    public init(
        id: String,
        name: String,
        can: String = "",
        rank: Int = 0,
        by: String = "",
        inside: String = "",
        behind: [String] = [],
        signedAt: [String] = [],
        at: [String] = [],
        runs: String = "",
        said: Int64 = 0,
        links: [MeshLinkView] = [],
        guest: Bool = false,
        only: [MeshGivenGrant] = []
    ) {
        self.id = id
        self.name = name
        self.can = can
        self.rank = rank
        self.by = by
        self.inside = inside
        self.behind = behind
        self.signedAt = signedAt
        self.at = at
        self.runs = runs
        self.said = said
        self.links = links
        self.guest = guest
        self.only = only
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        can = try c.decodeIfPresent(String.self, forKey: .can) ?? ""
        rank = try c.decodeIfPresent(Int.self, forKey: .rank) ?? 0
        by = try c.decodeIfPresent(String.self, forKey: .by) ?? ""
        inside = try c.decodeIfPresent(String.self, forKey: .inside) ?? ""
        behind = try c.decodeIfPresent([String].self, forKey: .behind) ?? []
        signedAt = try c.decodeIfPresent([String].self, forKey: .signedAt) ?? []
        at = try c.decodeIfPresent([String].self, forKey: .at) ?? []
        runs = try c.decodeIfPresent(String.self, forKey: .runs) ?? ""
        said = try c.decodeIfPresent(Int64.self, forKey: .said) ?? 0
        links = try c.decodeIfPresent([MeshLinkView].self, forKey: .links) ?? []
        guest = try c.decodeIfPresent(Bool.self, forKey: .guest) ?? false
        only = try c.decodeIfPresent([MeshGivenGrant].self, forKey: .only) ?? []
    }

    public var internalHostname: String {
        "\(name).internal"
    }

    public var canTokens: Set<String> {
        Set(
            can.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "|" })
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
    }

    public var isExitCapable: Bool {
        canTokens.contains("exit")
    }

    public var isAdminCapable: Bool {
        canTokens.contains("admit")
    }

    public var isRelayCapable: Bool {
        canTokens.contains("relay")
    }

    public var isRevoked: Bool {
        canTokens.contains("revoked")
    }
}

public struct MeshInvitationView: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let can: String
    public let until: String
    public let guest: Bool
    public let only: [MeshGivenGrant]

    public init(
        id: String,
        can: String = "",
        until: String = "",
        guest: Bool = false,
        only: [MeshGivenGrant] = []
    ) {
        self.id = id
        self.can = can
        self.until = until
        self.guest = guest
        self.only = only
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        can = try c.decodeIfPresent(String.self, forKey: .can) ?? ""
        until = try c.decodeIfPresent(String.self, forKey: .until) ?? ""
        guest = try c.decodeIfPresent(Bool.self, forKey: .guest) ?? false
        only = try c.decodeIfPresent([MeshGivenGrant].self, forKey: .only) ?? []
    }
}

public struct MeshExitSummary: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let network: String
    public let relayEligible: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case network
        case relayEligible = "relay_eligible"
    }

    public init(id: String, name: String, network: String = "primary", relayEligible: Bool = false) {
        self.id = id
        self.name = name
        self.network = network
        self.relayEligible = relayEligible
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        network = try c.decodeIfPresent(String.self, forKey: .network) ?? ""
        relayEligible = try c.decodeIfPresent(Bool.self, forKey: .relayEligible) ?? false
    }
}

public struct MeshInstanceView: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let isShare: Bool
    public let selfID: String
    public let selfName: String
    public let digest: String
    public let isInNetwork: Bool
    public let isLate: Bool
    public let inside: [String]
    public let nodes: [MeshNodeView]
    public let invitations: [MeshInvitationView]
    public let exits: [MeshExitSummary]

    enum CodingKeys: String, CodingKey {
        case id
        case isShare = "is_share"
        case selfID = "self"
        case selfName = "self_name"
        case digest
        case isInNetwork = "in"
        case isLate = "late"
        case inside
        case nodes
        case invitations
        case exits
    }

    public init(
        id: String,
        isShare: Bool = false,
        selfID: String = "",
        selfName: String = "",
        digest: String = "",
        isInNetwork: Bool = false,
        isLate: Bool = false,
        inside: [String] = [],
        nodes: [MeshNodeView] = [],
        invitations: [MeshInvitationView] = [],
        exits: [MeshExitSummary] = []
    ) {
        self.id = id
        self.isShare = isShare
        self.selfID = selfID
        self.selfName = selfName
        self.digest = digest
        self.isInNetwork = isInNetwork
        self.isLate = isLate
        self.inside = inside
        self.nodes = nodes
        self.invitations = invitations
        self.exits = exits
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        isShare = try c.decodeIfPresent(Bool.self, forKey: .isShare) ?? false
        selfID = try c.decodeIfPresent(String.self, forKey: .selfID) ?? ""
        selfName = try c.decodeIfPresent(String.self, forKey: .selfName) ?? ""
        digest = try c.decodeIfPresent(String.self, forKey: .digest) ?? ""
        isInNetwork = try c.decodeIfPresent(Bool.self, forKey: .isInNetwork) ?? false
        isLate = try c.decodeIfPresent(Bool.self, forKey: .isLate) ?? false
        inside = try c.decodeIfPresent([String].self, forKey: .inside) ?? []
        nodes = try c.decodeIfPresent([MeshNodeView].self, forKey: .nodes) ?? []
        invitations = try c.decodeIfPresent([MeshInvitationView].self, forKey: .invitations) ?? []
        exits = try c.decodeIfPresent([MeshExitSummary].self, forKey: .exits) ?? []
    }

    public var selfNode: MeshNodeView? {
        nodes.first(where: { $0.id == selfID })
    }

    public func linkFromSelf(to nodeID: String) -> MeshLinkView? {
        selfNode?.links.first(where: { $0.to == nodeID })
    }

    public func isNodeOnline(_ node: MeshNodeView) -> Bool {
        if node.id == selfID {
            return true
        }
        return linkFromSelf(to: node.id) != nil
    }

    public func relayCandidates(for target: MeshNodeView) -> [MeshNodeView] {
        nodes.filter { candidate in
            candidate.id != selfID
                && candidate.id != target.id
                && !candidate.guest
                && !candidate.isRevoked
                && candidate.isRelayCapable
        }
    }

    public func pathSummary(for node: MeshNodeView) -> String {
        if node.id == selfID {
            return "本机"
        }
        guard let link = linkFromSelf(to: node.id) else {
            return "离线"
        }
        let rtt = Int(link.rttMS.rounded())
        if let relayBy = link.by, !relayBy.isEmpty {
            return rtt > 0 ? "经 \(relayBy) 中转 · \(rtt) ms" : "经 \(relayBy) 中转"
        }
        if link.via {
            return rtt > 0 ? "中转 · \(rtt) ms" : "中转"
        }
        return rtt > 0 ? "直连 · \(rtt) ms" : "直连"
    }

    public func roleSummary(for node: MeshNodeView) -> String {
        if node.id == selfID {
            return node.isAdminCapable ? "本机 · 管理员" : "本机"
        }
        if node.guest {
            return "临时访客"
        }
        if node.isAdminCapable, node.isExitCapable {
            return "管理员 · 可作出口"
        }
        if node.isAdminCapable {
            return "管理员"
        }
        if node.isExitCapable {
            return "可作出口"
        }
        return "普通设备"
    }
}

public struct MeshControlStatus: Codable, Sendable, Equatable {
    public let configured: Bool
    public let endpoint: String?
    public let running: Bool
    public let providerMode: Bool
    public let lowMemory: Bool
    public let enableDHT: Bool
    public let primary: MeshInstanceView?
    public let shares: [MeshInstanceView]
    public let exits: [MeshExitSummary]

    enum CodingKeys: String, CodingKey {
        case configured
        case endpoint
        case running
        case providerMode = "provider_mode"
        case lowMemory = "low_memory"
        case enableDHT = "enable_dht"
        case primary
        case shares
        case exits
    }

    public init(
        configured: Bool = false,
        endpoint: String? = nil,
        running: Bool = false,
        providerMode: Bool = false,
        lowMemory: Bool = false,
        enableDHT: Bool = true,
        primary: MeshInstanceView? = nil,
        shares: [MeshInstanceView] = [],
        exits: [MeshExitSummary] = []
    ) {
        self.configured = configured
        self.endpoint = endpoint
        self.running = running
        self.providerMode = providerMode
        self.lowMemory = lowMemory
        self.enableDHT = enableDHT
        self.primary = primary
        self.shares = shares
        self.exits = exits
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        configured = try c.decodeIfPresent(Bool.self, forKey: .configured) ?? false
        endpoint = try c.decodeIfPresent(String.self, forKey: .endpoint)
        running = try c.decodeIfPresent(Bool.self, forKey: .running) ?? false
        providerMode = try c.decodeIfPresent(Bool.self, forKey: .providerMode) ?? false
        lowMemory = try c.decodeIfPresent(Bool.self, forKey: .lowMemory) ?? false
        enableDHT = try c.decodeIfPresent(Bool.self, forKey: .enableDHT) ?? true
        primary = try c.decodeIfPresent(MeshInstanceView.self, forKey: .primary)
        shares = try c.decodeIfPresent([MeshInstanceView].self, forKey: .shares) ?? []
        exits = try c.decodeIfPresent([MeshExitSummary].self, forKey: .exits) ?? []
    }

    public var hasJoinedAnyNetwork: Bool {
        primary != nil || !shares.isEmpty
    }
}
