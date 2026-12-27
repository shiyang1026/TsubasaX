import Foundation

public struct MeshRemoteGroupSummary: Codable, Sendable, Equatable {
    public let tag: String
    public let now: String

    public init(tag: String, now: String) {
        self.tag = tag
        self.now = now
    }
}

public struct MeshRemoteStatusResponse: Codable, Sendable, Equatable {
    public let running: Bool
    public let allowRemoteManage: Bool
    public let providerMode: Bool
    public let lowMemory: Bool
    public let mode: String
    public let selectedDefault: String
    public let activeConnections: Int
    public let uploadTotal: Int64
    public let downloadTotal: Int64
    public let groups: [MeshRemoteGroupSummary]
    public let pendingCommitID: String
    public let selfName: String
    public let version: String

    enum CodingKeys: String, CodingKey {
        case running
        case meshRunning = "mesh_running"
        case allowRemoteManage = "allow_remote_manage"
        case providerMode = "provider_mode"
        case lowMemory = "low_memory"
        case mode
        case selectedDefault = "selected_default"
        case activeConnections = "active_connections"
        case uploadTotal = "upload_total"
        case downloadTotal = "download_total"
        case groups
        case pendingCommitID = "pending_commit_id"
        case selfName = "self_name"
        case version
    }

    public init(
        running: Bool = false,
        allowRemoteManage: Bool = false,
        providerMode: Bool = false,
        lowMemory: Bool = false,
        mode: String = "",
        selectedDefault: String = "",
        activeConnections: Int = 0,
        uploadTotal: Int64 = 0,
        downloadTotal: Int64 = 0,
        groups: [MeshRemoteGroupSummary] = [],
        pendingCommitID: String = "",
        selfName: String = "",
        version: String = ""
    ) {
        self.running = running
        self.allowRemoteManage = allowRemoteManage
        self.providerMode = providerMode
        self.lowMemory = lowMemory
        self.mode = mode
        self.selectedDefault = selectedDefault
        self.activeConnections = activeConnections
        self.uploadTotal = uploadTotal
        self.downloadTotal = downloadTotal
        self.groups = groups
        self.pendingCommitID = pendingCommitID
        self.selfName = selfName
        self.version = version
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let runningFlag = try c.decodeIfPresent(Bool.self, forKey: .running)
        let legacyRunning = try c.decodeIfPresent(Bool.self, forKey: .meshRunning)
        running = runningFlag ?? legacyRunning ?? false
        allowRemoteManage = try c.decodeIfPresent(Bool.self, forKey: .allowRemoteManage) ?? false
        providerMode = try c.decodeIfPresent(Bool.self, forKey: .providerMode) ?? false
        lowMemory = try c.decodeIfPresent(Bool.self, forKey: .lowMemory) ?? false
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? ""
        selectedDefault = try c.decodeIfPresent(String.self, forKey: .selectedDefault) ?? ""
        activeConnections = try c.decodeIfPresent(Int.self, forKey: .activeConnections) ?? 0
        uploadTotal = try c.decodeIfPresent(Int64.self, forKey: .uploadTotal) ?? 0
        downloadTotal = try c.decodeIfPresent(Int64.self, forKey: .downloadTotal) ?? 0
        groups = try c.decodeIfPresent([MeshRemoteGroupSummary].self, forKey: .groups) ?? []
        pendingCommitID = try c.decodeIfPresent(String.self, forKey: .pendingCommitID) ?? ""
        selfName = try c.decodeIfPresent(String.self, forKey: .selfName) ?? ""
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(running, forKey: .running)
        try c.encode(allowRemoteManage, forKey: .allowRemoteManage)
        try c.encode(providerMode, forKey: .providerMode)
        try c.encode(lowMemory, forKey: .lowMemory)
        try c.encode(mode, forKey: .mode)
        try c.encode(selectedDefault, forKey: .selectedDefault)
        try c.encode(activeConnections, forKey: .activeConnections)
        try c.encode(uploadTotal, forKey: .uploadTotal)
        try c.encode(downloadTotal, forKey: .downloadTotal)
        try c.encode(groups, forKey: .groups)
        try c.encode(pendingCommitID, forKey: .pendingCommitID)
        try c.encode(selfName, forKey: .selfName)
        try c.encode(version, forKey: .version)
    }

    public var primarySelectedOutbound: String {
        if !selectedDefault.isEmpty {
            return selectedDefault
        }
        if let defaultGroup = groups.first(where: { $0.tag == TsubasaXConstants.groupDefault }),
           !defaultGroup.now.isEmpty
        {
            return defaultGroup.now
        }
        return groups.first?.now ?? ""
    }
}

public struct MeshRemoteProxiesResponse: Codable, Sendable, Equatable {
    public let groups: [GroupSnapshotInfo]

    public init(groups: [GroupSnapshotInfo] = []) {
        self.groups = groups
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        groups = try c.decodeIfPresent([GroupSnapshotInfo].self, forKey: .groups) ?? []
    }
}

public struct MeshRemoteConnectionsResponse: Codable, Sendable, Equatable {
    public let totalCount: Int
    public let activeConnections: Int
    public let uploadTotal: Int64
    public let downloadTotal: Int64
    public let connections: [ConnectionItem]

    enum CodingKeys: String, CodingKey {
        case totalCount = "total_count"
        case activeConnections = "active_connections"
        case uploadTotal = "upload_total"
        case downloadTotal = "download_total"
        case connections
    }

    public init(
        totalCount: Int = 0,
        activeConnections: Int = 0,
        uploadTotal: Int64 = 0,
        downloadTotal: Int64 = 0,
        connections: [ConnectionItem] = []
    ) {
        self.totalCount = totalCount
        self.activeConnections = activeConnections
        self.uploadTotal = uploadTotal
        self.downloadTotal = downloadTotal
        self.connections = connections
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        connections = try c.decodeIfPresent([ConnectionItem].self, forKey: .connections) ?? []
        totalCount = try c.decodeIfPresent(Int.self, forKey: .totalCount) ?? connections.count
        activeConnections = try c.decodeIfPresent(Int.self, forKey: .activeConnections) ?? totalCount
        uploadTotal = try c.decodeIfPresent(Int64.self, forKey: .uploadTotal) ?? 0
        downloadTotal = try c.decodeIfPresent(Int64.self, forKey: .downloadTotal) ?? 0
    }
}

public struct MeshRemoteSwitchRequest: Codable, Sendable, Equatable {
    public let group: String
    public let target: String
    public let prewarm: Bool
    public let force: Bool
    public let timeoutMS: Int?

    enum CodingKeys: String, CodingKey {
        case group
        case target
        case prewarm
        case force
        case timeoutMS = "timeout_ms"
    }

    public init(
        group: String,
        target: String,
        prewarm: Bool = true,
        force: Bool = false,
        timeoutMS: Int? = 5000
    ) {
        self.group = group
        self.target = target
        self.prewarm = prewarm
        self.force = force
        self.timeoutMS = timeoutMS
    }
}

public struct MeshRemoteSwitchResponse: Codable, Sendable, Equatable {
    public let switched: Bool
    public let confirmed: Bool
    public let rolledBack: Bool
    public let commitID: String
    public let previous: String
    public let target: String
    public let reason: String

    enum CodingKeys: String, CodingKey {
        case switched
        case confirmed
        case rolledBack = "rolled_back"
        case commitID = "commit_id"
        case previous
        case target
        case reason
    }

    public init(
        switched: Bool,
        confirmed: Bool = false,
        rolledBack: Bool = false,
        commitID: String = "",
        previous: String = "",
        target: String = "",
        reason: String = ""
    ) {
        self.switched = switched
        self.confirmed = confirmed
        self.rolledBack = rolledBack
        self.commitID = commitID
        self.previous = previous
        self.target = target
        self.reason = reason
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switched = try c.decodeIfPresent(Bool.self, forKey: .switched) ?? false
        confirmed = try c.decodeIfPresent(Bool.self, forKey: .confirmed) ?? switched
        rolledBack = try c.decodeIfPresent(Bool.self, forKey: .rolledBack) ?? false
        commitID = try c.decodeIfPresent(String.self, forKey: .commitID) ?? ""
        previous = try c.decodeIfPresent(String.self, forKey: .previous) ?? ""
        target = try c.decodeIfPresent(String.self, forKey: .target) ?? ""
        reason = try c.decodeIfPresent(String.self, forKey: .reason) ?? ""
    }
}

public struct MeshRemoteServerUser: Codable, Sendable, Equatable {
    public let name: String
    public let inside: String
    public let online: Bool

    public init(name: String = "", inside: String = "", online: Bool = false) {
        self.name = name
        self.inside = inside
        self.online = online
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        inside = try c.decodeIfPresent(String.self, forKey: .inside) ?? ""
        online = try c.decodeIfPresent(Bool.self, forKey: .online) ?? false
    }
}

public struct MeshRemoteServerFlow: Codable, Sendable, Equatable {
    public let id: String
    public let source: String
    public let destination: String
    public let network: String

    public init(id: String = "", source: String = "", destination: String = "", network: String = "") {
        self.id = id
        self.source = source
        self.destination = destination
        self.network = network
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? ""
        destination = try c.decodeIfPresent(String.self, forKey: .destination) ?? ""
        network = try c.decodeIfPresent(String.self, forKey: .network) ?? ""
    }
}

public struct MeshRemoteServerObservation: Sendable, Equatable {
    public let usersCount: Int
    public let flowsCount: Int

    public init(usersCount: Int, flowsCount: Int) {
        self.usersCount = usersCount
        self.flowsCount = flowsCount
    }
}

public struct MeshRemoteNodeSnapshot: Sendable, Equatable {
    public let nodeName: String
    public let status: MeshRemoteStatusResponse?
    public let groups: [GroupSnapshotInfo]
    public let activeConnectionsCount: Int
    public let serverObservation: MeshRemoteServerObservation?
    public let updatedAt: Date
    public let remoteManageDisabled: Bool
    public let errorMessage: String?

    public init(
        nodeName: String,
        status: MeshRemoteStatusResponse? = nil,
        groups: [GroupSnapshotInfo] = [],
        activeConnectionsCount: Int = 0,
        serverObservation: MeshRemoteServerObservation? = nil,
        updatedAt: Date = Date(),
        remoteManageDisabled: Bool = false,
        errorMessage: String? = nil
    ) {
        self.nodeName = nodeName
        self.status = status
        self.groups = groups
        self.activeConnectionsCount = activeConnectionsCount
        self.serverObservation = serverObservation
        self.updatedAt = updatedAt
        self.remoteManageDisabled = remoteManageDisabled
        self.errorMessage = errorMessage
    }
}
