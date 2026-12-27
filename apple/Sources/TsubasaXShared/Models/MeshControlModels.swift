import Foundation

public struct MeshNodeThing: Codable, Sendable, Equatable, Identifiable {
    public let port: UInt16
    public let program: String
    public let speaks: String
    public let title: String

    public var id: UInt16 {
        port
    }

    public init(port: UInt16, program: String = "", speaks: String = "", title: String = "") {
        self.port = port
        self.program = program
        self.speaks = speaks
        self.title = title
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        port = try c.decode(UInt16.self, forKey: .port)
        program = try c.decodeIfPresent(String.self, forKey: .program) ?? ""
        speaks = try c.decodeIfPresent(String.self, forKey: .speaks) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
    }

    public var displayName: String {
        if !title.isEmpty {
            return title
        }
        if !speaks.isEmpty {
            return speaks.uppercased()
        }
        if !program.isEmpty {
            return program
        }
        return "端口 \(port)"
    }
}

public struct MeshNodeThingsResponse: Codable, Sendable, Equatable {
    public let node: String
    public let things: [MeshNodeThing]

    public init(node: String, things: [MeshNodeThing]) {
        self.node = node
        self.things = things
    }
}

public struct MeshCreateRequest: Codable, Sendable, Equatable {
    public let name: String?
    public let can: String?

    public init(name: String? = nil, can: String? = nil) {
        self.name = name
        self.can = can
    }
}

public struct MeshCreateResponse: Codable, Sendable, Equatable {
    public let ownerKey: String
    public let network: String
    public let name: String
    public let selfID: String

    enum CodingKeys: String, CodingKey {
        case ownerKey = "owner_key"
        case network
        case name
        case selfID = "self"
    }

    public init(ownerKey: String, network: String, name: String, selfID: String) {
        self.ownerKey = ownerKey
        self.network = network
        self.name = name
        self.selfID = selfID
    }
}

public struct MeshJoinRequest: Codable, Sendable, Equatable {
    public let line: String
    public let name: String?

    public init(line: String, name: String? = nil) {
        self.line = line
        self.name = name
    }
}

public struct MeshJoinResponse: Codable, Sendable, Equatable {
    public let kind: String
    public let id: String
    public let name: String

    public init(kind: String, id: String, name: String) {
        self.kind = kind
        self.id = id
        self.name = name
    }
}

public struct MeshInviteRequest: Codable, Sendable, Equatable {
    public let can: String?
    public let at: [String]?
    public let ownerKey: String?

    enum CodingKeys: String, CodingKey {
        case can
        case at
        case ownerKey = "owner_key"
    }

    public init(can: String? = nil, at: [String]? = nil, ownerKey: String? = nil) {
        self.can = can
        self.at = at
        self.ownerKey = ownerKey
    }
}

public struct MeshShareRequest: Codable, Sendable, Equatable {
    public let targets: [String]?
    public let only: [MeshGivenGrant]?
    public let ownerKey: String?

    enum CodingKeys: String, CodingKey {
        case targets
        case only
        case ownerKey = "owner_key"
    }

    public init(targets: [String]? = nil, only: [MeshGivenGrant]? = nil, ownerKey: String? = nil) {
        self.targets = targets
        self.only = only
        self.ownerKey = ownerKey
    }
}

public struct MeshLineResponse: Codable, Sendable, Equatable {
    public let line: String

    public init(line: String) {
        self.line = line
    }
}

public struct MeshChangeRequest: Codable, Sendable, Equatable {
    public let who: String
    public let name: String?
    public let can: String?
    public let behind: [String]?
    public let at: [String]?
    public let only: [MeshGivenGrant]?
    public let ownerKey: String?

    enum CodingKeys: String, CodingKey {
        case who
        case name
        case can
        case behind
        case at
        case only
        case ownerKey = "owner_key"
    }

    public init(
        who: String,
        name: String? = nil,
        can: String? = nil,
        behind: [String]? = nil,
        at: [String]? = nil,
        only: [MeshGivenGrant]? = nil,
        ownerKey: String? = nil
    ) {
        self.who = who
        self.name = name
        self.can = can
        self.behind = behind
        self.at = at
        self.only = only
        self.ownerKey = ownerKey
    }
}

public struct MeshRevokeRequest: Codable, Sendable, Equatable {
    public let who: String
    public let stay: [String]?
    public let ownerKey: String?
    public let dryRun: Bool?

    enum CodingKeys: String, CodingKey {
        case who
        case stay
        case ownerKey = "owner_key"
        case dryRun = "dry_run"
    }

    public init(who: String, stay: [String]? = nil, ownerKey: String? = nil, dryRun: Bool? = nil) {
        self.who = who
        self.stay = stay
        self.ownerKey = ownerKey
        self.dryRun = dryRun
    }
}

public struct MeshRevokedMachine: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String

    enum CodingKeys: String, CodingKey {
        case id = "ID"
        case name = "Name"
    }

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public struct MeshRevokeResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let with: [MeshRevokedMachine]

    public init(ok: Bool, with: [MeshRevokedMachine] = []) {
        self.ok = ok
        self.with = with
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        with = try c.decodeIfPresent([MeshRevokedMachine].self, forKey: .with) ?? []
    }
}

public struct MeshLeaveRequest: Codable, Sendable, Equatable {
    public let id: String?

    public init(id: String? = nil) {
        self.id = id
    }
}

public struct MeshLeaveResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let id: String

    public init(ok: Bool, id: String) {
        self.ok = ok
        self.id = id
    }
}
