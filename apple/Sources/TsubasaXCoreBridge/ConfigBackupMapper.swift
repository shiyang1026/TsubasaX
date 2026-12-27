import Foundation
import TsubasaXShared

public struct BackupImportedCredential: Sendable, Equatable {
    public let nodeID: UUID
    public let password: String
    public let viaPassword: String

    public init(nodeID: UUID, password: String, viaPassword: String) {
        self.nodeID = nodeID
        self.password = password
        self.viaPassword = viaPassword
    }
}

public struct BackupApplyOutcome: Sendable, Equatable {
    public let config: AppConfig
    public let credentialsToStore: [BackupImportedCredential]
    public let removedNodeIDs: [UUID]
    public let nodeIDsNeedingPSKDerivation: [UUID]

    public init(
        config: AppConfig,
        credentialsToStore: [BackupImportedCredential],
        removedNodeIDs: [UUID],
        nodeIDsNeedingPSKDerivation: [UUID]
    ) {
        self.config = config
        self.credentialsToStore = credentialsToStore
        self.removedNodeIDs = removedNodeIDs
        self.nodeIDsNeedingPSKDerivation = nodeIDsNeedingPSKDerivation
    }
}

public enum ConfigBackupMapper {
    public static func buildBackup(
        from config: AppConfig,
        nodeSecrets: [UUID: NodeSecretCredentials],
        platform: String,
        appVersion: String,
        exportedAt: Date = Date()
    ) -> CoreSSOTConfigBackup {
        let manualNodes = buildManualNodeInputs(from: config.nodes, nodeSecrets: nodeSecrets)
        let subscriptions = config.subscriptions.map {
            CoreSSOTBackupSubscription(
                name: $0.name,
                url: $0.url,
                cadence: $0.cadence.rawValue,
                enabled: $0.enabled
            )
        }
        let userRules = config.userRules.map { rule in
            CoreSSOTBackupUserRule(
                kind: rule.kind.rawValue,
                pattern: rule.pattern,
                outbound: rule.reject ? nil : rule.outbound,
                reject: rule.reject ? true : nil,
                enabled: rule.enabled,
                note: rule.note.isEmpty ? nil : rule.note
            )
        }
        let customGroups = config.customGroups.map { group in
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
        return CoreSSOTConfigBackup(
            schemaVersion: CoreSSOTConfigBackup.currentSchemaVersion,
            exportedAt: exportedAt.ISO8601Format(),
            sourcePlatform: platform,
            appVersion: appVersion.isEmpty ? nil : appVersion,
            redacted: false,
            manualNodes: manualNodes,
            subscriptions: subscriptions,
            userRules: userRules,
            customGroups: customGroups,
            customRuleSets: config.customRuleSets.map(CoreSSOTCustomRuleSetInput.init(config:)),
            selectedMembers: config.selectedMembers.isEmpty ? nil : config.selectedMembers,
            settings: buildCoreSettings(from: config.settings)
        )
    }

    private static func buildManualNodeInputs(
        from nodes: [TsubasaNode],
        nodeSecrets: [UUID: NodeSecretCredentials]
    ) -> [CoreSSOTAppNodeInput] {
        nodes
            .filter { $0.subscriptionID == nil }
            .map { node in
                let secret = nodeSecrets[node.id]
                let password = secret?.password.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let viaPassword = secret?.viaPassword.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let psk = node.derivedPSK.trimmingCharacters(in: .whitespacesAndNewlines)
                let viaPSK = node.derivedViaPSK.trimmingCharacters(in: .whitespacesAndNewlines)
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
                    also: node.also.isEmpty ? nil : node.also,
                    protocolOptions: node.protocolOptions?.normalized(),
                    enabled: node.enabled
                )
            }
    }

    private static func buildCoreSettings(from appSettings: AppSettings) -> CoreSSOTBackupCoreSettings {
        let dns = appSettings.dns
        let bootstrap = dns.bootstrapServer.trimmingCharacters(in: .whitespacesAndNewlines)
        return CoreSSOTBackupCoreSettings(
            outboundMode: appSettings.outboundMode.clashModeName,
            rulesetCadence: appSettings.rulesetCadence.rawValue,
            urlTestURL: appSettings.urlTestURL,
            logLevel: appSettings.logLevel,
            mixedPort: appSettings.desktopNetwork.mixedPort,
            allowLAN: appSettings.desktopNetwork.allowLAN,
            dns: CoreSSOTDNSInput(
                disableFakeIP: dns.disableFakeIP,
                fakeIPv4Range: dns.fakeIPv4Range,
                fakeIPv6Range: dns.fakeIPv6Range,
                remoteProtocol: dns.remoteProtocol.rawValue,
                remoteServer: dns.remoteServer,
                directProtocol: dns.directProtocol.rawValue,
                directServer: dns.directServer,
                bootstrapServer: bootstrap.isEmpty ? nil : bootstrap,
                enableIPv6: dns.enableIPv6
            ),
            protocolDefaults: appSettings.protocolDefaults?.normalized()
        )
    }

    public static func applyBackup(
        _ backup: CoreSSOTConfigBackup,
        to existing: AppConfig,
        mode: CoreSSOTBackupApplyMode
    ) -> BackupApplyOutcome {
        var next = (mode == .replace) ? AppConfig(settings: existing.settings) : existing
        let removedNodeIDs = (mode == .replace) ? existing.nodes.map(\.id) : []
        var credentials: [BackupImportedCredential] = []
        var needsDerivation: [UUID] = []

        mergeManualNodes(
            backup.manualNodes,
            into: &next,
            credentials: &credentials,
            needsDerivation: &needsDerivation
        )
        mergeSubscriptions(backup.subscriptions, into: &next)
        mergeCustomGroups(backup.customGroups, into: &next)
        mergeUserRules(backup.userRules, into: &next)
        mergeCustomRuleSets(backup.customRuleSets, into: &next)

        if let selected = backup.selectedMembers {
            for (group, member) in selected {
                next.selectedMembers[group] = member
            }
        }
        applyCoreSettings(backup.settings, to: &next.settings, isReplace: mode == .replace)

        next.deduplicateNodeNames()
        next.disableOrphanedUserRules()
        if next.canStartCore || !next.subscriptions.isEmpty {
            next.settings.onboardingCompleted = true
        }
        return BackupApplyOutcome(
            config: next,
            credentialsToStore: credentials,
            removedNodeIDs: removedNodeIDs,
            nodeIDsNeedingPSKDerivation: needsDerivation
        )
    }
}

private extension ConfigBackupMapper {
    static func mergeManualNodes(
        _ incoming: [CoreSSOTAppNodeInput],
        into config: inout AppConfig,
        credentials: inout [BackupImportedCredential],
        needsDerivation: inout [UUID]
    ) {
        for input in incoming {
            let password = input.password?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let viaPassword = input.viaPassword?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let psk = input.psk?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let viaPSK = input.viaPSK?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let transport = (input.transport ?? "udp").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let hasCredential = (transport == "tcp") ? !password.isEmpty : (!psk.isEmpty || !password.isEmpty)
            // Keep credential-less nodes from redacted backups disabled until the user fills in their password.
            let effectiveEnabled = (input.enabled ?? true) && hasCredential

            let node = TsubasaNode(
                name: input.name,
                server: input.server,
                derivedPSK: psk,
                derivedViaPSK: viaPSK,
                transport: transport.isEmpty ? "udp" : transport,
                obfs: input.obfs ?? false,
                obfsPrefix: input.obfsPrefix ?? "",
                sni: input.sni ?? "",
                pin: input.pin ?? "",
                look: input.look ?? "",
                hello: (input.look ?? "").isEmpty ? "" : (input.hello ?? ""),
                ip: input.ip ?? "",
                also: input.also ?? [],
                protocolOptions: input.protocolOptions?.normalized(),
                subscriptionID: nil,
                enabled: effectiveEnabled
            )
            config.nodes.append(node)
            if !password.isEmpty || !viaPassword.isEmpty {
                credentials.append(
                    BackupImportedCredential(nodeID: node.id, password: password, viaPassword: viaPassword)
                )
            }
            if transport != "tcp",
               (!password.isEmpty && psk.isEmpty) || (!viaPassword.isEmpty && viaPSK.isEmpty)
            {
                needsDerivation.append(node.id)
            }
        }
    }

    static func mergeSubscriptions(_ incoming: [CoreSSOTBackupSubscription], into config: inout AppConfig) {
        var existingURLs = Set(config.subscriptions.map(\.url))
        for item in incoming {
            let trimmedURL = item.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedURL.isEmpty, existingURLs.insert(trimmedURL).inserted else { continue }
            let cadence = SubscriptionCadence(rawValue: item.cadence) ?? .daily
            let source = SubscriptionSource(
                name: item.name.isEmpty ? (URL(string: trimmedURL)?.host ?? "导入订阅") : item.name,
                url: trimmedURL,
                cadence: cadence,
                enabled: item.enabled
            )
            config.subscriptions.append(source)
        }
    }

    static func mergeCustomGroups(_ incoming: [CoreSSOTCustomGroupInput], into config: inout AppConfig) {
        var existingTags = Set(config.customGroups.map(\.tag))
        for item in incoming {
            let tag = item.tag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tag.isEmpty, existingTags.insert(tag).inserted else { continue }
            let groupType = CustomGroupType(rawValue: item.type.lowercased()) ?? .selector
            config.customGroups.append(
                CustomGroupConfig(
                    tag: tag,
                    groupType: groupType,
                    outbounds: item.outbounds,
                    defaultMember: item.defaultMember,
                    url: item.url,
                    interval: item.interval,
                    toleranceMS: item.tolerance,
                    strategy: item.strategy,
                    interruptExistConnections: item.interruptExistConnections ?? false
                )
            )
        }
    }

    static func mergeUserRules(_ incoming: [CoreSSOTBackupUserRule], into config: inout AppConfig) {
        for item in incoming {
            let expanded = expandRuleEntries(item)
            let isReject = item.reject ?? false
            let outbound = isReject
                ? TsubasaXConstants.outboundBlock
                : (item.outbound ?? TsubasaXConstants.groupDefault)
            for (kind, pattern) in expanded {
                let alreadyExists = config.userRules.contains {
                    $0.kind == kind && $0.pattern.caseInsensitiveCompare(pattern) == .orderedSame
                }
                guard !alreadyExists else { continue }
                config.userRules.append(
                    UserRule(
                        kind: kind,
                        pattern: pattern,
                        outbound: outbound,
                        reject: isReject,
                        enabled: item.enabled ?? true,
                        note: item.note ?? ""
                    )
                )
            }
        }
    }

    static func expandRuleEntries(_ item: CoreSSOTBackupUserRule) -> [(RuleMatcherKind, String)] {
        if let rawKind = item.kind?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
           let kind = RuleMatcherKind(rawValue: rawKind),
           let pattern = item.pattern?.trimmingCharacters(in: .whitespacesAndNewlines),
           !pattern.isEmpty
        {
            return [(kind, pattern)]
        }
        var pairs: [(RuleMatcherKind, String)] = []
        let mappings: [(RuleMatcherKind, [String]?)] = [
            (.domain, item.domain),
            (.domainSuffix, item.domainSuffix),
            (.domainKeyword, item.domainKeyword),
            (.domainRegex, item.domainRegex),
            (.ipCIDR, item.ipCIDR),
            (.processName, item.processName),
        ]
        for (kind, list) in mappings {
            for raw in list ?? [] {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    pairs.append((kind, trimmed))
                }
            }
        }
        return pairs
    }

    static func mergeCustomRuleSets(_ incoming: [CoreSSOTCustomRuleSetInput], into config: inout AppConfig) {
        var existingTags = Set(config.customRuleSets.map(\.tag))
        for item in incoming {
            let tag = item.tag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard CustomRuleSetConfig.isValidTag(tag), existingTags.insert(tag).inserted else { continue }
            config.customRuleSets.append(item.toCustomRuleSetConfig())
        }
    }

    static func applyCoreSettings(
        _ incoming: CoreSSOTBackupCoreSettings,
        to settings: inout AppSettings,
        isReplace: Bool
    ) {
        if let mode = incoming.outboundMode, !mode.isEmpty {
            settings.outboundMode = OutboundMode.fromClashMode(mode)
        }
        if let cadenceRaw = incoming.rulesetCadence, let cadence = RulesetCadence(rawValue: cadenceRaw) {
            settings.rulesetCadence = cadence
        }
        if let testURL = incoming.urlTestURL?.trimmingCharacters(in: .whitespacesAndNewlines), !testURL.isEmpty {
            settings.urlTestURL = testURL
        }
        if let logLevel = incoming.logLevel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !logLevel.isEmpty
        {
            settings.logLevel = logLevel
        }
        if let port = incoming.mixedPort, port > 0 {
            settings.desktopNetwork.mixedPort = port
        }
        if let allowLAN = incoming.allowLAN {
            settings.desktopNetwork.allowLAN = allowLAN
        }
        if let dns = incoming.dns {
            applyDNSSettings(dns, to: &settings.dns)
        }
        if let protocolDefaults = incoming.protocolDefaults?.normalized() {
            settings.protocolDefaults = protocolDefaults
        } else if isReplace {
            settings.protocolDefaults = nil
        }
    }

    static func applyDNSSettings(_ dns: CoreSSOTDNSInput, to target: inout DNSSettings) {
        if let disableFakeIP = dns.disableFakeIP { target.disableFakeIP = disableFakeIP }
        if let v4 = dns.fakeIPv4Range, !v4.isEmpty { target.fakeIPv4Range = v4 }
        if let v6 = dns.fakeIPv6Range, !v6.isEmpty { target.fakeIPv6Range = v6 }
        if let rp = dns.remoteProtocol, let proto = RemoteDNSProtocol(rawValue: rp.lowercased()) {
            target.remoteProtocol = proto
        }
        if let rs = dns.remoteServer, !rs.isEmpty { target.remoteServer = rs }
        if let dp = dns.directProtocol, let proto = DirectDNSProtocol(rawValue: dp.lowercased()) {
            target.directProtocol = proto
        }
        if let ds = dns.directServer, !ds.isEmpty { target.directServer = ds }
        if let bs = dns.bootstrapServer { target.bootstrapServer = bs }
        if let ipv6 = dns.enableIPv6 { target.enableIPv6 = ipv6 }
    }
}
