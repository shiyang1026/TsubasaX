import AppKit
import Foundation
import TsubasaXCoreBridge
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

struct MacSubscriptionEditDraft: Equatable {
    let name: String
    let urlString: String
    let cadence: SubscriptionCadence
    let enabled: Bool
}

enum MacSubscriptionEditError: LocalizedError {
    case invalidURL
    case duplicateURL
    case notFound

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "请输入有效的 http 或 https 订阅地址"
        case .duplicateURL:
            return "已存在相同地址的订阅源"
        case .notFound:
            return "订阅源不存在"
        }
    }
}

extension MacAppState {
    func formatShareURI(for node: TsubasaNode) -> String? {
        guard let password = secretStore.getSecret(
            account: TsubasaXKeychainStore.nodePasswordAccount(nodeID: node.id)
        ), !password.isEmpty else {
            return nil
        }
        let via = secretStore.getSecret(
            account: TsubasaXKeychainStore.nodeViaPasswordAccount(nodeID: node.id)
        ) ?? ""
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
        return (try? CoreSSOTBridge.formatURI(item, runtime: ssotRuntime)) ?? TsubasaURIParser.formatURI(item)
    }

    func copyNodeShareURI(_ node: TsubasaNode) {
        guard let uri = formatShareURI(for: node) else {
            showToast("未找到该节点的本地密码，无法生成分享链接", style: .warning)
            return
        }
        copyText(uri, toastMessage: "已复制 \(node.name) 分享链接")
    }

    func updateSubscription(
        id: UUID,
        draft: MacSubscriptionEditDraft,
        forceRefresh: Bool = false
    ) async throws {
        guard let idx = config.subscriptions.firstIndex(where: { $0.id == id }) else {
            throw MacSubscriptionEditError.notFound
        }
        let trimmedURL = draft.urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: trimmedURL),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = parsed.host,
              !host.isEmpty
        else {
            throw MacSubscriptionEditError.invalidURL
        }
        if config.subscriptions.contains(where: { $0.id != id && $0.url == trimmedURL }) {
            throw MacSubscriptionEditError.duplicateURL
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
            config.subscriptions[idx].lastError = nil
        }
        persistConfig()
        if forceRefresh || (urlChanged && draft.enabled) {
            await refreshSubscription(id: id)
        } else {
            showToast("订阅设置已保存", style: .success)
        }
        scheduleSubscriptionAutoRefresh()
    }

    func cancelSubscriptionAutoRefresh() {
        subscriptionRefreshTask?.cancel()
        subscriptionRefreshTask = nil
    }

    func scheduleSubscriptionAutoRefresh() {
        cancelSubscriptionAutoRefresh()
        guard !isSystemAsleep, SubscriptionRefreshScheduler.nextDueDate(
            in: config.subscriptions,
            now: Date(),
            lastAttemptByID: subscriptionLastAttemptAt
        ) != nil else {
            return
        }
        subscriptionRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, !isSystemAsleep else { break }
                let now = Date()
                let dueIDs = SubscriptionRefreshScheduler.dueSubscriptionIDs(
                    in: config.subscriptions,
                    now: now,
                    lastAttemptByID: subscriptionLastAttemptAt
                )
                if !dueIDs.isEmpty {
                    await refreshDueSubscriptions(ids: dueIDs)
                }
                guard !Task.isCancelled else { break }
                let after = Date()
                guard let nextDue = SubscriptionRefreshScheduler.nextDueDate(
                    in: config.subscriptions,
                    now: after,
                    lastAttemptByID: subscriptionLastAttemptAt
                ) else {
                    break
                }
                let sleepSeconds = max(30, nextDue.timeIntervalSince(after))
                try? await Task.sleep(for: .seconds(sleepSeconds))
            }
        }
    }

    private func refreshDueSubscriptions(ids: [UUID]) async {
        guard !isRefreshingSubscriptions else { return }
        isRefreshingSubscriptions = true
        defer { isRefreshingSubscriptions = false }

        var updatedCount = 0
        for id in ids {
            guard !Task.isCancelled else { break }
            if await refreshSingleSubscriptionInternal(id: id, silent: true) {
                updatedCount += 1
            }
        }
        persistConfig()
        if updatedCount > 0 {
            recordAppLog(
                level: "info",
                message: "后台定时刷新完成，已更新 \(updatedCount) 个订阅",
                event: "subscription_auto_refresh_updated"
            )
            if isActive {
                await reloadRunningCoreIfNeeded()
            }
        }
    }

    func addCustomGroup(_ group: CustomGroupConfig) async {
        config.customGroups.append(group)
        persistConfig()
        showToast("已创建策略组「\(group.tag)」", style: .success)
        if isActive {
            await reloadRunningCoreIfNeeded()
        }
    }

    func updateCustomGroup(_ group: CustomGroupConfig) async {
        guard let idx = config.customGroups.firstIndex(where: { $0.id == group.id }) else { return }
        let oldTag = config.customGroups[idx].tag
        config.customGroups[idx] = group
        if oldTag != group.tag {
            renameOutboundReferences(from: oldTag, to: group.tag)
        }
        config.disableOrphanedUserRules()
        persistConfig()
        showToast("已更新策略组「\(group.tag)」", style: .success)
        if isActive {
            await reloadRunningCoreIfNeeded()
        }
    }

    func deleteCustomGroup(id: UUID) async {
        guard let removed = config.customGroups.first(where: { $0.id == id }) else { return }
        config.customGroups.removeAll { $0.id == id }
        for idx in config.customGroups.indices {
            config.customGroups[idx].outbounds.removeAll { $0 == removed.tag }
            if config.customGroups[idx].defaultMember == removed.tag {
                config.customGroups[idx].defaultMember = config.customGroups[idx].outbounds.first
            }
        }
        config.selectedMembers.removeValue(forKey: removed.tag)
        config.disableOrphanedUserRules()
        persistConfig()
        showToast("已删除策略组「\(removed.tag)」", style: .info)
        if isActive {
            await reloadRunningCoreIfNeeded()
        }
    }

    private func renameOutboundReferences(from oldTag: String, to newTag: String) {
        for idx in config.userRules.indices where config.userRules[idx].outbound == oldTag {
            config.userRules[idx].outbound = newTag
        }
        for idx in config.customGroups.indices {
            config.customGroups[idx].outbounds = config.customGroups[idx].outbounds.map {
                $0 == oldTag ? newTag : $0
            }
            if config.customGroups[idx].defaultMember == oldTag {
                config.customGroups[idx].defaultMember = newTag
            }
        }
        if let selected = config.selectedMembers.removeValue(forKey: oldTag) {
            config.selectedMembers[newTag] = selected
        }
        for (groupTag, member) in config.selectedMembers where member == oldTag {
            config.selectedMembers[groupTag] = newTag
        }
    }

    func activeMixedProxyPort() -> UInt16? {
        guard isActive else { return nil }
        if let colon = resolvedMixedAddr.lastIndex(of: ":"),
           let port = UInt16(resolvedMixedAddr[resolvedMixedAddr.index(after: colon)...]),
           port > 0
        {
            return port
        }
        let configured = config.settings.desktopNetwork.mixedPort
        return configured > 0 ? configured : 7890
    }

    func probeAllServices() async {
        guard !isProbingServices else { return }
        isProbingServices = true
        for idx in serviceProbeResults.indices {
            serviceProbeResults[idx].status = .checking
            serviceProbeResults[idx].region = nil
            serviceProbeResults[idx].exitIP = nil
        }
        let proxyPort = activeMixedProxyPort()
        recordAppLog(
            level: "info",
            message: proxyPort != nil ? "开始通过本地代理探测常用服务" : "开始直连探测常用服务",
            event: "service_probe_started"
        )
        let results = await DesktopServiceProbe.probeAll(mixedProxyPort: proxyPort)
        serviceProbeResults = results
        isProbingServices = false
    }

    func probeSingleService(id: String) async {
        guard let spec = DesktopServiceProbe.findSpec(id: id),
              let idx = serviceProbeResults.firstIndex(where: { $0.id == id })
        else {
            return
        }
        serviceProbeResults[idx].status = .checking
        let result = await DesktopServiceProbe.probeSingle(spec: spec, mixedProxyPort: activeMixedProxyPort())
        if let liveIdx = serviceProbeResults.firstIndex(where: { $0.id == id }) {
            serviceProbeResults[liveIdx] = result
        }
    }

    func decodeQRPayloads(from imageData: Data) async throws -> [String] {
        try await Task.detached(priority: .userInitiated) {
            try QRCodeCodec.decodePayloads(imageData: imageData)
        }.value
    }

    func pasteboardImageData() -> Data? {
        let pasteboard = NSPasteboard.general
        if let png = pasteboard.data(forType: .png), !png.isEmpty {
            return png
        }
        if let tiff = pasteboard.data(forType: .tiff), !tiff.isEmpty {
            return tiff
        }
        if let image = NSImage(pasteboard: pasteboard), let tiff = image.tiffRepresentation, !tiff.isEmpty {
            return tiff
        }
        return nil
    }

    @discardableResult
    func closeConnectionsMatchingRule(_ rule: UserRule) async -> Int {
        guard let client = controlClient, isActive else { return 0 }
        let pattern = rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty else { return 0 }
        let req = ConnectionRuleMatcher.from(kind: rule.kind, pattern: pattern)
        do {
            let response = try await client.closeConnectionsByRule(req)
            if !response.closedIDs.isEmpty {
                let closedSet = Set(response.closedIDs)
                connectionsStore.connections.removeAll { closedSet.contains($0.id) }
                if let selected = connectionsStore.selectedConnectionID, closedSet.contains(selected) {
                    connectionsStore.selectedConnectionID = nil
                }
            }
            if response.closed > 0 {
                recordAppLog(
                    level: "info",
                    message: "规则变更已断开 \(response.closed) 条匹配存量连接（\(rule.kind.rawValue): \(pattern)）",
                    event: "connections_closed_by_rule"
                )
            }
            return response.closed
        } catch {
            recordAppLog(
                level: "warn",
                message: "按规则断开存量连接失败：\(error.localizedDescription)",
                event: "connections_close_by_rule_failed"
            )
            return 0
        }
    }
}
