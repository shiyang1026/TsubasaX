import Foundation

extension CoreProfileGenerator {
    static func buildMeshEndpoints(
        config: AppConfig,
        options: ProfileRenderOptions
    ) -> [[String: Any]]? {
        let mesh = config.settings.mesh
        guard mesh.enabled else { return nil }
        let rawTransport = mesh.transport.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let effectiveTransport = (options.isIOS || rawTransport != "auto") ? "udp" : "auto"
        var endpoint: [String: Any] = [
            "type": TsubasaXConstants.meshEndpointType,
            "tag": TsubasaXConstants.meshEndpointTag,
            "transport": effectiveTransport,
            "enable_dht": mesh.enableDHT,
            "expose_local_ports": options.isIOS ? false : mesh.exposeLocalPorts,
            "allow_remote_manage": options.isIOS ? false : mesh.allowRemoteManage,
        ]
        if let dir = options.meshStateDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty {
            endpoint["state_dir"] = dir
        }
        return [endpoint]
    }

    static func applyProtocolTuningFields(
        node: TsubasaNode,
        defaults: TsubasaProtocolOptions?,
        into obj: inout [String: Any]
    ) {
        let nodeOpts = node.protocolOptions?.normalized()
        let defaultOpts = defaults?.normalized()
        if let noTailRepair = nodeOpts?.noTailRepair ?? defaultOpts?.noTailRepair {
            obj["no_tail_repair"] = noTailRepair
        }
        let rawAutotune = nodeOpts?.autotune ?? defaultOpts?.autotune
        if node.obfs, node.look.isEmpty, let autotune = rawAutotune, !autotune.isEmpty {
            obj["autotune"] = autotune
        }
    }

    static func appendBuiltInGroups(
        config: AppConfig,
        nodeTags: [String],
        isIOS: Bool,
        outbounds: inout [[String: Any]],
        declared: inout Set<String>
    ) {
        let testURL = config.settings.urlTestURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveURL = testURL.isEmpty ? TsubasaXConstants.defaultURLTest : testURL
        let probeInterval = isIOS ? "5m" : "3m"

        if nodeTags.isEmpty {
            appendEmptyNodeGroups(outbounds: &outbounds)
        } else {
            let groupCtx = GroupBuildContext(
                config: config,
                nodeTags: nodeTags,
                testURL: effectiveURL,
                probeInterval: probeInterval
            )
            appendPopulatedNodeGroups(
                context: groupCtx,
                outbounds: &outbounds,
                declared: &declared
            )
        }

        declared.insert(TsubasaXConstants.groupDefault)
        declared.insert(TsubasaXConstants.groupAI)
        declared.insert(TsubasaXConstants.groupDirectCN)
    }

    static func appendCustomGroups(
        config: AppConfig,
        outbounds: inout [[String: Any]],
        declared: inout Set<String>
    ) throws {
        let testURL = config.settings.urlTestURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveURL = testURL.isEmpty ? TsubasaXConstants.defaultURLTest : testURL

        for group in config.customGroups {
            let tag = group.tag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tag.isEmpty, !declared.contains(tag) else {
                throw ProfileGeneratorError.invalidCustomGroup(group.tag)
            }
            let members = group.outbounds.filter { $0 != tag && declared.contains($0) }
            guard !members.isEmpty else {
                continue
            }
            declared.insert(tag)
            outbounds.append(
                buildCustomGroupObject(
                    group,
                    tag: tag,
                    members: members,
                    effectiveURL: effectiveURL
                )
            )
        }
    }

    static func extractServerHost(_ server: String) -> String {
        let trimmed = server.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") {
            return String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
        }
        if let colon = trimmed.lastIndex(of: ":") {
            return String(trimmed[..<colon])
        }
        return trimmed
    }

    private struct GroupBuildContext {
        let config: AppConfig
        let nodeTags: [String]
        let testURL: String
        let probeInterval: String
    }

    private static func appendEmptyNodeGroups(outbounds: inout [[String: Any]]) {
        outbounds.append([
            "type": "selector",
            "tag": TsubasaXConstants.groupDefault,
            "outbounds": [TsubasaXConstants.outboundDirect],
            "default": TsubasaXConstants.outboundDirect,
        ])
        outbounds.append([
            "type": "selector",
            "tag": TsubasaXConstants.groupAI,
            "outbounds": [TsubasaXConstants.groupDefault, TsubasaXConstants.outboundDirect],
            "default": TsubasaXConstants.groupDefault,
        ])
        outbounds.append([
            "type": "selector",
            "tag": TsubasaXConstants.groupDirectCN,
            "outbounds": [TsubasaXConstants.outboundDirect, TsubasaXConstants.groupDefault],
            "default": TsubasaXConstants.outboundDirect,
        ])
    }

    private static func appendPopulatedNodeGroups(
        context: GroupBuildContext,
        outbounds: inout [[String: Any]],
        declared: inout Set<String>
    ) {
        let config = context.config
        let nodeTags = context.nodeTags
        let testURL = context.testURL
        let probeInterval = context.probeInterval
        outbounds.append([
            "type": "urltest",
            "tag": TsubasaXConstants.groupAuto,
            "outbounds": nodeTags,
            "url": testURL,
            "interval": probeInterval,
            "tolerance": 50,
        ])
        outbounds.append([
            "type": "fallback",
            "tag": TsubasaXConstants.groupFallback,
            "outbounds": nodeTags,
            "url": testURL,
            "interval": probeInterval,
        ])
        declared.insert(TsubasaXConstants.groupAuto)
        declared.insert(TsubasaXConstants.groupFallback)

        let defaultMembers = [TsubasaXConstants.groupAuto, TsubasaXConstants.groupFallback]
            + nodeTags + [TsubasaXConstants.outboundDirect]
        let defaultSelected = selectedOrFallback(
            config.selectedMembers[TsubasaXConstants.groupDefault],
            members: defaultMembers,
            fallback: TsubasaXConstants.groupAuto
        )
        let aiMembers = [
            TsubasaXConstants.groupDefault,
            TsubasaXConstants.groupAuto,
            TsubasaXConstants.groupFallback,
        ] + nodeTags
        let aiSelected = selectedOrFallback(
            config.selectedMembers[TsubasaXConstants.groupAI],
            members: aiMembers,
            fallback: TsubasaXConstants.groupDefault
        )
        let cnMembers = [TsubasaXConstants.outboundDirect, TsubasaXConstants.groupDefault]
        let cnSelected = selectedOrFallback(
            config.selectedMembers[TsubasaXConstants.groupDirectCN],
            members: cnMembers,
            fallback: TsubasaXConstants.outboundDirect
        )

        outbounds.append([
            "type": "selector",
            "tag": TsubasaXConstants.groupDefault,
            "outbounds": defaultMembers,
            "default": defaultSelected,
        ])
        outbounds.append([
            "type": "selector",
            "tag": TsubasaXConstants.groupAI,
            "outbounds": aiMembers,
            "default": aiSelected,
        ])
        outbounds.append([
            "type": "selector",
            "tag": TsubasaXConstants.groupDirectCN,
            "outbounds": cnMembers,
            "default": cnSelected,
        ])
    }

    private static func buildCustomGroupObject(
        _ group: CustomGroupConfig,
        tag: String,
        members: [String],
        effectiveURL: String
    ) -> [String: Any] {
        var obj: [String: Any] = [
            "type": group.groupType.rawValue,
            "tag": tag,
            "outbounds": members,
        ]
        if group.interruptExistConnections {
            obj["interrupt_exist_connections"] = true
        }
        switch group.groupType {
        case .selector:
            if let def = group.defaultMember, members.contains(def) { obj["default"] = def }
        case .urltest:
            obj["url"] = group.url ?? effectiveURL
            if let interval = group.interval { obj["interval"] = interval }
            if let tol = group.toleranceMS { obj["tolerance"] = Int(tol) }
        case .fallback:
            obj["url"] = group.url ?? effectiveURL
            if let interval = group.interval { obj["interval"] = interval }
        case .loadbalance:
            obj["url"] = group.url ?? effectiveURL
            if let interval = group.interval { obj["interval"] = interval }
            if let strategy = group.strategy { obj["strategy"] = strategy }
        }
        return obj
    }

    private static func selectedOrFallback(_ candidate: String?, members: [String], fallback: String) -> String {
        if let candidate, members.contains(candidate) { return candidate }
        return fallback
    }
}

extension CoreProfileRoutingBuilder {
    private static let defaultPrivateSourceCIDRs: [String] = [
        "127.0.0.0/8",
        "::1/128",
        "10.0.0.0/8",
        "172.16.0.0/12",
        "192.168.0.0/16",
        "100.64.0.0/10",
        "169.254.0.0/16",
        "fc00::/7",
        "fe80::/10",
    ]

    static func attachLANDeviceUsers(desktop: DesktopNetworkSettings, into mixedInbound: inout [String: Any]) {
        let users = desktop.lanDevices.compactMap { device -> [String: String]? in
            guard device.enabled else { return nil }
            let name = device.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = device.key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !key.isEmpty else { return nil }
            return ["username": name, "password": key]
        }
        if !users.isEmpty {
            mixedInbound["users"] = users
        }
    }

    static func buildLANProtectionRule(config: AppConfig, isIOS: Bool) -> [String: Any]? {
        guard !isIOS else { return nil }
        let desktop = config.settings.desktopNetwork
        guard desktop.allowLAN else { return nil }
        let hasActiveDevices = desktop.lanDevices.contains {
            $0.enabled
                && !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !$0.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let extraCIDRs = desktop.lanAllowCIDRs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard hasActiveDevices || !extraCIDRs.isEmpty else { return nil }
        return [
            "inbound": ["mixed-in"],
            "source_ip_cidr": defaultPrivateSourceCIDRs + extraCIDRs,
            "invert": true,
            "action": "reject",
        ]
    }
}
