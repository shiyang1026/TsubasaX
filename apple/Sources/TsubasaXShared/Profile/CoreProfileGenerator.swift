import Foundation

public enum ProfileGeneratorError: LocalizedError, Equatable {
    case invalidNodeTag(String)
    case missingDerivedPSK(String)
    case missingAnyTLSPassword(String)
    case invalidNodeServer(String)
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
        case let .missingAnyTLSPassword(tag):
            return "节点 \(tag) 使用 TCP/AnyTLS 传输时缺少节点密码"
        case let .invalidNodeServer(server):
            return "节点服务器地址无效：\(server)"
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
    public let meshStateDirectory: String?
    public let nodeSecrets: [UUID: NodeSecretCredentials]

    public init(
        isIOS: Bool = true,
        cacheFilePath: String? = nil,
        rulesetDirectory: String? = nil,
        meshStateDirectory: String? = nil,
        nodeSecrets: [UUID: NodeSecretCredentials] = [:]
    ) {
        self.isIOS = isIOS
        self.cacheFilePath = cacheFilePath
        self.rulesetDirectory = rulesetDirectory
        self.meshStateDirectory = meshStateDirectory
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
        if let endpoints = buildMeshEndpoints(config: config, options: options) {
            doc["endpoints"] = endpoints
        }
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

    private struct NodeExpandContext {
        let isIOS: Bool
        let effectiveURL: String
        let probeInterval: String
        let nodeSecrets: [UUID: NodeSecretCredentials]
        let protocolDefaults: TsubasaProtocolOptions?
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

        let rawTestURL = config.settings.urlTestURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let context = NodeExpandContext(
            isIOS: isIOS,
            effectiveURL: rawTestURL.isEmpty ? TsubasaXConstants.defaultURLTest : rawTestURL,
            probeInterval: isIOS ? "5m" : "3m",
            nodeSecrets: nodeSecrets,
            protocolDefaults: config.settings.protocolDefaults?.normalized()
        )

        for node in config.activeNodes {
            let tag = try appendNodeOutbounds(
                node: node,
                context: context,
                outbounds: &outbounds,
                declared: &declared
            )
            nodeTags.append(tag)
            let host = extractServerHost(node.server)
            if !host.isEmpty, seenHosts.insert(host).inserted {
                hosts.append(host)
            }
        }

        if config.settings.mesh.enabled {
            declared.insert(TsubasaXConstants.meshEndpointTag)
            for exit in config.activeMeshExits {
                let tag = exit.tag.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !tag.isEmpty,
                      !TsubasaXConstants.reservedOutboundTags.contains(tag),
                      declared.insert(tag).inserted
                else {
                    throw ProfileGeneratorError.invalidNodeTag(exit.tag)
                }
                var exitObj: [String: Any] = [
                    "type": TsubasaXConstants.meshExitOutboundType,
                    "tag": tag,
                    "endpoint": TsubasaXConstants.meshEndpointTag,
                    "exit_node": exit.exitNode.trimmingCharacters(in: .whitespacesAndNewlines),
                ]
                let via = exit.viaNode.trimmingCharacters(in: .whitespacesAndNewlines)
                if !via.isEmpty {
                    exitObj["via_node"] = via
                }
                outbounds.append(exitObj)
                nodeTags.append(tag)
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
}

extension CoreProfileGenerator {
    private static func appendNodeOutbounds(
        node: TsubasaNode,
        context: NodeExpandContext,
        outbounds: inout [[String: Any]],
        declared: inout Set<String>
    ) throws -> String {
        let tag = node.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if tag.isEmpty || TsubasaXConstants.reservedOutboundTags.contains(tag) {
            throw ProfileGeneratorError.invalidNodeTag(node.name)
        }
        if !declared.insert(tag).inserted {
            throw ProfileGeneratorError.invalidNodeTag(tag)
        }
        let psk = node.derivedPSK.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = context.nodeSecrets[node.id]
        let password = secret?.password.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let viaPassword = secret?.viaPassword.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let transport = node.transport.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let viaPSK = node.derivedViaPSK.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasVia = !viaPSK.isEmpty || !viaPassword.isEmpty

        if context.isIOS, transport != "tcp", psk.isEmpty {
            throw ProfileGeneratorError.missingDerivedPSK(tag)
        }

        if transport == "tcp" {
            if hasVia {
                throw ProfileGeneratorError.invalidNodeServer("中继链 via 不支持 tcp/anytls 传输")
            }
            guard !password.isEmpty else {
                throw ProfileGeneratorError.missingAnyTLSPassword(tag)
            }
            let anytls = try buildAnyTLSOutbound(tag: tag, node: node, password: password, isIOS: context.isIOS)
            outbounds.append(anytls)
            return tag
        }

        if transport == "auto", !password.isEmpty, !hasVia {
            let autoInput = AutoNodeExpandInput(
                node: node,
                tag: tag,
                psk: psk,
                password: password,
                viaPassword: viaPassword,
                context: context
            )
            try appendAutoNodeOutbounds(autoInput, outbounds: &outbounds, declared: &declared)
            return tag
        }

        outbounds.append(
            buildTsubasaOutbound(
                TsubasaOutboundBuildInput(
                    node: node,
                    tag: tag,
                    psk: psk,
                    password: password,
                    viaPassword: viaPassword,
                    isIOS: context.isIOS,
                    transportOverride: transport == "auto" ? "udp" : nil,
                    stripTLSFallbackFields: transport == "auto",
                    protocolDefaults: context.protocolDefaults
                )
            )
        )
        return tag
    }

    private struct AutoNodeExpandInput {
        let node: TsubasaNode
        let tag: String
        let psk: String
        let password: String
        let viaPassword: String
        let context: NodeExpandContext
    }

    private static func appendAutoNodeOutbounds(
        _ input: AutoNodeExpandInput,
        outbounds: inout [[String: Any]],
        declared: inout Set<String>
    ) throws {
        let primaryTag = "\(input.tag)::tsubasa"
        let fallbackTag = "\(input.tag)::anytls"
        guard declared.insert(primaryTag).inserted else {
            throw ProfileGeneratorError.invalidNodeTag(primaryTag)
        }
        guard declared.insert(fallbackTag).inserted else {
            throw ProfileGeneratorError.invalidNodeTag(fallbackTag)
        }
        let primary = buildTsubasaOutbound(
            TsubasaOutboundBuildInput(
                node: input.node,
                tag: primaryTag,
                psk: input.psk,
                password: input.password,
                viaPassword: input.viaPassword,
                isIOS: input.context.isIOS,
                transportOverride: "udp",
                stripTLSFallbackFields: true,
                protocolDefaults: input.context.protocolDefaults
            )
        )
        let anytls = try buildAnyTLSOutbound(
            tag: fallbackTag,
            node: input.node,
            password: input.password,
            isIOS: input.context.isIOS
        )
        let fbGroup: [String: Any] = [
            "type": "fallback",
            "tag": input.tag,
            "outbounds": [primaryTag, fallbackTag],
            "url": input.context.effectiveURL,
            "interval": input.context.probeInterval,
        ]
        outbounds.append(primary)
        outbounds.append(anytls)
        outbounds.append(fbGroup)
    }

    private struct TsubasaOutboundBuildInput {
        let node: TsubasaNode
        let tag: String
        let psk: String
        let password: String
        let viaPassword: String
        let isIOS: Bool
        var transportOverride: String?
        var stripTLSFallbackFields: Bool = false
        var protocolDefaults: TsubasaProtocolOptions?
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
        let effectiveTransport = input.transportOverride ?? node.transport
        if !effectiveTransport.isEmpty { obj["transport"] = effectiveTransport }
        if !node.obfsPrefix.isEmpty { obj["obfs_prefix"] = node.obfsPrefix }
        if !node.sni.isEmpty { obj["sni"] = node.sni }
        if !input.stripTLSFallbackFields, !node.pin.isEmpty { obj["tls_pin"] = node.pin }
        if !node.look.isEmpty {
            obj["look"] = node.look
            if !node.hello.isEmpty { obj["hello"] = node.hello }
        }
        if !node.ip.isEmpty { obj["ip"] = node.ip }
        if !node.derivedViaPSK.isEmpty {
            obj["via_psk"] = node.derivedViaPSK
        } else if !input.isIOS, !input.viaPassword.isEmpty {
            obj["via_password"] = input.viaPassword
        }
        applyProtocolTuningFields(node: node, defaults: input.protocolDefaults, into: &obj)
        return obj
    }

    private static func buildAnyTLSOutbound(
        tag: String,
        node: TsubasaNode,
        password: String,
        isIOS: Bool
    ) throws -> [String: Any] {
        let (host, port) = try splitHostPortStrict(node.server)
        var tlsObj: [String: Any] = ["enabled": true]
        let explicitSNI = node.sni.trimmingCharacters(in: .whitespacesAndNewlines)
        let sni: String = if !explicitSNI.isEmpty {
            explicitSNI
        } else if !isIPLiteral(host) {
            host
        } else {
            ""
        }
        if !sni.isEmpty {
            tlsObj["server_name"] = sni
        }
        let rawPin = node.pin.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rawPin.isEmpty {
            guard let pinB64 = hexPinToBase64(rawPin) else {
                throw ProfileGeneratorError.invalidNodeServer("无效的 TLS SPKI 指纹")
            }
            tlsObj["certificate_public_key_sha256"] = [pinB64]
        } else if sni.isEmpty {
            tlsObj["server_name"] = "node.tsubasax.local"
        }

        return [
            "type": "anytls",
            "tag": tag,
            "server": host,
            "server_port": port,
            "password": password,
            "idle_session_check_interval": "30s",
            "idle_session_timeout": "30s",
            "min_idle_session": isIOS ? 0 : 1,
            "tls": tlsObj,
        ]
    }

    private static func splitHostPortStrict(_ raw: String) throws -> (String, Int) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") {
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            let rest = trimmed[trimmed.index(after: close)...]
            if rest.hasPrefix(":"), let port = Int(rest.dropFirst()), (1...65535).contains(port), !host.isEmpty {
                return (host, port)
            }
            throw ProfileGeneratorError.invalidNodeServer(raw)
        }
        guard let colon = trimmed.lastIndex(of: ":") else {
            throw ProfileGeneratorError.invalidNodeServer(raw)
        }
        let host = String(trimmed[..<colon])
        guard !host.isEmpty, !host.contains(":"),
              let port = Int(trimmed[trimmed.index(after: colon)...]),
              (1...65535).contains(port)
        else {
            throw ProfileGeneratorError.invalidNodeServer(raw)
        }
        return (host, port)
    }

    private static func hexPinToBase64(_ rawPin: String) -> String? {
        guard let normalized = try? TsubasaURIParser.normalizeTLSPin(rawPin), !normalized.isEmpty else {
            return nil
        }
        var data = Data()
        data.reserveCapacity(32)
        var idx = normalized.startIndex
        while idx < normalized.endIndex {
            let next = normalized.index(idx, offsetBy: 2)
            guard let byte = UInt8(normalized[idx..<next], radix: 16) else { return nil }
            data.append(byte)
            idx = next
        }
        return data.count == 32 ? data.base64EncodedString() : nil
    }

    private static func isIPLiteral(_ host: String) -> Bool {
        IPv4CIDR.isIPv4Literal(host) || IPv4CIDR.isIPv6Literal(host)
    }
}
