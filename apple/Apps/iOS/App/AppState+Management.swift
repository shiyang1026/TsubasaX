import Foundation
import OroCoreBridge
import OroShared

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
    func addNode(from parsed: ParsedTsubasaURI, subscriptionID: UUID?) async throws {
        let derived = try await deriveNodesOffMainActor([parsed], subscriptionID: subscriptionID)
        guard let first = derived.first else { return }
        storeDerivedSecrets([first])
        config.nodes.append(first.node)
        config.deduplicateNodeNames()
        config.settings.onboardingCompleted = true
        syncSelectedDefaultMember()
        saveConfig(requiresReconnect: true)
    }

    @discardableResult
    func importURIsOrPayload(_ raw: String) async throws -> Int {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TsubasaURIError.emptyInput }

        let parsedList = try parseURIsOrPayload(trimmed)

        let derived = try await deriveNodesOffMainActor(parsedList, subscriptionID: nil)
        storeDerivedSecrets(derived)
        config.nodes.append(contentsOf: derived.map(\.node))
        config.deduplicateNodeNames()
        config.settings.onboardingCompleted = true
        syncSelectedDefaultMember()
        saveConfig(requiresReconnect: true)
        recordAppLog(
            level: "info",
            event: "nodes_imported",
            message: "已批量导入节点",
            context: ["count": "\(derived.count)"]
        )
        return derived.count
    }

    func updateManualNode(id: UUID, draft: ManualNodeDraft) async throws {
        guard let idx = config.nodes.firstIndex(where: { $0.id == id }) else { return }
        let normalizedServer = try TsubasaURIParser.normalizeHostPortStrict(draft.server)
        let normalizedPin = try TsubasaURIParser.normalizeTLSPin(draft.pin)
        let trimmedName = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmedName.isEmpty ? normalizedServer : trimmedName
        let trimmedPass = draft.password.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedVia = draft.via.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedLook = draft.look.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmedSNI = draft.sni.trimmingCharacters(in: .whitespacesAndNewlines)

        let existingPass = keychain.getSecret(account: OroKeychainStore.nodePasswordAccount(nodeID: id)) ?? ""
        let effectivePass = trimmedPass.isEmpty ? existingPass : trimmedPass
        let hasExistingVia = !draft.clearVia && trimmedVia.isEmpty && !config.nodes[idx].derivedViaPSK.isEmpty
        let effectiveVia = hasExistingVia ? "placeholder" : trimmedVia
        let validationDraft = ParsedTsubasaURI(
            name: finalName,
            server: normalizedServer,
            password: effectivePass.isEmpty ? "placeholder" : effectivePass,
            transport: draft.transport,
            obfs: draft.obfs,
            obfsPrefix: draft.obfs ? (draft.obfsPrefix.isEmpty ? "tls" : draft.obfsPrefix) : "",
            sni: trimmedSNI,
            pin: normalizedPin,
            look: trimmedLook,
            via: effectiveVia
        )
        try TsubasaURIParser.validate(validationDraft)

        let existingVia = keychain.getSecret(account: OroKeychainStore.nodeViaPasswordAccount(nodeID: id)) ?? ""
        let derivedPSK = try await deriveUpdatedPSK(
            currentPSK: config.nodes[idx].derivedPSK,
            newPassword: trimmedPass,
            existingPassword: existingPass
        )
        let derivedViaPSK = try await deriveUpdatedViaPSK(
            currentViaPSK: config.nodes[idx].derivedViaPSK,
            newVia: trimmedVia,
            existingVia: existingVia,
            clearVia: draft.clearVia
        )

        guard let curIdx = config.nodes.firstIndex(where: { $0.id == id }) else { return }
        if !trimmedPass.isEmpty, trimmedPass != existingPass {
            try? keychain.setSecret(trimmedPass, account: OroKeychainStore.nodePasswordAccount(nodeID: id))
        }
        if draft.clearVia {
            keychain.deleteSecret(account: OroKeychainStore.nodeViaPasswordAccount(nodeID: id))
        } else if !trimmedVia.isEmpty, trimmedVia != existingVia {
            try? keychain.setSecret(trimmedVia, account: OroKeychainStore.nodeViaPasswordAccount(nodeID: id))
        }

        let oldName = config.nodes[curIdx].name
        config.nodes[curIdx].name = finalName
        config.nodes[curIdx].server = normalizedServer
        config.nodes[curIdx].derivedPSK = derivedPSK
        config.nodes[curIdx].derivedViaPSK = derivedViaPSK
        config.nodes[curIdx].transport = draft.transport
        config.nodes[curIdx].obfs = draft.obfs
        config.nodes[curIdx].obfsPrefix = draft.obfs ? (draft.obfsPrefix.isEmpty ? "tls" : draft.obfsPrefix) : ""
        config.nodes[curIdx].sni = trimmedSNI
        config.nodes[curIdx].pin = normalizedPin
        config.nodes[curIdx].look = trimmedLook
        config.deduplicateNodeNames()
        let resolvedName = config.nodes[curIdx].name
        if oldName != resolvedName {
            renameOutboundReferences(from: oldName, to: resolvedName)
        }
        syncSelectedDefaultMember()
        saveConfig(requiresReconnect: true)
    }

    func toggleNodeEnabled(id: UUID) {
        guard let idx = config.nodes.firstIndex(where: { $0.id == id }) else { return }
        config.nodes[idx].enabled.toggle()
        config.disableOrphanedUserRules()
        syncSelectedDefaultMember()
        saveConfig(requiresReconnect: true)
    }

    func exportNodeURI(id: UUID) -> String? {
        guard let node = config.nodes.first(where: { $0.id == id }),
              let password = keychain.getSecret(account: OroKeychainStore.nodePasswordAccount(nodeID: id)),
              !password.isEmpty
        else {
            return nil
        }
        let via = keychain.getSecret(account: OroKeychainStore.nodeViaPasswordAccount(nodeID: id)) ?? ""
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
            via: via
        )
        return TsubasaURIParser.formatURI(item)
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
              scheme == "https" || scheme == "http"
        else {
            throw NSError(
                domain: "ai.allreal.oroproxy",
                code: 3001,
                userInfo: [NSLocalizedDescriptionKey: "请输入有效的 http/https 订阅地址"]
            )
        }
        if config.subscriptions.contains(where: { $0.id != id && $0.url == trimmedURL }) {
            throw NSError(
                domain: "ai.allreal.oroproxy",
                code: 3002,
                userInfo: [NSLocalizedDescriptionKey: "已存在相同地址的远端订阅"]
            )
        }
        let urlChanged = config.subscriptions[idx].url != trimmedURL
        let trimmedName = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        config.subscriptions[idx].name = trimmedName.isEmpty ? (url.host ?? "远端订阅") : trimmedName
        config.subscriptions[idx].url = trimmedURL
        config.subscriptions[idx].cadence = draft.cadence
        config.subscriptions[idx].enabled = draft.enabled
        if urlChanged {
            config.subscriptions[idx].etag = nil
        }
        saveConfig()
        if forceRefresh || (urlChanged && draft.enabled) {
            try await refreshSubscription(id: id)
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
                let parsed = try TsubasaURIParser.parseURI(url.absoluteString)
                pendingExternalImport = PendingExternalImport(
                    kind: .nodeURI(rawURI: url.absoluteString, summary: "\(parsed.name)（\(parsed.server)）")
                )
            } catch {
                lastErrorMessage = "外部链接格式无效：\(error.localizedDescription)"
            }
            return
        }

        if scheme == "oroproxy" {
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            if let subURL = components?.queryItems?.first(where: { $0.name == "url" })?.value,
               !subURL.isEmpty,
               let parsedURL = URL(string: subURL),
               let subScheme = parsedURL.scheme?.lowercased(),
               subScheme == "https" || subScheme == "http"
            {
                let subName = components?.queryItems?.first(where: { $0.name == "name" })?.value ?? ""
                let summary = subName.isEmpty ? (parsedURL.host ?? OroLogging.redactText(subURL)) : subName
                pendingExternalImport = PendingExternalImport(
                    kind: .subscription(url: subURL, name: subName, summary: summary)
                )
            } else {
                lastErrorMessage = "外部订阅链接缺少有效的 http/https 地址"
            }
        }
    }

    func confirmPendingExternalImport() async {
        guard let pending = pendingExternalImport else { return }
        pendingExternalImport = nil
        switch pending.kind {
        case let .nodeURI(rawURI, _):
            do {
                let count = try await importURIsOrPayload(rawURI)
                selectedTab = .nodes
                bannerMessage = "已导入 \(count) 个节点"
            } catch {
                lastErrorMessage = "外部链接导入失败：\(error.localizedDescription)"
            }
        case let .subscription(url, name, _):
            do {
                try await addSubscription(name: name, urlString: url, cadence: .daily)
                selectedTab = .nodes
                bannerMessage = "已导入远端订阅"
            } catch {
                lastErrorMessage = "外部订阅导入失败：\(error.localizedDescription)"
            }
        }
    }

    func importScannedPayload(_ raw: String) async {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("oroproxy://"), let url = URL(string: trimmed) {
            if let parsed = extractOroProxySubscription(from: url) {
                do {
                    try await addSubscription(name: parsed.name, urlString: parsed.url, cadence: .daily)
                    bannerMessage = "已通过二维码导入远端订阅"
                } catch {
                    lastErrorMessage = "二维码订阅导入失败：\(error.localizedDescription)"
                }
            } else {
                lastErrorMessage = "二维码中的 oroproxy:// 链接缺少有效订阅地址"
            }
            return
        }
        if lower.hasPrefix("https://") || lower.hasPrefix("http://") {
            do {
                try await addSubscription(name: "", urlString: trimmed, cadence: .daily)
                bannerMessage = "已通过二维码导入远端订阅"
            } catch {
                lastErrorMessage = "二维码订阅导入失败：\(error.localizedDescription)"
            }
            return
        }
        do {
            let count = try await importURIsOrPayload(trimmed)
            bannerMessage = "已通过二维码导入 \(count) 个节点"
        } catch {
            lastErrorMessage = "二维码内容无法识别：\(error.localizedDescription)"
        }
    }

    func extractOroProxySubscription(from url: URL) -> (url: String, name: String)? {
        guard (url.scheme ?? "").lowercased() == "oroproxy" else { return nil }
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
            return try TsubasaURIParser.parseSubscription(Data(trimmed.utf8))
        }
        let single = try TsubasaURIParser.parseURI(trimmed)
        return [single]
    }

    private func deriveUpdatedPSK(
        currentPSK: String,
        newPassword: String,
        existingPassword: String
    ) async throws -> String {
        if !newPassword.isEmpty, newPassword != existingPassword {
            let runtime = coreRuntime
            return try await Task.detached(priority: .userInitiated) {
                try runtime.deriveTsubasaPSK(password: newPassword)
            }.value
        }
        guard !currentPSK.isEmpty else {
            throw TsubasaURIError.missingPassword
        }
        return currentPSK
    }

    private func deriveUpdatedViaPSK(
        currentViaPSK: String,
        newVia: String,
        existingVia: String,
        clearVia: Bool
    ) async throws -> String {
        if clearVia {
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
