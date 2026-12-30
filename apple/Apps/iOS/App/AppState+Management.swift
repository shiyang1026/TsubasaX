import Foundation
import TsubasaXCoreBridge
import TsubasaXShared

struct SubscriptionUpdateDraft {
    let name: String
    let urlString: String
    let cadence: SubscriptionCadence
    let enabled: Bool
}

struct PendingExternalImport: Identifiable {
    enum Kind {
        case nodeURI(rawURI: String, summary: String)
        case subscription(url: String, name: String, summary: String)
    }

    let id = UUID()
    let kind: Kind

    var title: String {
        switch kind {
        case .nodeURI:
            return "确认导入外部节点"
        case .subscription:
            return "确认导入外部订阅"
        }
    }

    var message: String {
        switch kind {
        case let .nodeURI(_, summary):
            return "是否导入节点 \(summary)？"
        case let .subscription(_, _, summary):
            return "是否添加并拉取远端订阅 \(summary)？"
        }
    }
}

extension AppState {
    func addNode(
        from parsed: ParsedTsubasaURI,
        subscriptionID: UUID?,
        protocolOptions: TsubasaProtocolOptions? = nil
    ) async throws {
        let hadActiveNodes = config.hasActiveNodes
        let derived = try await deriveNodesOffMainActor([parsed], subscriptionID: subscriptionID)
        guard var first = derived.first else { return }
        if let normalizedOptions = protocolOptions?.normalized() {
            var updatedNode = first.node
            updatedNode.protocolOptions = normalizedOptions
            first = DerivedNodePair(node: updatedNode, password: first.password, viaPassword: first.viaPassword)
        }
        storeDerivedSecrets([first])
        config.nodes.append(first.node)
        config.deduplicateNodeNames()
        config.settings.onboardingCompleted = true
        syncSelectedDefaultMember()
        saveConfig(requiresReconnect: true)
        if !hadActiveNodes, config.hasActiveNodes, !hasConfiguredVPNProfile {
            pendingVPNAuthorizationPrompt = true
        }
    }

    @discardableResult
    func importURIsOrPayload(_ raw: String) async throws -> Int {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TsubasaURIError.emptyInput }

        let hadActiveNodes = config.hasActiveNodes
        let parsedList = try parseURIsOrPayload(trimmed)

        let derived = try await deriveNodesOffMainActor(parsedList, subscriptionID: nil)
        storeDerivedSecrets(derived)
        config.nodes.append(contentsOf: derived.map(\.node))
        config.deduplicateNodeNames()
        config.settings.onboardingCompleted = true
        syncSelectedDefaultMember()
        saveConfig(requiresReconnect: true)
        if !hadActiveNodes, config.hasActiveNodes, !hasConfiguredVPNProfile {
            pendingVPNAuthorizationPrompt = true
        }
        recordAppLog(
            level: "info",
            event: "nodes_imported",
            message: "已批量导入节点",
            context: ["count": "\(derived.count)"]
        )
        return derived.count
    }

    @discardableResult
    func importSmartPayload(_ raw: String) async throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TsubasaURIError.emptyInput }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("tsubasax://"), let url = URL(string: trimmed) {
            guard let parsed = extractTsubasaXSubscription(from: url) else {
                throw NSError(
                    domain: "io.github.shiyang1026.tsubasax",
                    code: 3003,
                    userInfo: [NSLocalizedDescriptionKey: "链接中缺少有效的订阅地址"]
                )
            }
            try await addSubscription(name: parsed.name, urlString: parsed.url, cadence: .daily)
            return "已导入订阅链接"
        }
        if lower.hasPrefix("https://") || lower.hasPrefix("http://"), !trimmed.contains("\n") {
            try await addSubscription(name: "", urlString: trimmed, cadence: .daily)
            return "已导入订阅链接"
        }
        let count = try await importURIsOrPayload(trimmed)
        return "已导入 \(count) 个节点"
    }

    func updateManualNode(id: UUID, draft: ManualNodeDraft) async throws {
        guard let idx = config.nodes.firstIndex(where: { $0.id == id }) else { return }
        let trimmedPass = draft.password.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedVia = draft.via.trimmingCharacters(in: .whitespacesAndNewlines)
        let existingPass = keychain.getSecret(account: TsubasaXKeychainStore.nodePasswordAccount(nodeID: id)) ?? ""
        let existingVia = keychain.getSecret(account: TsubasaXKeychainStore.nodeViaPasswordAccount(nodeID: id)) ?? ""
        let validationDraft = try makeManualNodeValidationDraft(
            draft: draft,
            existingNode: config.nodes[idx],
            effectivePass: trimmedPass.isEmpty ? existingPass : trimmedPass,
            trimmedVia: trimmedVia
        )
        let validated = try CoreSSOTBridge.validateNode(validationDraft, runtime: coreRuntime)

        let normalizedTransport = draft.transport.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let derivedPSK = try await deriveUpdatedPSK(
            transport: normalizedTransport,
            currentPSK: config.nodes[idx].derivedPSK,
            newPassword: trimmedPass,
            existingPassword: existingPass
        )
        let derivedViaPSK = try await deriveUpdatedViaPSK(
            transport: normalizedTransport,
            currentViaPSK: config.nodes[idx].derivedViaPSK,
            newVia: trimmedVia,
            existingVia: existingVia,
            clearVia: draft.clearVia
        )

        guard let curIdx = config.nodes.firstIndex(where: { $0.id == id }) else { return }
        var didMutateSecrets = false
        if !trimmedPass.isEmpty, trimmedPass != existingPass {
            try? keychain.setSecret(trimmedPass, account: TsubasaXKeychainStore.nodePasswordAccount(nodeID: id))
            didMutateSecrets = true
        }
        if draft.clearVia {
            keychain.deleteSecret(account: TsubasaXKeychainStore.nodeViaPasswordAccount(nodeID: id))
            didMutateSecrets = true
        } else if !trimmedVia.isEmpty, trimmedVia != existingVia {
            try? keychain.setSecret(trimmedVia, account: TsubasaXKeychainStore.nodeViaPasswordAccount(nodeID: id))
            didMutateSecrets = true
        }
        if didMutateSecrets {
            bumpNodeSecretsRevision()
        }

        let oldName = config.nodes[curIdx].name
        config.nodes[curIdx].name = validated.name
        config.nodes[curIdx].server = validated.server
        config.nodes[curIdx].derivedPSK = derivedPSK
        config.nodes[curIdx].derivedViaPSK = derivedViaPSK
        config.nodes[curIdx].transport = draft.transport
        config.nodes[curIdx].obfs = draft.obfs
        config.nodes[curIdx].obfsPrefix = validated.obfsPrefix
        config.nodes[curIdx].sni = validated.sni
        config.nodes[curIdx].pin = validated.pin
        config.nodes[curIdx].look = validated.look
        config.nodes[curIdx].hello = validated.hello
        config.nodes[curIdx].also = validated.also
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        config.nodes[curIdx].protocolOptions = draft.protocolOptions?.normalized()
        config.deduplicateNodeNames()
        let resolvedName = config.nodes[curIdx].name
        if oldName != resolvedName {
            renameOutboundReferences(from: oldName, to: resolvedName)
        }
        syncSelectedDefaultMember()
        saveConfig(requiresReconnect: true)
    }

    private func makeManualNodeValidationDraft(
        draft: ManualNodeDraft,
        existingNode: TsubasaNode,
        effectivePass: String,
        trimmedVia: String
    ) throws -> ParsedTsubasaURI {
        let normalizedServer = try TsubasaURIParser.normalizeHostPortStrict(draft.server)
        let normalizedPin = try TsubasaURIParser.normalizeTLSPin(draft.pin)
        let trimmedName = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedLook = draft.look.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmedHello = trimmedLook.isEmpty
            ? ""
            : draft.hello.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmedPrefix = draft.obfs
            ? draft.obfsPrefix.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            : ""
        let hasExistingVia = !draft.clearVia && trimmedVia.isEmpty && !existingNode.derivedViaPSK.isEmpty
        return ParsedTsubasaURI(
            name: trimmedName.isEmpty ? normalizedServer : trimmedName,
            server: normalizedServer,
            password: effectivePass.isEmpty ? "placeholder" : effectivePass,
            transport: draft.transport,
            obfs: draft.obfs,
            obfsPrefix: trimmedPrefix,
            sni: draft.sni.trimmingCharacters(in: .whitespacesAndNewlines),
            pin: normalizedPin,
            look: trimmedLook,
            hello: trimmedHello,
            ip: existingNode.ip,
            via: hasExistingVia ? "placeholder" : trimmedVia,
            also: draft.also.joined(separator: ",")
        )
    }

    func toggleNodeEnabled(id: UUID) {
        guard let idx = config.nodes.firstIndex(where: { $0.id == id }) else { return }
        setNodeEnabled(id: id, enabled: !config.nodes[idx].enabled)
    }

    func setNodeEnabled(id: UUID, enabled: Bool) {
        guard let idx = config.nodes.firstIndex(where: { $0.id == id }),
              config.nodes[idx].enabled != enabled
        else {
            return
        }
        config.nodes[idx].enabled = enabled
        config.disableOrphanedUserRules()
        syncSelectedDefaultMember()
        saveConfig(requiresReconnect: true)
    }

    func exportNodeURI(id: UUID) -> String? {
        guard let node = config.nodes.first(where: { $0.id == id }),
              let password = keychain.getSecret(account: TsubasaXKeychainStore.nodePasswordAccount(nodeID: id)),
              !password.isEmpty
        else {
            return nil
        }
        let via = keychain.getSecret(account: TsubasaXKeychainStore.nodeViaPasswordAccount(nodeID: id)) ?? ""
        let item = ParsedTsubasaURI(
            name: node.name,
            server: node.server,
            password: password,
            transport: node.transport,
            obfs: node.obfs,
            obfsPrefix: node.obfsPrefix,
            sni: node.sni,
            pin: node.pin,
            look: node.look,
            hello: node.hello,
            ip: node.ip,
            via: via,
            also: node.also.joined(separator: ",")
        )
        return (try? CoreSSOTBridge.formatURI(item, runtime: coreRuntime)) ?? TsubasaURIParser.formatURI(item)
    }

    func updateSubscription(
        id: UUID,
        draft: SubscriptionUpdateDraft,
        forceRefresh: Bool = false
    ) async throws {
        guard let idx = config.subscriptions.firstIndex(where: { $0.id == id }) else { return }
        let trimmedURL = draft.urlString.trimmingCharacters(in: .whitespacesAndNewlines)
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
        if config.subscriptions.contains(where: { $0.id != id && $0.url == trimmedURL }) {
            throw NSError(
                domain: "io.github.shiyang1026.tsubasax",
                code: 3002,
                userInfo: [NSLocalizedDescriptionKey: "已存在相同地址的远端订阅"]
            )
        }
        let previous = config.subscriptions[idx]
        let urlChanged = previous.url != trimmedURL
        let trimmedName = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        config.subscriptions[idx].name = trimmedName.isEmpty ? host : trimmedName
        config.subscriptions[idx].url = trimmedURL
        config.subscriptions[idx].cadence = draft.cadence
        config.subscriptions[idx].enabled = draft.enabled
        if urlChanged {
            config.subscriptions[idx].etag = nil
        }

        if forceRefresh || (urlChanged && draft.enabled) {
            do {
                try await refreshSubscription(id: id)
            } catch {
                if let curIdx = config.subscriptions.firstIndex(where: { $0.id == id }) {
                    config.subscriptions[curIdx] = previous
                    saveConfig()
                }
                throw error
            }
        } else {
            saveConfig()
        }
    }

    func addCustomGroup(_ group: CustomGroupConfig) {
        config.customGroups.append(group)
        saveConfig(requiresReconnect: true)
    }

    func updateCustomGroup(_ group: CustomGroupConfig) {
        guard let idx = config.customGroups.firstIndex(where: { $0.id == group.id }) else { return }
        let oldTag = config.customGroups[idx].tag
        config.customGroups[idx] = group
        if oldTag != group.tag {
            renameOutboundReferences(from: oldTag, to: group.tag)
        }
        config.disableOrphanedUserRules()
        syncSelectedDefaultMember()
        saveConfig(requiresReconnect: true)
    }

    func deleteCustomGroup(id: UUID) {
        config.customGroups.removeAll { $0.id == id }
        config.disableOrphanedUserRules()
        syncSelectedDefaultMember()
        saveConfig(requiresReconnect: true)
    }

    func requestExternalImport(from url: URL) {
        let scheme = (url.scheme ?? "").lowercased()
        if scheme == "tsubasa" {
            do {
                let parsed = try CoreSSOTBridge.parseURI(url.absoluteString, runtime: coreRuntime)
                pendingExternalImport = PendingExternalImport(
                    kind: .nodeURI(rawURI: url.absoluteString, summary: "\(parsed.name)（\(parsed.server)）")
                )
            } catch {
                lastErrorMessage = "外部链接格式无效：\(TsubasaXLogging.redactText(error.localizedDescription))"
            }
            return
        }

        if scheme == "tsubasax" {
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            if let subURL = components?.queryItems?.first(where: { $0.name == "url" })?.value,
               !subURL.isEmpty,
               let parsedURL = URL(string: subURL),
               let subScheme = parsedURL.scheme?.lowercased(),
               subScheme == "https" || subScheme == "http",
               let host = parsedURL.host,
               !host.isEmpty
            {
                let subName = components?.queryItems?.first(where: { $0.name == "name" })?.value ?? ""
                let summary = subName.isEmpty ? host : subName
                pendingExternalImport = PendingExternalImport(
                    kind: .subscription(url: subURL, name: subName, summary: summary)
                )
            } else {
                lastErrorMessage = "外部订阅链接缺少有效的 http/https 地址"
            }
        }
    }

    func confirmExternalImport(_ pending: PendingExternalImport) async {
        if pendingExternalImport?.id == pending.id {
            pendingExternalImport = nil
        }
        switch pending.kind {
        case let .nodeURI(rawURI, _):
            do {
                let count = try await importURIsOrPayload(rawURI)
                selectedTab = .nodes
                showToast("已导入 \(count) 个节点", style: .success)
                presentPendingVPNAuthorizationIfNeeded()
            } catch {
                lastErrorMessage = "外部链接导入失败：\(TsubasaXLogging.redactText(error.localizedDescription))"
            }
        case let .subscription(url, name, _):
            do {
                try await addSubscription(name: name, urlString: url, cadence: .daily)
                selectedTab = .nodes
                showToast("已导入订阅链接", style: .success)
                presentPendingVPNAuthorizationIfNeeded()
            } catch {
                lastErrorMessage = "外部订阅导入失败：\(TsubasaXLogging.redactText(error.localizedDescription))"
            }
        }
    }

    func importScannedPayload(_ raw: String) async {
        do {
            let summary = try await importSmartPayload(raw)
            showToast(summary, style: .success)
        } catch {
            lastErrorMessage = "导入失败：\(TsubasaXLogging.redactText(error.localizedDescription))"
        }
    }

    func extractTsubasaXSubscription(from url: URL) -> (url: String, name: String)? {
        guard (url.scheme ?? "").lowercased() == "tsubasax" else { return nil }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        guard let subURL = components?.queryItems?.first(where: { $0.name == "url" })?.value,
              !subURL.isEmpty
        else {
            return nil
        }
        let subName = components?.queryItems?.first(where: { $0.name == "name" })?.value ?? ""
        return (subURL, subName)
    }

    private func renameOutboundReferences(from oldTag: String, to newTag: String) {
        for (groupTag, selected) in config.selectedMembers where selected == oldTag {
            config.selectedMembers[groupTag] = newTag
        }
        for idx in config.customGroups.indices {
            config.customGroups[idx].outbounds = config.customGroups[idx].outbounds.map {
                $0 == oldTag ? newTag : $0
            }
            if config.customGroups[idx].defaultMember == oldTag {
                config.customGroups[idx].defaultMember = newTag
            }
        }
        for idx in config.userRules.indices where config.userRules[idx].outbound == oldTag {
            config.userRules[idx].outbound = newTag
        }
    }

    private func parseURIsOrPayload(_ trimmed: String) throws -> [ParsedTsubasaURI] {
        let isBatch = trimmed.contains("\n")
            || trimmed.contains("\r")
            || !trimmed.lowercased().hasPrefix("tsubasa://")
        if isBatch {
            return try CoreSSOTBridge.parseSubscription(Data(trimmed.utf8), runtime: coreRuntime)
        }
        let single = try CoreSSOTBridge.parseURI(trimmed, runtime: coreRuntime)
        return [single]
    }

    private func deriveUpdatedPSK(
        transport: String,
        currentPSK: String,
        newPassword: String,
        existingPassword: String
    ) async throws -> String {
        if transport == "tcp" {
            return ""
        }
        if !newPassword.isEmpty, newPassword != existingPassword {
            let runtime = coreRuntime
            return try await Task.detached(priority: .userInitiated) {
                try runtime.deriveTsubasaPSK(password: newPassword)
            }.value
        }
        if !currentPSK.isEmpty {
            return currentPSK
        }
        if !existingPassword.isEmpty {
            let runtime = coreRuntime
            return try await Task.detached(priority: .userInitiated) {
                try runtime.deriveTsubasaPSK(password: existingPassword)
            }.value
        }
        throw TsubasaURIError.missingPassword
    }

    private func deriveUpdatedViaPSK(
        transport: String,
        currentViaPSK: String,
        newVia: String,
        existingVia: String,
        clearVia: Bool
    ) async throws -> String {
        if clearVia || transport == "tcp" {
            return ""
        }
        if newVia.isEmpty {
            return currentViaPSK
        }
        if newVia != existingVia || currentViaPSK.isEmpty {
            let runtime = coreRuntime
            return try await Task.detached(priority: .userInitiated) {
                try runtime.deriveTsubasaPSK(password: newVia)
            }.value
        }
        return currentViaPSK
    }
}
