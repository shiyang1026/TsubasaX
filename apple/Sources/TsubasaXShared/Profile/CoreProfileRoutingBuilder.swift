import Foundation

enum CoreProfileRoutingBuilder {
    static func buildInbounds(config: AppConfig, isIOS: Bool) -> [[String: Any]] {
        if !isIOS {
            return buildDesktopInbounds(config: config)
        }
        let mobile = config.settings.mobileNetwork
        var addresses = [mobile.tunIPv4Address]
        let ipv6Prefix = mobile.tunIPv6Address.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ipv6Prefix.isEmpty {
            addresses.append(ipv6Prefix)
        }
        // sing-tun rejects system/mixed stacks when includeAllNetworks is active on Apple NetworkExtension.
        let iosStack = mobile.includeAllNetworks ? IOSTUNStack.gvisor.rawValue : mobile.tunStack.rawValue
        let tunInbound: [String: Any] = [
            "type": "tun",
            "tag": "tun-in",
            "address": addresses,
            "dns_mode": "hijack",
            "auto_route": true,
            "strict_route": true,
            "stack": iosStack,
            "mtu": Int(mobile.effectiveMTU),
        ]
        return [tunInbound]
    }

    static func buildLocalRuleSets(
        directory: String?,
        isIOS: Bool = true
    ) -> ([[String: Any]], Set<String>) {
        let candidates = [
            (TsubasaXConstants.rulesetGeositeCN, "\(TsubasaXConstants.rulesetGeositeCN).srs"),
            (TsubasaXConstants.rulesetGeoIPCN, "\(TsubasaXConstants.rulesetGeoIPCN).srs"),
            (TsubasaXConstants.rulesetGeositeAI, "\(TsubasaXConstants.rulesetGeositeAI).srs"),
        ]
        // Desktop tsubasax-core always materializes embedded baseline .srs files into <workdir>/rulesets/.
        if !isIOS {
            var sets: [[String: Any]] = []
            var tags: Set<String> = []
            for (tag, filename) in candidates {
                sets.append([
                    "type": "local",
                    "tag": tag,
                    "format": "binary",
                    "path": "rulesets/\(filename)",
                ])
                tags.insert(tag)
            }
            return (sets, tags)
        }
        guard let dir = directory?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty else {
            return ([], [])
        }
        let fm = FileManager.default
        let baseURL = URL(fileURLWithPath: dir, isDirectory: true)
        var sets: [[String: Any]] = []
        var tags: Set<String> = []
        for (tag, filename) in candidates {
            let fileURL = baseURL.appendingPathComponent(filename)
            if fm.fileExists(atPath: fileURL.path) {
                sets.append([
                    "type": "local",
                    "tag": tag,
                    "format": "binary",
                    "path": fileURL.path,
                ])
                tags.insert(tag)
            }
        }
        return (sets, tags)
    }

    static func buildDNS(
        config: AppConfig,
        ruleSetTags: Set<String>,
        isIOS: Bool
    ) throws -> (document: [String: Any], localDNSTag: String) {
        let dns = config.settings.dns
        var servers: [[String: Any]] = []

        let bootstrap = dns.bootstrapServer.trimmingCharacters(in: .whitespacesAndNewlines)
        if bootstrap.isEmpty {
            servers.append(["type": "local", "tag": TsubasaXConstants.dnsBootstrap])
        } else {
            guard IPv4CIDR.isIPv4Literal(bootstrap) || IPv4CIDR.isIPv6Literal(bootstrap) else {
                throw ProfileGeneratorError.invalidDNS("Bootstrap DNS 必须为 IP 地址：\(bootstrap)")
            }
            servers.append(["type": "udp", "tag": TsubasaXConstants.dnsBootstrap, "server": bootstrap])
        }

        servers.append(buildDirectDNSServer(dns: dns))
        let localDNSTag = resolveLocalDNSTag(
            bootstrap: bootstrap,
            directProtocol: dns.directProtocol,
            servers: &servers
        )
        servers.append(buildRemoteDNSServer(dns: dns))

        let fakeIPEnabled = !dns.disableFakeIP
        if fakeIPEnabled {
            var fakeIP: [String: Any] = [
                "type": "fakeip",
                "tag": TsubasaXConstants.dnsFakeIP,
                "inet4_range": dns.fakeIPv4Range,
            ]
            if dns.enableIPv6 {
                fakeIP["inet6_range"] = dns.fakeIPv6Range
            }
            servers.append(fakeIP)
        }

        if config.settings.mesh.enabled {
            servers.append([
                "type": TsubasaXConstants.meshDNSType,
                "tag": TsubasaXConstants.meshDNSTag,
                "endpoint": TsubasaXConstants.meshEndpointTag,
            ])
        }

        var rules = buildDNSRules(
            config: config,
            ruleSetTags: ruleSetTags,
            fakeIPEnabled: fakeIPEnabled,
            localDNSTag: localDNSTag
        )
        if config.settings.mesh.enabled {
            rules.insert([
                "domain_suffix": [".internal"],
                "server": TsubasaXConstants.meshDNSTag,
            ], at: 0)
        }
        var doc: [String: Any] = [
            "servers": servers,
            "rules": rules,
            "final": TsubasaXConstants.dnsRemote,
            "strategy": dns.enableIPv6 ? "prefer_ipv4" : "ipv4_only",
            "reverse_mapping": true,
        ]
        if isIOS {
            doc["cache_capacity"] = TsubasaXConstants.defaultIOSDNSCacheCapacity
        }
        return (doc, localDNSTag)
    }

    struct RouteBuildContext {
        let declaredOutbounds: Set<String>
        let ruleSets: [[String: Any]]
        let ruleSetTags: Set<String>
        let localDNSTag: String
        let isIOS: Bool
    }

    static func buildRoute(
        config: AppConfig,
        context: RouteBuildContext
    ) throws -> [String: Any] {
        var rules: [[String: Any]] = []

        // Place IPv6 reject before sniff so sing-box PreMatch rejects IPv6 at L3 (SYN -> RST+ACK,
        // UDP -> ICMPv6 Port Unreachable) without completing a local TCP handshake on system stack.
        if context.isIOS, !config.settings.dns.enableIPv6 {
            rules.append(["ip_version": 6, "action": "reject"])
        }
        if let lanGuardRule = buildLANProtectionRule(config: config, isIOS: context.isIOS) {
            rules.append(lanGuardRule)
        }

        rules.append(contentsOf: [
            ["action": "sniff", "sniffer": ["tls", "http", "quic", "dns"]],
            ["protocol": "dns", "action": "hijack-dns"],
        ])
        if config.settings.mesh.enabled {
            rules.append([
                "preferred_by": [TsubasaXConstants.meshEndpointTag],
                "outbound": TsubasaXConstants.meshEndpointTag,
            ])
        }
        rules.append(contentsOf: [
            [
                "clash_mode": "Direct",
                "domain_suffix": TsubasaXConstants.localDomainSuffixes,
                "action": "resolve",
                "server": context.localDNSTag,
            ],
            ["clash_mode": "Direct", "outbound": TsubasaXConstants.outboundDirect],
            ["clash_mode": "Global", "ip_is_private": true, "outbound": TsubasaXConstants.outboundDirect],
            [
                "clash_mode": "Global",
                "domain_suffix": TsubasaXConstants.localDomainSuffixes,
                "action": "resolve",
                "server": context.localDNSTag,
            ],
            [
                "clash_mode": "Global",
                "domain_suffix": TsubasaXConstants.localDomainSuffixes,
                "outbound": TsubasaXConstants.outboundDirect,
            ],
            ["clash_mode": "Global", "outbound": TsubasaXConstants.groupDefault],
        ])

        try rules.append(contentsOf: buildUserRuleEntries(config: config, context: context))

        rules.append(["ip_is_private": true, "outbound": TsubasaXConstants.outboundDirect])
        rules.append([
            "domain_suffix": TsubasaXConstants.localDomainSuffixes,
            "action": "resolve",
            "server": context.localDNSTag,
        ])
        rules.append([
            "domain_suffix": TsubasaXConstants.localDomainSuffixes,
            "outbound": TsubasaXConstants.outboundDirect,
        ])

        if context.ruleSetTags.contains(TsubasaXConstants.rulesetGeositeAI) {
            rules.append(["rule_set": [TsubasaXConstants.rulesetGeositeAI], "outbound": TsubasaXConstants.groupAI])
        }

        var cnSets: [String] = []
        if context.ruleSetTags
            .contains(TsubasaXConstants.rulesetGeositeCN) { cnSets.append(TsubasaXConstants.rulesetGeositeCN) }
        if context.ruleSetTags
            .contains(TsubasaXConstants.rulesetGeoIPCN) { cnSets.append(TsubasaXConstants.rulesetGeoIPCN) }
        if !cnSets.isEmpty {
            rules.append(["rule_set": cnSets, "outbound": TsubasaXConstants.groupDirectCN])
        }

        var route: [String: Any] = [
            "rules": rules,
            "final": TsubasaXConstants.groupDefault,
            "default_domain_resolver": TsubasaXConstants.dnsBootstrap,
        ]
        if !context.isIOS {
            route["find_process"] = true
            route["auto_detect_interface"] = true
        }
        if !context.ruleSets.isEmpty {
            route["rule_set"] = context.ruleSets
        }
        return route
    }

    private static func buildUserRuleEntries(
        config: AppConfig,
        context: RouteBuildContext
    ) throws -> [[String: Any]] {
        var entries: [[String: Any]] = []
        for rule in config.userRules where rule.enabled {
            if context.isIOS, rule.kind == .processName {
                throw ProfileGeneratorError.unsupportedProcessRuleOnIOS
            }
            let pattern = rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pattern.isEmpty else {
                throw ProfileGeneratorError.invalidUserRule("规则匹配值不能为空")
            }
            var entry = buildRuleMatcher(kind: rule.kind, pattern: pattern)
            if rule.reject {
                entry["action"] = "reject"
            } else {
                let target = rule.outbound.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !target.isEmpty, context.declaredOutbounds.contains(target) else {
                    throw ProfileGeneratorError.invalidUserRule("未知出站策略：\(target)")
                }
                entry["outbound"] = target
            }
            entries.append(entry)
        }
        return entries
    }
}

extension CoreProfileRoutingBuilder {
    static func buildExperimental(config: AppConfig, cacheFilePath: String?) -> [String: Any] {
        var cacheFile: [String: Any] = [
            "enabled": true,
            "store_fakeip": !config.settings.dns.disableFakeIP,
        ]
        if let path = cacheFilePath?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
            cacheFile["path"] = path
        }
        return [
            "cache_file": cacheFile,
            "clash_api": [
                "default_mode": config.settings.outboundMode.clashModeName,
            ],
        ]
    }

    private static func buildDesktopInbounds(config: AppConfig) -> [[String: Any]] {
        let desktop = config.settings.desktopNetwork
        let effectivePort = desktop.mixedPort > 0 ? Int(desktop.mixedPort) : 7890
        var mixedInbound: [String: Any] = [
            "type": "mixed",
            "tag": "mixed-in",
            "listen": desktop.allowLAN ? "0.0.0.0" : "127.0.0.1",
            "listen_port": effectivePort,
            "set_system_proxy": false,
        ]
        if desktop.allowLAN {
            attachLANDeviceUsers(desktop: desktop, into: &mixedInbound)
        }

        var excludeAddresses: [String] = []
        if desktop.excludeLocalAndContinuityInTUN {
            excludeAddresses = config.settings.mesh.enabled
                ? DesktopNetworkSettings.defaultMacOSTUNExcludeIPv4.filter { $0 != "10.0.0.0/8" }
                : DesktopNetworkSettings.defaultMacOSTUNExcludeIPv4
            if config.settings.dns.enableIPv6 {
                excludeAddresses.append(contentsOf: DesktopNetworkSettings.defaultMacOSTUNExcludeIPv6)
            }
        }
        // tsubasax-helper strips/re-emits tun-in based on active InboundMode while preserving
        // route_exclude_address from this template so Settings toggles stay authoritative.
        var tunAddresses = [TsubasaXConstants.defaultTunIPv4]
        if config.settings.dns.enableIPv6 {
            tunAddresses.append(TsubasaXConstants.defaultTunIPv6)
        }
        let tunTemplate: [String: Any] = [
            "type": "tun",
            "tag": "tun-in",
            "address": tunAddresses,
            "dns_mode": "hijack",
            "auto_route": true,
            "strict_route": desktop.tunStrictRoute,
            "stack": "mixed",
            "mtu": Int(max(576, desktop.tunMTU)),
            "route_exclude_address": excludeAddresses,
        ]
        return [mixedInbound, tunTemplate]
    }

    private static func resolveLocalDNSTag(
        bootstrap: String,
        directProtocol: DirectDNSProtocol,
        servers: inout [[String: Any]]
    ) -> String {
        if bootstrap.isEmpty {
            return TsubasaXConstants.dnsBootstrap
        }
        if directProtocol == .local {
            return TsubasaXConstants.dnsDirect
        }
        // Ensure LAN/mDNS domains still resolve via the OS/local resolver when bootstrap is an explicit IP.
        servers.append(["type": "local", "tag": TsubasaXConstants.dnsLocal])
        return TsubasaXConstants.dnsLocal
    }

    private static func buildDNSRules(
        config: AppConfig,
        ruleSetTags: Set<String>,
        fakeIPEnabled: Bool,
        localDNSTag: String
    ) -> [[String: Any]] {
        let queryTypes = config.settings.dns.enableIPv6 ? ["A", "AAAA"] : ["A"]
        var rules: [[String: Any]] = []
        if localDNSTag != TsubasaXConstants.dnsDirect {
            rules.append([
                "clash_mode": "Direct",
                "domain_suffix": TsubasaXConstants.localDomainSuffixes,
                "server": localDNSTag,
            ])
        }
        rules.append(["clash_mode": "Direct", "server": TsubasaXConstants.dnsDirect])
        // Keep localhost and LAN/mDNS domains local even in Global mode so they never hit remote DNS or FakeIP.
        rules.append([
            "clash_mode": "Global",
            "domain_suffix": TsubasaXConstants.localDomainSuffixes,
            "server": localDNSTag,
        ])
        if fakeIPEnabled {
            rules.append([
                "clash_mode": "Global",
                "query_type": queryTypes,
                "server": TsubasaXConstants.dnsFakeIP,
                "rewrite_ttl": TsubasaXConstants.defaultFakeIPTTL,
            ])
        }
        rules.append(["clash_mode": "Global", "server": TsubasaXConstants.dnsRemote])

        for rule in config.userRules where rule.enabled && rule.kind.isDomainRule {
            let pattern = rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pattern.isEmpty else { continue }
            var matcher = buildRuleMatcher(kind: rule.kind, pattern: pattern)
            if rule.reject {
                matcher["action"] = "reject"
                rules.append(matcher)
            } else if rule.outbound == TsubasaXConstants.outboundDirect || rule.outbound == TsubasaXConstants
                .groupDirectCN
            {
                matcher["server"] = TsubasaXConstants.dnsDirect
                rules.append(matcher)
            } else if fakeIPEnabled {
                var fakeMatcher = matcher
                fakeMatcher["query_type"] = queryTypes
                fakeMatcher["server"] = TsubasaXConstants.dnsFakeIP
                fakeMatcher["rewrite_ttl"] = TsubasaXConstants.defaultFakeIPTTL
                matcher["server"] = TsubasaXConstants.dnsRemote
                rules.append(fakeMatcher)
                rules.append(matcher)
            } else {
                matcher["server"] = TsubasaXConstants.dnsRemote
                rules.append(matcher)
            }
        }

        // Resolve LAN/mDNS domains via OS/local DNS so they never receive FakeIPs or leak to public resolvers.
        rules.append(["domain_suffix": TsubasaXConstants.localDomainSuffixes, "server": localDNSTag])

        if ruleSetTags.contains(TsubasaXConstants.rulesetGeositeCN) {
            rules.append(["rule_set": [TsubasaXConstants.rulesetGeositeCN], "server": TsubasaXConstants.dnsDirect])
        }
        if fakeIPEnabled {
            rules.append([
                "query_type": queryTypes,
                "server": TsubasaXConstants.dnsFakeIP,
                "rewrite_ttl": TsubasaXConstants.defaultFakeIPTTL,
            ])
        }
        return rules
    }

    private static func buildDirectDNSServer(dns: DNSSettings) -> [String: Any] {
        let host = dns.directServer.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveHost = host.isEmpty ? "223.5.5.5" : host
        var obj: [String: Any] = ["tag": TsubasaXConstants.dnsDirect]
        switch dns.directProtocol {
        case .local:
            obj["type"] = "local"
        case .udp:
            obj["type"] = "udp"
            obj["server"] = effectiveHost
            attachDomainResolverIfNeeded(&obj, host: effectiveHost)
        case .dot:
            obj["type"] = "tls"
            obj["server"] = effectiveHost
            attachDomainResolverIfNeeded(&obj, host: effectiveHost)
        case .doh:
            obj["type"] = "https"
            obj["server"] = effectiveHost
            obj["path"] = "/dns-query"
            attachDomainResolverIfNeeded(&obj, host: effectiveHost)
        }
        return obj
    }

    private static func buildRemoteDNSServer(dns: DNSSettings) -> [String: Any] {
        let defaultHost = dns.remoteProtocol == .doq ? "dns.adguard-dns.com" : "1.1.1.1"
        let host = dns.remoteServer.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveHost = host.isEmpty ? defaultHost : host
        var obj: [String: Any] = [
            "tag": TsubasaXConstants.dnsRemote,
            "server": effectiveHost,
            "detour": TsubasaXConstants.groupDefault,
        ]
        switch dns.remoteProtocol {
        case .doh:
            obj["type"] = "https"
            obj["path"] = "/dns-query"
        case .dot:
            obj["type"] = "tls"
        case .doq:
            obj["type"] = "quic"
        }
        attachDomainResolverIfNeeded(&obj, host: effectiveHost)
        return obj
    }

    private static func attachDomainResolverIfNeeded(_ obj: inout [String: Any], host: String) {
        if !IPv4CIDR.isIPv4Literal(host), !IPv4CIDR.isIPv6Literal(host) {
            obj["domain_resolver"] = TsubasaXConstants.dnsBootstrap
        }
    }

    private static func buildRuleMatcher(kind: RuleMatcherKind, pattern: String) -> [String: Any] {
        [matcherKey(for: kind): [pattern]]
    }

    private static func matcherKey(for kind: RuleMatcherKind) -> String {
        switch kind {
        case .domain:
            return "domain"
        case .domainSuffix:
            return "domain_suffix"
        case .domainKeyword:
            return "domain_keyword"
        case .domainRegex:
            return "domain_regex"
        case .ipCIDR:
            return "ip_cidr"
        case .processName:
            return "process_name"
        }
    }
}
