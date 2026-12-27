import Foundation
import TsubasaXShared

public struct CoreSSOTMeshExitInput: Codable, Sendable, Equatable {
    public let tag: String
    public let exitNode: String
    public let viaNode: String?
    public let enabled: Bool?

    enum CodingKeys: String, CodingKey {
        case tag
        case exitNode = "exit_node"
        case viaNode = "via_node"
        case enabled
    }

    public init(tag: String, exitNode: String, viaNode: String? = nil, enabled: Bool? = nil) {
        self.tag = tag
        self.exitNode = exitNode
        self.viaNode = viaNode
        self.enabled = enabled
    }
}

public struct CoreSSOTLANDeviceKeyInput: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let key: String
    public let enabled: Bool

    public init(id: String, name: String, key: String, enabled: Bool = true) {
        self.id = id
        self.name = name
        self.key = key
        self.enabled = enabled
    }
}

public struct CoreSSOTMeshInput: Codable, Sendable, Equatable {
    public let enabled: Bool
    public let stateDir: String?
    public let transport: String?
    public let enableDHT: Bool?
    public let exposeLocalPorts: Bool?
    public let allowRemoteManage: Bool?
    public let allowMeshOnly: Bool?
    public let adapterAddr: String?
    public let adapterMTU: Int?
    public let exits: [CoreSSOTMeshExitInput]?

    enum CodingKeys: String, CodingKey {
        case enabled
        case stateDir = "state_dir"
        case transport
        case enableDHT = "enable_dht"
        case exposeLocalPorts = "expose_local_ports"
        case allowRemoteManage = "allow_remote_manage"
        case allowMeshOnly = "allow_mesh_only"
        case adapterAddr = "adapter_addr"
        case adapterMTU = "adapter_mtu"
        case exits
    }

    public init(
        enabled: Bool,
        stateDir: String? = nil,
        transport: String? = nil,
        enableDHT: Bool? = true,
        exposeLocalPorts: Bool? = false,
        allowRemoteManage: Bool? = false,
        allowMeshOnly: Bool? = true,
        adapterAddr: String? = nil,
        adapterMTU: Int? = nil,
        exits: [CoreSSOTMeshExitInput]? = nil
    ) {
        self.enabled = enabled
        self.stateDir = stateDir
        self.transport = transport
        self.enableDHT = enableDHT
        self.exposeLocalPorts = exposeLocalPorts
        self.allowRemoteManage = allowRemoteManage
        self.allowMeshOnly = allowMeshOnly
        self.adapterAddr = adapterAddr
        self.adapterMTU = adapterMTU
        self.exits = exits
    }
}
