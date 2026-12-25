import Foundation

public enum ProfileGeneratorError: LocalizedError, Equatable {
    case invalidNodeTag(String)
    case missingDerivedPSK(String)
    case invalidCustomGroup(String)
    case invalidUserRule(String)
    case unsupportedProcessRuleOnIOS
    case invalidDNS(String)
    case serializationFailed

    public var errorDescription: String? {
        switch self {
        case let .invalidNodeTag(tag):
            return "节点名称无效或重复：\(tag)"
        case let .missingDerivedPSK(tag):
            return "节点 \(tag) 缺少预派生 PSK，请先在主应用中派生后再连接"
        case let .invalidCustomGroup(msg):
            return "自定义策略组配置无效：\(msg)"
        case let .invalidUserRule(msg):
            return "自定义规则无效：\(msg)"
        case .unsupportedProcessRuleOnIOS:
            return "受 iOS 系统沙盒限制，不支持按进程名（PROCESS-NAME）分流规则"
        case let .invalidDNS(msg):
            return "DNS 配置无效：\(msg)"
        case .serializationFailed:
            return "运行配置 JSON 编码失败"
        }
    }
}

public struct NodeSecretCredentials: Sendable, Equatable {
    public let password: String
    public let viaPassword: String

    public init(password: String = "", viaPassword: String = "") {
        self.password = password
        self.viaPassword = viaPassword
    }
}

public struct ProfileRenderOptions: Sendable {
    public let isIOS: Bool
    public let cacheFilePath: String?
    public let rulesetDirectory: String?
    public let nodeSecrets: [UUID: NodeSecretCredentials]

    public init(
        isIOS: Bool = true,
        cacheFilePath: String? = nil,
        rulesetDirectory: String? = nil,
        nodeSecrets: [UUID: NodeSecretCredentials] = [:]
    ) {
        self.isIOS = isIOS
        self.cacheFilePath = cacheFilePath
        self.rulesetDirectory = rulesetDirectory
        self.nodeSecrets = nodeSecrets
    }
}

public struct RenderedCoreProfile: Sendable {
    public let json: String
    public let serverHosts: [String]

    public init(json: String, serverHosts: [String]) {
        self.json = json
        self.serverHosts = serverHosts
    }
}

public enum CoreProfileGenerator {
    public static func generate(
        config: AppConfig,
        options: ProfileRenderOptions
    ) throws -> RenderedCoreProfile {
        let built = try buildOutbounds(
            config: config,
            isIOS: options.isIOS,
            nodeSecrets: options.nodeSecrets
        )
        let (ruleSets, ruleSetTags) = CoreProfileRoutingBuilder.buildLocalRuleSets(
            directory: options.rulesetDirectory,
            isIOS: options.isIOS
        )
        let inbounds = CoreProfileRoutingBuilder.buildInbounds(config: config, isIOS: options.isIOS)
        let builtDNS = try CoreProfileRoutingBuilder.buildDNS(
            config: config,
            ruleSetTags: ruleSetTags,
            isIOS: options.isIOS
        )
        let route = try CoreProfileRoutingBuilder.buildRoute(
            config: config,
            context: CoreProfileRoutingBuilder.RouteBuildContext(
                declaredOutbounds: built.declaredTags,
                ruleSets: ruleSets,
                ruleSetTags: ruleSetTags,
                localDNSTag: builtDNS.localDNSTag,
                isIOS: options.isIOS
            )
        )
        let experimental = CoreProfileRoutingBuilder.buildExperimental(
            config: config,
            cacheFilePath: options.cacheFilePath
        )

        let logLevel = config.settings.logLevel
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        var doc: [String: Any] = [
            "log": [
                "level": logLevel.isEmpty ? AppSettings.defaultLogLevel : logLevel,
                "timestamp": true,
            ],
            "dns": builtDNS.document,
            "inbounds": inbounds,
            "outbounds": built.outbounds,
            "route": route,
            "experimental": experimental,
        ]
        if options.isIOS {
            doc["services"] = [
                [
                    "type": "oom-killer",
                    "tag": "oom-killer",
                    "memory_limit": "\(TsubasaXConstants.extensionMemoryHardLimitMiB)MB",
                    "safety_margin": "\(TsubasaXConstants.extensionMemorySafetyMarginMiB)MB",
                ],
            ]
        }

        let data = try JSONSerialization.data(
            withJSONObject: doc,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        guard let json = String(data: data, encoding: .utf8) else {
            throw ProfileGeneratorError.serializationFailed
        }
        return RenderedCoreProfile(json: json, serverHosts: built.serverHosts)
    }

    private struct BuiltOutboundsResult {
        let outbounds: [[String: Any]]
        let declaredTags: Set<String>
        let serverHosts: [String]
    }

    private static func buildOutbounds(
        config: AppConfig,
        isIOS: Bool,
        nodeSecrets: [UUID: NodeSecretCredentials]
    ) throws -> BuiltOutboundsResult {
        var outbounds: [[String: Any]] = []
        var declared: Set<String> = []
        var nodeTags: [String] = []
        var hosts: [String] = []
        var seenHosts: Set<String> = []

        for node in config.activeNodes {
            let tag = node.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if tag.isEmpty || TsubasaXConstants.reservedOutboundTags.contains(tag) {
                throw ProfileGeneratorError.invalidNodeTag(node.name)
            }
            if !declared.insert(tag).inserted {
                throw ProfileGeneratorError.invalidNodeTag(tag)
            }
            let psk = node.derivedPSK.trimmingCharacters(in: .whitespacesAndNewlines)
            let secret = nodeSecrets[node.id]
            let password = secret?.password.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if isIOS, psk.isEmpty {
                throw ProfileGeneratorError.missingDerivedPSK(tag)
            }
            nodeTags.append(tag)
            let viaPassword = secret?.viaPassword.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            outbounds.append(
                buildTsubasaOutbound(
                    TsubasaOutboundBuildInput(
                        node: node,
                        tag: tag,
                        psk: psk,
                        password: password,
                        viaPassword: viaPassword,
                        isIOS: isIOS
                    )
                )
            )

            let host = extractServerHost(node.server)
            if !host.isEmpty, seenHosts.insert(host).inserted {
                hosts.append(host)
            }
        }

        outbounds.append(["type": "direct", "tag": TsubasaXConstants.outboundDirect])
        outbounds.append(["type": "block", "tag": TsubasaXConstants.outboundBlock])
        declared.insert(TsubasaXConstants.outboundDirect)
        declared.insert(TsubasaXConstants.outboundBlock)

        appendBuiltInGroups(
            config: config,
            nodeTags: nodeTags,
            isIOS: isIOS,
            outbounds: &outbounds,
            declared: &declared
        )
        try appendCustomGroups(config: config, outbounds: &outbounds, declared: &declared)
        return BuiltOutboundsResult(outbounds: outbounds, declaredTags: declared, serverHosts: hosts)
    }

    private struct TsubasaOutboundBuildInput {
        let node: TsubasaNode
        let tag: String
        let psk: String
        let password: String
        let viaPassword: String
        let isIOS: Bool
    }

    private static func buildTsubasaOutbound(_ input: TsubasaOutboundBuildInput) -> [String: Any] {
        let node = input.node
        var obj: [String: Any] = [
            "type": "tsubasa",
            "tag": input.tag,
            "server": node.server,
            "obfs": node.obfs,
        ]
        if !input.psk.isEmpty || input.isIOS {
            obj["psk"] = input.psk
        } else if !input.password.isEmpty {
            obj["password"] = input.password
        }
        if !node.transport.isEmpty { obj["transport"] = node.transport }
        if !node.obfsPrefix.isEmpty { obj["obfs_prefix"] = node.obfsPrefix }
        if !node.sni.isEmpty { obj["sni"] = node.sni }
        if !node.pin.isEmpty { obj["tls_pin"] = node.pin }
        if !node.look.isEmpty { obj["look"] = node.look }
        if !node.derivedViaPSK.isEmpty {
            obj["via_psk"] = node.derivedViaPSK
        } else if !input.isIOS, !input.viaPassword.isEmpty {
            obj["via_password"] = input.viaPassword
        }
        return obj
    }
}

extension CoreProfileGenerator {
    private static func appendBuiltInGroups(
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

    private struct GroupBuildContext {
        let config: AppConfig
        let nodeTags: [String]
        let testURL: String
        let probeInterval: String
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
        let aiMembers = [TsubasaXConstants.groupDefault, TsubasaXConstants.groupAuto, TsubasaXConstants.groupFallback] +
            nodeTags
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

    private static func appendCustomGroups(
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

    private static func extractServerHost(_ server: String) -> String {
        let trimmed = server.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") {
            return String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
        }
        if let colon = trimmed.lastIndex(of: ":") {
            return String(trimmed[..<colon])
        }
        return trimmed
    }
}
