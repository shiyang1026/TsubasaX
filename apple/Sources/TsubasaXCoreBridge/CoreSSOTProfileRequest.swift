import Foundation
import TsubasaXShared

public struct CoreSSOTProfileRequest: Codable, Sendable, Equatable {
    public let platform: String
    public let inboundMode: String?
    public let outboundMode: String?
    public let nodes: [CoreSSOTAppNodeInput]
    public let mesh: CoreSSOTMeshInput?
    public let selectedMembers: [String: String]?
    public let customGroups: [CoreSSOTCustomGroupInput]?
    public let userRules: [CoreSSOTUserRuleInput]?
    public let customRuleSets: [CoreSSOTCustomRuleSetInput]?
    public let dns: CoreSSOTDNSInput?
    public let protocolDefaults: TsubasaProtocolOptions?
    public let mixedPort: UInt16?
    public let allowLAN: Bool?
    public let lanDevices: [CoreSSOTLANDeviceKeyInput]?
    public let lanAllowCIDRs: [String]?
    public let tun: CoreSSOTTUNInput?
    public let urlTestURL: String?
    public let logLevel: String?
    public let logDisabled: Bool?
    public let cacheFilePath: String?
    public let rulesetDir: String?
    public let controlAPI: CoreSSOTControlAPIInput?
    public let oomMemoryLimitMB: Int?
    public let oomSafetyMarginMB: Int?

    enum CodingKeys: String, CodingKey {
        case platform
        case inboundMode = "inbound_mode"
        case outboundMode = "outbound_mode"
        case nodes
        case mesh
        case selectedMembers = "selected_members"
        case customGroups = "custom_groups"
        case userRules = "user_rules"
        case customRuleSets = "custom_rule_sets"
        case dns
        case protocolDefaults = "protocol_defaults"
        case mixedPort = "mixed_port"
        case allowLAN = "allow_lan"
        case lanDevices = "lan_devices"
        case lanAllowCIDRs = "lan_allow_cidrs"
        case tun
        case urlTestURL = "url_test_url"
        case logLevel = "log_level"
        case logDisabled = "log_disabled"
        case cacheFilePath = "cache_file_path"
        case rulesetDir = "ruleset_dir"
        case controlAPI = "control_api"
        case oomMemoryLimitMB = "oom_memory_limit_mb"
        case oomSafetyMarginMB = "oom_safety_margin_mb"
    }

    public init(
        platform: String,
        inboundMode: String? = nil,
        outboundMode: String? = nil,
        nodes: [CoreSSOTAppNodeInput],
        mesh: CoreSSOTMeshInput? = nil,
        selectedMembers: [String: String]? = nil,
        customGroups: [CoreSSOTCustomGroupInput]? = nil,
        userRules: [CoreSSOTUserRuleInput]? = nil,
        customRuleSets: [CoreSSOTCustomRuleSetInput]? = nil,
        dns: CoreSSOTDNSInput? = nil,
        protocolDefaults: TsubasaProtocolOptions? = nil,
        mixedPort: UInt16? = nil,
        allowLAN: Bool? = nil,
        lanDevices: [CoreSSOTLANDeviceKeyInput]? = nil,
        lanAllowCIDRs: [String]? = nil,
        tun: CoreSSOTTUNInput? = nil,
        urlTestURL: String? = nil,
        logLevel: String? = nil,
        logDisabled: Bool? = nil,
        cacheFilePath: String? = nil,
        rulesetDir: String? = nil,
        controlAPI: CoreSSOTControlAPIInput? = nil,
        oomMemoryLimitMB: Int? = nil,
        oomSafetyMarginMB: Int? = nil
    ) {
        self.platform = platform
        self.inboundMode = inboundMode
        self.outboundMode = outboundMode
        self.nodes = nodes
        self.mesh = mesh
        self.selectedMembers = selectedMembers
        self.customGroups = customGroups
        self.userRules = userRules
        self.customRuleSets = customRuleSets
        self.dns = dns
        self.protocolDefaults = protocolDefaults
        self.mixedPort = mixedPort
        self.allowLAN = allowLAN
        self.lanDevices = lanDevices
        self.lanAllowCIDRs = lanAllowCIDRs
        self.tun = tun
        self.urlTestURL = urlTestURL
        self.logLevel = logLevel
        self.logDisabled = logDisabled
        self.cacheFilePath = cacheFilePath
        self.rulesetDir = rulesetDir
        self.controlAPI = controlAPI
        self.oomMemoryLimitMB = oomMemoryLimitMB
        self.oomSafetyMarginMB = oomSafetyMarginMB
    }

    public static func from(config: AppConfig, options: ProfileRenderOptions) -> CoreSSOTProfileRequest {
        let nodes = buildNodeInputs(config: config, nodeSecrets: options.nodeSecrets)
        let mesh = buildMeshInput(config: config, options: options)
        let customGroups = buildCustomGroupInputs(config.customGroups)
        let userRules = buildUserRuleInputs(config.userRules)
        let customRuleSets = config.customRuleSets.map(CoreSSOTCustomRuleSetInput.init(config:))
        let dns = buildDNSInput(config.settings.dns)
        let protocolDefaults = config.settings.protocolDefaults?.normalized()
        let tun = buildTUNInput(config: config, isIOS: options.isIOS)
        let desktop = config.settings.desktopNetwork
        let trimmedLogLevel = config.settings.logLevel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmedURLTest = config.settings.urlTestURL.trimmingCharacters(in: .whitespacesAndNewlines)

        let lanDevices: [CoreSSOTLANDeviceKeyInput]? = if options.isIOS || !desktop.allowLAN {
            nil
        } else {
            buildLANDeviceInputs(desktop.lanDevices)
        }
        let lanAllowCIDRs: [String]? = if options.isIOS || !desktop.allowLAN {
            nil
        } else {
            cleanCIDRList(desktop.lanAllowCIDRs)
        }

        return CoreSSOTProfileRequest(
            platform: options.isIOS ? "ios" : "macos",
            inboundMode: options.isIOS ? "tun" : "both",
            outboundMode: config.settings.outboundMode.clashModeName,
            nodes: nodes,
            mesh: mesh,
            selectedMembers: config.selectedMembers.isEmpty ? nil : config.selectedMembers,
            customGroups: customGroups.isEmpty ? nil : customGroups,
            userRules: userRules.isEmpty ? nil : userRules,
            customRuleSets: customRuleSets.isEmpty ? nil : customRuleSets,
            dns: dns,
            protocolDefaults: protocolDefaults,
            mixedPort: options.isIOS ? nil : (desktop.mixedPort > 0 ? desktop.mixedPort : 7890),
            allowLAN: options.isIOS ? nil : desktop.allowLAN,
            lanDevices: lanDevices,
            lanAllowCIDRs: lanAllowCIDRs,
            tun: tun,
            urlTestURL: trimmedURLTest.isEmpty ? nil : trimmedURLTest,
            logLevel: trimmedLogLevel.isEmpty ? AppSettings.defaultLogLevel : trimmedLogLevel,
            cacheFilePath: options.cacheFilePath,
            rulesetDir: options.rulesetDirectory,
            oomMemoryLimitMB: options.isIOS ? TsubasaXConstants.extensionMemoryHardLimitMiB : nil,
            oomSafetyMarginMB: options.isIOS ? TsubasaXConstants.extensionMemorySafetyMarginMiB : nil
        )
    }
}

extension CoreSSOTProfileRequest {
    static func buildNodeInputs(
        config: AppConfig,
        nodeSecrets: [UUID: NodeSecretCredentials]
    ) -> [CoreSSOTAppNodeInput] {
        config.activeNodes.map { node in
            let secret = nodeSecrets[node.id]
            let password = secret?.password.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let viaPassword = secret?.viaPassword.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let psk = node.derivedPSK.trimmingCharacters(in: .whitespacesAndNewlines)
            let viaPSK = node.derivedViaPSK.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanedAlso = node.also
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return CoreSSOTAppNodeInput(
                name: node.name,
                server: node.server,
                password: password.isEmpty ? nil : password,
                psk: psk.isEmpty ? nil : psk,
                viaPassword: viaPassword.isEmpty ? nil : viaPassword,
                viaPSK: viaPSK.isEmpty ? nil : viaPSK,
                transport: node.transport.isEmpty ? nil : node.transport,
                obfs: node.obfs,
                obfsPrefix: node.obfsPrefix.isEmpty ? nil : node.obfsPrefix,
                sni: node.sni.isEmpty ? nil : node.sni,
                pin: node.pin.isEmpty ? nil : node.pin,
                look: node.look.isEmpty ? nil : node.look,
                hello: (!node.look.isEmpty && !node.hello.isEmpty) ? node.hello : nil,
                ip: node.ip.isEmpty ? nil : node.ip,
                also: cleanedAlso.isEmpty ? nil : cleanedAlso,
                protocolOptions: node.protocolOptions?.normalized(),
                enabled: node.enabled
            )
        }
    }

    private static func buildMeshInput(
        config: AppConfig,
        options: ProfileRenderOptions
    ) -> CoreSSOTMeshInput? {
        let mesh = config.settings.mesh
        guard mesh.enabled else { return nil }
        let rawTransport = mesh.transport.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let effectiveTransport = (options.isIOS || rawTransport != "auto") ? "udp" : "auto"
        let trimmedDir = options.meshStateDirectory?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let exits = config.activeMeshExits.map { item in
            let via = item.viaNode.trimmingCharacters(in: .whitespacesAndNewlines)
            return CoreSSOTMeshExitInput(
                tag: item.tag.trimmingCharacters(in: .whitespacesAndNewlines),
                exitNode: item.exitNode.trimmingCharacters(in: .whitespacesAndNewlines),
                viaNode: via.isEmpty ? nil : via,
                enabled: item.enabled
            )
        }
        return CoreSSOTMeshInput(
            enabled: true,
            stateDir: trimmedDir.isEmpty ? nil : trimmedDir,
            transport: effectiveTransport,
            enableDHT: mesh.enableDHT,
            exposeLocalPorts: options.isIOS ? false : mesh.exposeLocalPorts,
            allowRemoteManage: options.isIOS ? false : mesh.allowRemoteManage,
            allowMeshOnly: true,
            exits: exits.isEmpty ? nil : exits
        )
    }

    private static func buildLANDeviceInputs(_ devices: [LANDeviceKey]) -> [CoreSSOTLANDeviceKeyInput]? {
        let items = devices.compactMap { device -> CoreSSOTLANDeviceKeyInput? in
            let name = device.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = device.key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !key.isEmpty else { return nil }
            return CoreSSOTLANDeviceKeyInput(
                id: device.id.uuidString,
                name: name,
                key: key,
                enabled: device.enabled
            )
        }
        return items.isEmpty ? nil : items
    }

    private static func cleanCIDRList(_ cidrs: [String]) -> [String]? {
        let cleaned = cidrs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func buildCustomGroupInputs(_ groups: [CustomGroupConfig]) -> [CoreSSOTCustomGroupInput] {
        groups.map { group in
            CoreSSOTCustomGroupInput(
                tag: group.tag,
                type: group.groupType.rawValue,
                outbounds: group.outbounds,
                defaultMember: group.defaultMember,
                url: group.url,
                interval: group.interval,
                tolerance: group.toleranceMS,
                strategy: group.strategy,
                interruptExistConnections: group.interruptExistConnections ? true : nil
            )
        }
    }

    private static func buildUserRuleInputs(_ rules: [UserRule]) -> [CoreSSOTUserRuleInput] {
        rules.map { rule in
            CoreSSOTUserRuleInput(
                kind: rule.kind.rawValue,
                pattern: rule.pattern,
                outbound: rule.reject ? nil : rule.outbound,
                reject: rule.reject ? true : nil,
                enabled: rule.enabled
            )
        }
    }

    private static func buildDNSInput(_ dns: DNSSettings) -> CoreSSOTDNSInput {
        let bootstrap = dns.bootstrapServer.trimmingCharacters(in: .whitespacesAndNewlines)
        return CoreSSOTDNSInput(
            disableFakeIP: dns.disableFakeIP,
            fakeIPv4Range: dns.fakeIPv4Range,
            fakeIPv6Range: dns.fakeIPv6Range,
            remoteProtocol: dns.remoteProtocol.rawValue,
            remoteServer: dns.remoteServer,
            directProtocol: dns.directProtocol.rawValue,
            directServer: dns.directServer,
            bootstrapServer: bootstrap.isEmpty ? nil : bootstrap,
            enableIPv6: dns.enableIPv6
        )
    }

    private static func buildTUNInput(config: AppConfig, isIOS: Bool) -> CoreSSOTTUNInput {
        if isIOS {
            let mobile = config.settings.mobileNetwork
            return CoreSSOTTUNInput(
                mtu: mobile.effectiveMTU,
                stack: mobile.tunStack.rawValue,
                autoRoute: true,
                strictRoute: true,
                ipv4Address: mobile.tunIPv4Address,
                ipv6Address: mobile.tunIPv6Address,
                includeAllNetworks: mobile.includeAllNetworks,
                conservativeMTU: mobile.conservativeMTU
            )
        }
        let desktop = config.settings.desktopNetwork
        return CoreSSOTTUNInput(
            mtu: UInt32(max(576, desktop.tunMTU)),
            stack: "mixed",
            autoRoute: true,
            strictRoute: desktop.tunStrictRoute,
            ipv4Address: TsubasaXConstants.defaultTunIPv4,
            ipv6Address: TsubasaXConstants.defaultTunIPv6,
            excludeLocalAndContinuity: desktop.excludeLocalAndContinuityInTUN
        )
    }
}

public struct CoreSSOTDelayProbeOptions: Sendable, Equatable {
    public let targetNodes: [String]?
    public let controlAddr: String
    public let bearerToken: String?
    public let platform: String

    public init(
        targetNodes: [String]? = nil,
        controlAddr: String = "",
        bearerToken: String? = nil,
        platform: String
    ) {
        self.targetNodes = targetNodes
        self.controlAddr = controlAddr
        self.bearerToken = bearerToken
        self.platform = platform
    }
}

public struct CoreSSOTDelayProbeRequest: Codable, Sendable, Equatable {
    public let platform: String?
    public let nodes: [CoreSSOTAppNodeInput]
    public let targetNodes: [String]?
    public let controlAddr: String
    public let bearerToken: String?
    public let enableIPv6: Bool?
    public let urlTestURL: String?
    public let protocolDefaults: TsubasaProtocolOptions?

    enum CodingKeys: String, CodingKey {
        case platform
        case nodes
        case targetNodes = "target_nodes"
        case controlAddr = "control_addr"
        case bearerToken = "bearer_token"
        case enableIPv6 = "enable_ipv6"
        case urlTestURL = "url_test_url"
        case protocolDefaults = "protocol_defaults"
    }

    public init(
        platform: String? = nil,
        nodes: [CoreSSOTAppNodeInput],
        targetNodes: [String]? = nil,
        controlAddr: String,
        bearerToken: String? = nil,
        enableIPv6: Bool? = nil,
        urlTestURL: String? = nil,
        protocolDefaults: TsubasaProtocolOptions? = nil
    ) {
        self.platform = platform
        self.nodes = nodes
        self.targetNodes = targetNodes
        self.controlAddr = controlAddr
        self.bearerToken = bearerToken
        self.enableIPv6 = enableIPv6
        self.urlTestURL = urlTestURL
        self.protocolDefaults = protocolDefaults
    }

    public static func from(
        config: AppConfig,
        nodeSecrets: [UUID: NodeSecretCredentials],
        options: CoreSSOTDelayProbeOptions
    ) -> CoreSSOTDelayProbeRequest {
        let trimmedTargets = options.targetNodes?
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let trimmedURLTest = config.settings.urlTestURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedToken = options.bearerToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return CoreSSOTDelayProbeRequest(
            platform: options.platform,
            nodes: CoreSSOTProfileRequest.buildNodeInputs(config: config, nodeSecrets: nodeSecrets),
            targetNodes: (trimmedTargets?.isEmpty ?? true) ? nil : trimmedTargets,
            controlAddr: options.controlAddr,
            bearerToken: trimmedToken.isEmpty ? nil : trimmedToken,
            enableIPv6: config.settings.dns.enableIPv6,
            urlTestURL: trimmedURLTest.isEmpty ? nil : trimmedURLTest,
            protocolDefaults: config.settings.protocolDefaults?.normalized()
        )
    }
}

public struct CoreSSOTProfileResponse: Codable, Sendable, Equatable {
    public let configJSON: String
    public let serverHosts: [String]

    enum CodingKeys: String, CodingKey {
        case configJSON = "config_json"
        case serverHosts = "server_hosts"
    }

    public init(configJSON: String, serverHosts: [String]) {
        self.configJSON = configJSON
        self.serverHosts = serverHosts
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        configJSON = try container.decode(String.self, forKey: .configJSON)
        serverHosts = try container.decodeIfPresent([String].self, forKey: .serverHosts) ?? []
    }

    public func toRenderedCoreProfile() -> RenderedCoreProfile {
        RenderedCoreProfile(json: configJSON, serverHosts: serverHosts)
    }
}
