import Foundation
import TsubasaXCoreBridge
import TsubasaXShared

struct ManualNodeDraft {
    let name: String
    let server: String
    let password: String
    let transport: String
    let obfs: Bool
    let obfsPrefix: String
    let sni: String
    let pin: String
    let look: String
    var hello = ""
    let via: String
    var also: [String] = []
    var protocolOptions: TsubasaProtocolOptions?
    var clearVia = false
}

extension AppState {
    func prepareRuntimeFilesForTunnel() async throws {
        await ensureBaselineRulesetsAsync()
        try await ensureAllActiveNodesHaveDerivedPSK()

        var nodeSecrets: [UUID: NodeSecretCredentials] = [:]
        for node in config.activeNodes {
            let pass = keychain.getSecret(account: TsubasaXKeychainStore.nodePasswordAccount(nodeID: node.id)) ?? ""
            let via = keychain.getSecret(account: TsubasaXKeychainStore.nodeViaPasswordAccount(nodeID: node.id)) ?? ""
            if !pass.isEmpty || !via.isEmpty {
                nodeSecrets[node.id] = NodeSecretCredentials(password: pass, viaPassword: via)
            }
        }

        paths.ensureMeshStateDirectory()

        // Use relative "cache.db" so sing-box resolves it inside the extension's private working directory
        // instead of the main app's sandbox container (which the extension cannot access).
        let renderOptions = ProfileRenderOptions(
            isIOS: true,
            cacheFilePath: "cache.db",
            rulesetDirectory: paths.sharedRulesetsDirectory.path,
            meshStateDirectory: paths.sharedMeshStateDirectory.path,
            nodeSecrets: nodeSecrets
        )
        let rendered = try CoreSSOTBridge.generateProfile(
            config: config,
            options: renderOptions,
            runtime: coreRuntime
        )

        let runtime = coreRuntime
        let jsonToCheck = rendered.json
        try await Task.detached(priority: .userInitiated) {
            try runtime.checkConfig(jsonToCheck)
        }.value

        let net = config.settings.mobileNetwork
        let meta = SharedRuntimeMetadata(
            outboundMode: config.settings.outboundMode,
            enableIPv6: config.settings.dns.enableIPv6,
            conservativeMTU: net.conservativeMTU,
            includeAllNetworks: net.includeAllNetworks,
            excludeLocalNetworks: net.excludeLocalNetworks,
            excludeAPNs: net.excludeAPNs,
            excludeCellularServices: net.excludeCellularServices,
            serverHosts: rendered.serverHosts,
            tunIPv4: net.tunIPv4Address,
            tunIPv6: net.tunIPv6Address
        )

        guard let profileData = rendered.json.data(using: .utf8) else {
            throw ProfileGeneratorError.serializationFailed
        }
        try AtomicFileStore.writeAtomic(profileData, to: paths.sharedRuntimeProfileURL)
        try AtomicFileStore.encodeAndWriteAtomic(meta, to: paths.sharedRuntimeMetaURL)
    }

    func addManualNode(_ draft: ManualNodeDraft) async throws {
        let normalizedServer = try TsubasaURIParser.normalizeHostPortStrict(draft.server)
        let normalizedPin = try TsubasaURIParser.normalizeTLSPin(draft.pin)
        let trimmedPass = draft.password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPass.isEmpty else { throw TsubasaURIError.missingPassword }
        let trimmedName = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmedName.isEmpty ? normalizedServer : trimmedName

        let normalizedPrefix = draft.obfsPrefix.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedLook = draft.look.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedHello = normalizedLook.isEmpty
            ? ""
            : draft.hello.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let parsed = ParsedTsubasaURI(
            name: finalName,
            server: normalizedServer,
            password: trimmedPass,
            transport: draft.transport,
            obfs: draft.obfs,
            obfsPrefix: draft.obfs ? normalizedPrefix : "",
            sni: draft.sni.trimmingCharacters(in: .whitespacesAndNewlines),
            pin: normalizedPin,
            look: normalizedLook,
            hello: normalizedHello,
            via: draft.via.trimmingCharacters(in: .whitespacesAndNewlines),
            also: draft.also.joined(separator: ",")
        )
        let validated = try CoreSSOTBridge.validateNode(parsed, runtime: coreRuntime)
        try await addNode(from: validated, subscriptionID: nil, protocolOptions: draft.protocolOptions)
    }

    func addSubscription(name: String, urlString: String, cadence: SubscriptionCadence) async throws {
        let trimmedURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host,
              !host.isEmpty
        else {
            throw NSError(
                domain: "io.github.shiyang1026.tsubasax",
                code: 3001,
                userInfo: [NSLocalizedDescriptionKey: "请输入有效的 http/https 订阅地址"]
            )
        }
        if let existing = config.subscriptions.first(where: { $0.url == trimmedURL }) {
            try await refreshSubscription(id: existing.id)
            return
        }

        // Fetch, parse, and derive before persisting so failed imports never leave dead duplicate entries.
        let fetched = try await fetchSubscriptionData(url: url, etag: nil)
        guard let data = fetched.data else {
            throw TsubasaURIError.emptyInput
        }
        let parsedNodes = try CoreSSOTBridge.parseSubscription(data, runtime: coreRuntime)
        let subName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (url.host ?? "远端订阅")
            : name.trimmingCharacters(in: .whitespacesAndNewlines)
        var source = SubscriptionSource(name: subName, url: trimmedURL, cadence: cadence)
        let derivedNodes = try await deriveNodesOffMainActor(parsedNodes, subscriptionID: source.id)

        if let existing = config.subscriptions.first(where: { $0.url == trimmedURL }) {
            try await refreshSubscription(id: existing.id)
            return
        }
        let hadActiveNodes = config.hasActiveNodes
        storeDerivedSecrets(derivedNodes)
        source.etag = fetched.etag
        source.lastUpdatedAt = Date()
        source.nodeCount = derivedNodes.count
        source.userInfo = fetched.subscriptionUserInfoHeader.flatMap(SubscriptionUserInfo.parse)
        config.subscriptions.append(source)
        config.replaceSubscriptionNodes(subscriptionID: source.id, imported: derivedNodes.map(\.node))
        config.disableOrphanedUserRules()
        config.settings.onboardingCompleted = true
        syncSelectedDefaultMember()
        saveConfig(requiresReconnect: true)
        if !hadActiveNodes, config.hasActiveNodes, !hasConfiguredVPNProfile {
            pendingVPNAuthorizationPrompt = true
        }
        recordAppLog(
            level: "info",
            event: "subscription_added",
            message: "已导入订阅链接",
            context: ["nodes": "\(derivedNodes.count)"]
        )
    }

    @discardableResult
    func refreshAllSubscriptions() async -> Bool {
        guard !isUpdatingSubscriptions else { return false }
        isUpdatingSubscriptions = true
        defer { isUpdatingSubscriptions = false }
        let targets = config.subscriptions.filter(\.enabled)
        guard !targets.isEmpty else { return true }
        var allSucceeded = true
        for sub in targets {
            do {
                try await refreshSubscription(id: sub.id)
            } catch {
                allSucceeded = false
            }
        }
        return allSucceeded
    }

    func refreshSubscription(id: UUID) async throws {
        guard !refreshingSubscriptionIDs.contains(id),
              let idx = config.subscriptions.firstIndex(where: { $0.id == id })
        else {
            return
        }
        let source = config.subscriptions[idx]
        guard let url = URL(string: source.url) else { return }
        refreshingSubscriptionIDs.insert(id)
        defer { refreshingSubscriptionIDs.remove(id) }

        do {
            let fetched = try await fetchSubscriptionData(url: url, etag: source.etag)
            let parsedUserInfo = fetched.subscriptionUserInfoHeader.flatMap(SubscriptionUserInfo.parse)
            guard let data = fetched.data else {
                if let curIdx = config.subscriptions.firstIndex(where: { $0.id == id }) {
                    config.subscriptions[curIdx].lastUpdatedAt = Date()
                    config.subscriptions[curIdx].lastError = nil
                    if let parsedUserInfo {
                        config.subscriptions[curIdx].userInfo = parsedUserInfo
                    }
                    saveConfig()
                }
                return
            }
            let parsedNodes = try CoreSSOTBridge.parseSubscription(data, runtime: coreRuntime)
            let derivedNodes = try await deriveNodesOffMainActor(parsedNodes, subscriptionID: source.id)

            guard let curIdx = config.subscriptions.firstIndex(where: { $0.id == id }) else { return }
            let staleNodeIDs = config.nodes.filter { $0.subscriptionID == source.id }.map(\.id)
            storeDerivedSecrets(derivedNodes)

            config.replaceSubscriptionNodes(
                subscriptionID: source.id,
                imported: derivedNodes.map(\.node)
            )
            config.disableOrphanedUserRules()
            config.subscriptions[curIdx].etag = fetched.etag
            config.subscriptions[curIdx].lastUpdatedAt = Date()
            config.subscriptions[curIdx].lastError = nil
            config.subscriptions[curIdx].userInfo = parsedUserInfo
            config.settings.onboardingCompleted = true
            syncSelectedDefaultMember()
            try configStore.save(config)
            if isTunnelActive {
                hasPendingConfigChanges = true
            }
            for oldID in staleNodeIDs {
                keychain.deleteSecret(account: TsubasaXKeychainStore.nodePasswordAccount(nodeID: oldID))
                keychain.deleteSecret(account: TsubasaXKeychainStore.nodeViaPasswordAccount(nodeID: oldID))
            }
            recordAppLog(
                level: "info",
                event: "subscription_refreshed",
                message: "订阅更新成功",
                context: ["nodes": "\(derivedNodes.count)"]
            )
        } catch {
            if let curIdx = config.subscriptions.firstIndex(where: { $0.id == id }) {
                config.subscriptions[curIdx].lastError = TsubasaXLogging.redactText(error.localizedDescription)
                saveConfig()
            }
            recordAppLog(level: "error", event: "subscription_failed", message: error.localizedDescription)
            throw error
        }
    }

    func deleteNode(id: UUID) {
        config.nodes.removeAll { $0.id == id }
        keychain.deleteSecret(account: TsubasaXKeychainStore.nodePasswordAccount(nodeID: id))
        keychain.deleteSecret(account: TsubasaXKeychainStore.nodeViaPasswordAccount(nodeID: id))
        config.disableOrphanedUserRules()
        syncSelectedDefaultMember()
        saveConfig(requiresReconnect: true)
    }

    func deleteSubscription(id: UUID) {
        for node in config.nodes where node.subscriptionID == id {
            keychain.deleteSecret(account: TsubasaXKeychainStore.nodePasswordAccount(nodeID: node.id))
            keychain.deleteSecret(account: TsubasaXKeychainStore.nodeViaPasswordAccount(nodeID: node.id))
        }
        config.nodes.removeAll { $0.subscriptionID == id }
        config.subscriptions.removeAll { $0.id == id }
        config.disableOrphanedUserRules()
        syncSelectedDefaultMember()
        saveConfig(requiresReconnect: true)
    }

    func testNodeDelay(tag: String) async {
        guard !isTransitioning, !telemetry.testingNodeTags.contains(tag) else { return }
        guard isTunnelActive else {
            await runOfflineDelayProbe(targetTags: [tag])
            return
        }
        telemetry.testingNodeTags.insert(tag)
        defer { telemetry.testingNodeTags.remove(tag) }
        do {
            let reply = try await tunnelClient.sendMessage(
                AppMessageRequest(
                    action: .urlTestOutbound,
                    outbound: tag,
                    testURL: config.settings.urlTestURL,
                    timeoutMS: 5000
                )
            )
            if let delay = reply.delayMS {
                telemetry.nodeDelays[tag] = Int(delay)
            }
        } catch {
            telemetry.nodeDelays[tag] = 0
        }
    }

    func testGroupDelay(groupTag: String) async {
        guard !isTransitioning else { return }
        guard isTunnelActive else {
            let targets = OfflineDelayProbeRunner.resolveTargetNodeTags(groupTag: groupTag, config: config)
            await runOfflineDelayProbe(targetTags: targets)
            return
        }
        let members = telemetry.groups.first(where: { $0.tag == groupTag })?.all ?? []
        for member in members {
            telemetry.testingNodeTags.insert(member)
        }
        defer {
            for member in members {
                telemetry.testingNodeTags.remove(member)
            }
        }
        do {
            let reply = try await tunnelClient.sendMessage(
                AppMessageRequest(
                    action: .urlTestGroup,
                    group: groupTag,
                    testURL: config.settings.urlTestURL,
                    timeoutMS: 6000
                ),
                timeoutSeconds: 50.0
            )
            if let json = reply.payloadJSON,
               let data = json.data(using: .utf8),
               let parsed = try? JSONDecoder().decode([String: UInt16].self, from: data)
            {
                for (tag, ms) in parsed {
                    telemetry.nodeDelays[tag] = Int(ms)
                }
            }
            await refreshGroups()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    func closeConnection(id: String) async {
        guard isTunnelActive else { return }
        _ = try? await tunnelClient.sendMessage(AppMessageRequest(action: .closeConnection, connectionID: id))
        await refreshConnections()
    }

    func closeAllConnections() async {
        guard isTunnelActive else { return }
        _ = try? await tunnelClient.sendMessage(AppMessageRequest(action: .closeAllConnections))
        await refreshConnections()
    }

    func triggerMemoryReclaim() async {
        guard isTunnelActive else { return }
        _ = try? await tunnelClient.sendMessage(AppMessageRequest(action: .reclaimMemory))
        await pollStatusOnce()
    }

    func triggerNetworkReset() async {
        guard isTunnelActive else { return }
        _ = try? await tunnelClient.sendMessage(AppMessageRequest(action: .resetNetwork))
        await pollStatusOnce()
    }

    struct DerivedNodePair {
        let node: TsubasaNode
        let password: String
        let viaPassword: String
    }

    private nonisolated func fetchSubscriptionData(url: URL, etag: String?) async throws -> BoundedDownloadResult {
        do {
            return try await BoundedHTTPDownloader.fetch(
                url: url,
                etag: etag,
                timeout: 15,
                maxBytes: UInt64(TsubasaURIParser.maxSubscriptionBytes)
            )
        } catch BoundedDownloadError.exceedsLimit {
            throw TsubasaURIError.bodyTooLarge
        }
    }

    func storeDerivedSecrets(_ derivedNodes: [DerivedNodePair]) {
        for pair in derivedNodes {
            try? keychain.setSecret(
                pair.password,
                account: TsubasaXKeychainStore.nodePasswordAccount(nodeID: pair.node.id)
            )
            if !pair.viaPassword.isEmpty {
                try? keychain.setSecret(
                    pair.viaPassword,
                    account: TsubasaXKeychainStore.nodeViaPasswordAccount(nodeID: pair.node.id)
                )
            }
        }
    }

    func deriveNodesOffMainActor(
        _ items: [ParsedTsubasaURI],
        subscriptionID: UUID?
    ) async throws -> [DerivedNodePair] {
        let runtime = coreRuntime
        return try await Task.detached(priority: .userInitiated) {
            var cache: [String: String] = [:]
            var result: [DerivedNodePair] = []
            result.reserveCapacity(items.count)
            for item in items {
                let normalizedTransport = item.transport.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let psk: String
                if normalizedTransport == "tcp" {
                    psk = ""
                } else if let hit = cache[item.password] {
                    psk = hit
                } else {
                    psk = try runtime.deriveTsubasaPSK(password: item.password)
                    cache[item.password] = psk
                }
                var viaPSK = ""
                if normalizedTransport != "tcp", !item.via.isEmpty {
                    if let hit = cache[item.via] {
                        viaPSK = hit
                    } else {
                        viaPSK = try runtime.deriveTsubasaPSK(password: item.via)
                        cache[item.via] = viaPSK
                    }
                }
                let node = item.toNode(
                    derivedPSK: psk,
                    derivedViaPSK: viaPSK,
                    subscriptionID: subscriptionID
                )
                result.append(DerivedNodePair(node: node, password: item.password, viaPassword: item.via))
            }
            return result
        }.value
    }

    private struct PendingPSKDerivation {
        let index: Int
        let password: String
        let viaPassword: String
    }

    private struct DerivedPSKResult {
        let index: Int
        let psk: String
        let viaPSK: String
    }

    func ensureAllActiveNodesHaveDerivedPSK() async throws {
        var missing: [PendingPSKDerivation] = []
        for idx in config.nodes.indices where config.nodes[idx].enabled && config.nodes[idx].derivedPSK.isEmpty {
            let transport = config.nodes[idx].transport.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if transport == "tcp" {
                continue
            }
            let nodeID = config.nodes[idx].id
            guard let pw = keychain.getSecret(account: TsubasaXKeychainStore.nodePasswordAccount(nodeID: nodeID)),
                  !pw.isEmpty
            else {
                throw ProfileGeneratorError.missingDerivedPSK(config.nodes[idx].name)
            }
            let via = keychain.getSecret(account: TsubasaXKeychainStore.nodeViaPasswordAccount(nodeID: nodeID)) ?? ""
            missing.append(PendingPSKDerivation(index: idx, password: pw, viaPassword: via))
        }
        guard !missing.isEmpty else { return }

        let runtime = coreRuntime
        let pending = missing
        let derived: [DerivedPSKResult] = try await Task.detached(priority: .userInitiated) {
            var out: [DerivedPSKResult] = []
            for item in pending {
                let psk = try runtime.deriveTsubasaPSK(password: item.password)
                let viaPSK = item.viaPassword.isEmpty
                    ? ""
                    : try runtime.deriveTsubasaPSK(password: item.viaPassword)
                out.append(DerivedPSKResult(index: item.index, psk: psk, viaPSK: viaPSK))
            }
            return out
        }.value

        for item in derived where config.nodes.indices.contains(item.index) {
            config.nodes[item.index].derivedPSK = item.psk
            config.nodes[item.index].derivedViaPSK = item.viaPSK
        }
        saveConfig()
    }
}
