import AppKit
import Foundation
import TsubasaXCoreBridge
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

extension MacAppState {
    func copyShellExportCommand() {
        let cmd = ShellProxyExporter.exportCommand(
            mixedAddr: resolvedMixedAddr,
            format: config.settings.desktopPreferences.shellExportFormat
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        showToast("已复制终端代理环境变量命令", style: .success)
    }

    func copyText(_ value: String, toastMessage: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        showToast(toastMessage, style: .success)
    }

    func selectGroupMember(groupTag: String, memberTag: String) async {
        config.selectedMembers[groupTag] = memberTag
        persistConfig()
        guard let client = controlClient, isActive else { return }
        do {
            try await client.selectGroupMember(groupTag: groupTag, memberTag: memberTag)
            groups = await (try? client.fetchGroups()) ?? groups
            showToast("\(groupTag) 已切换至 \(memberTag)", style: .info)
        } catch {
            presentError(error, context: "切换出口失败")
        }
    }

    func testAllNodesDelay() async {
        guard !isTestingAllNodes else { return }
        let names = config.activeNodes.map(\.name)
        guard !names.isEmpty else {
            showToast("暂无可测速的启用节点", style: .warning)
            return
        }

        isTestingAllNodes = true
        testingNodes.formUnion(names)
        defer {
            isTestingAllNodes = false
            testingNodes.subtract(names)
        }

        let testURL = config.settings.urlTestURL.isEmpty ? TsubasaXConstants.defaultURLTest : config.settings.urlTestURL
        if let client = controlClient, isActive {
            let results = await client.testNodesConcurrently(nodeNames: names, testURL: testURL)
            for (name, delay) in results {
                nodeDelays[name] = delay
            }
            if let fetchedGroups = try? await client.fetchGroups() {
                groups = fetchedGroups
            }
            showToast("已完成 \(names.count) 个节点测速", style: .success)
            return
        }

        do {
            let results = try await runOfflineDelayProbe(targetNodes: names, testURL: testURL)
            for (name, delay) in results {
                nodeDelays[name] = delay
            }
            let reachableCount = results.values.compactMap(\.self).count
            showToast("离线测速完成：\(reachableCount)/\(names.count) 个节点可达", style: .success)
        } catch {
            presentError(error, context: "离线测速失败")
        }
    }

    func testSingleNodeDelay(name: String) async {
        guard !testingNodes.contains(name) else { return }
        testingNodes.insert(name)
        defer { testingNodes.remove(name) }

        let testURL = config.settings.urlTestURL.isEmpty ? TsubasaXConstants.defaultURLTest : config.settings.urlTestURL
        if let client = controlClient, isActive {
            let delay = try? await client.testProxyDelay(proxyName: name, testURL: testURL)
            nodeDelays[name] = delay
            return
        }

        do {
            let results = try await runOfflineDelayProbe(targetNodes: [name], testURL: testURL)
            nodeDelays[name] = results[name].flatMap(\.self)
        } catch {
            presentError(error, context: "离线测速失败")
        }
    }

    private func runOfflineDelayProbe(targetNodes: [String], testURL: String) async throws -> [String: Int?] {
        let collected = collectActiveNodeSecrets()
        if !collected.missingNodes.isEmpty {
            throw MacConfigValidationError.missingNodeCredentials(collected.missingNodes)
        }
        recordAppLog(
            level: "info",
            message: "开始离线测速（\(targetNodes.count) 个节点）",
            event: "offline_delay_probe_started"
        )
        return try await offlineProbeRunner.probeNodes(
            config: config,
            nodeSecrets: collected.secrets,
            targetNodes: targetNodes,
            testURL: testURL
        )
    }

    func importFromClipboard() async {
        guard let raw = NSPasteboard.general.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty
        else {
            showToast("剪贴板为空", style: .warning)
            return
        }
        await importRawText(raw)
    }

    func importRawText(_ raw: String) async {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://") {
            let host = URL(string: trimmed)?.host ?? "订阅"
            await addSubscription(name: host, url: trimmed)
            return
        }
        do {
            let parsed = try CoreSSOTBridge.parseSubscription(Data(trimmed.utf8), runtime: ssotRuntime)
            try storeImportedNodes(parsed, subscriptionID: nil)
            persistConfig()
            showToast("已导入 \(parsed.count) 个节点", style: .success)
            if isActive {
                await reloadRunningCoreIfNeeded()
            }
        } catch {
            presentError(error, context: "导入失败")
        }
    }

    func handleIncomingURL(_ url: URL) async {
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "tsubasa" {
            await importRawText(url.absoluteString)
            return
        }
        if scheme == "tsubasax",
           let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let subURL = components.queryItems?.first(where: { $0.name == "url" })?.value
        {
            let name = components.queryItems?.first(where: { $0.name == "name" })?.value ?? "订阅"
            await addSubscription(name: name, url: subURL)
        }
    }

    func addSubscription(name: String, url: String) async {
        let cleanURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = SubscriptionSource(
            name: cleanName.isEmpty ? "新建订阅" : cleanName,
            url: cleanURL
        )
        config.subscriptions.append(source)
        persistConfig()
        await refreshSubscription(id: source.id)
        scheduleSubscriptionAutoRefresh()
    }

    func refreshAllSubscriptions() async {
        guard !isRefreshingSubscriptions else { return }
        let enabledIDs = config.subscriptions.filter(\.enabled).map(\.id)
        guard !enabledIDs.isEmpty else {
            showToast("暂无可刷新的订阅源", style: .info)
            return
        }
        isRefreshingSubscriptions = true
        defer { isRefreshingSubscriptions = false }

        var updatedCount = 0
        for id in enabledIDs where await refreshSingleSubscriptionInternal(id: id) {
            updatedCount += 1
        }
        persistConfig()
        if updatedCount > 0 {
            showToast("订阅刷新完成（已更新 \(updatedCount) 项）", style: .success)
            if isActive {
                await reloadRunningCoreIfNeeded()
            }
        } else {
            showToast("订阅均已是最新", style: .info)
        }
    }

    func refreshSubscription(id: UUID) async {
        isRefreshingSubscriptions = true
        defer { isRefreshingSubscriptions = false }
        let didUpdate = await refreshSingleSubscriptionInternal(id: id)
        persistConfig()
        if didUpdate {
            showToast("订阅已更新", style: .success)
            if isActive {
                await reloadRunningCoreIfNeeded()
            }
        }
    }

    func deleteSubscription(id: UUID) async {
        let removedNodeIDs = config.nodes.filter { $0.subscriptionID == id }.map(\.id)
        for nodeID in removedNodeIDs {
            secretStore.deleteSecret(account: TsubasaXKeychainStore.nodePasswordAccount(nodeID: nodeID))
            secretStore.deleteSecret(account: TsubasaXKeychainStore.nodeViaPasswordAccount(nodeID: nodeID))
        }
        config.nodes.removeAll { $0.subscriptionID == id }
        config.subscriptions.removeAll { $0.id == id }
        subscriptionLastAttemptAt.removeValue(forKey: id)
        config.disableOrphanedUserRules()
        persistConfig()
        scheduleSubscriptionAutoRefresh()
        if isActive {
            await reloadRunningCoreIfNeeded()
        }
    }

    func saveManualNode(_ node: TsubasaNode, password: String, viaPassword: String) async {
        do {
            if !password.isEmpty {
                try secretStore.setSecret(password, account: TsubasaXKeychainStore.nodePasswordAccount(nodeID: node.id))
            }
            if !viaPassword.isEmpty {
                try secretStore.setSecret(
                    viaPassword,
                    account: TsubasaXKeychainStore.nodeViaPasswordAccount(nodeID: node.id)
                )
            }
        } catch {
            presentError(error, context: "保存节点密钥失败")
            return
        }

        if let idx = config.nodes.firstIndex(where: { $0.id == node.id }) {
            config.nodes[idx] = node
        } else {
            config.nodes.append(node)
        }
        config.deduplicateNodeNames()
        persistConfig()
        showToast("节点已保存", style: .success)
        if isActive {
            await reloadRunningCoreIfNeeded()
        }
    }

    func deleteNode(id: UUID) async {
        secretStore.deleteSecret(account: TsubasaXKeychainStore.nodePasswordAccount(nodeID: id))
        secretStore.deleteSecret(account: TsubasaXKeychainStore.nodeViaPasswordAccount(nodeID: id))
        config.nodes.removeAll { $0.id == id }
        config.disableOrphanedUserRules()
        persistConfig()
        if isActive {
            await reloadRunningCoreIfNeeded()
        }
    }

    func addUserRule(_ rule: UserRule, prepend: Bool = true) async {
        if prepend {
            config.userRules.insert(rule, at: 0)
        } else {
            config.userRules.append(rule)
        }
        persistConfig()
        if isActive {
            await reloadRunningCoreIfNeeded()
            let closed = rule.enabled ? await closeConnectionsMatchingRule(rule) : 0
            if closed > 0 {
                showToast("规则已生效，已断开 \(closed) 条存量连接", style: .success)
            } else {
                showToast("规则已添加", style: .success)
            }
        } else {
            showToast("规则已添加", style: .success)
        }
    }

    func updateUserRule(_ rule: UserRule) async {
        guard let idx = config.userRules.firstIndex(where: { $0.id == rule.id }) else { return }
        let previous = config.userRules[idx]
        config.userRules[idx] = rule
        persistConfig()
        if isActive {
            await reloadRunningCoreIfNeeded()
            guard previous.enabled || rule.enabled else { return }
            var closed = 0
            if rule.enabled {
                closed += await closeConnectionsMatchingRule(rule)
            }
            let matcherChanged = previous.kind != rule.kind || previous.pattern != rule.pattern
            if previous.enabled, !rule.enabled || matcherChanged {
                closed += await closeConnectionsMatchingRule(previous)
            }
            if closed > 0 {
                showToast("规则已更新，已断开 \(closed) 条存量连接", style: .success)
            }
        }
    }

    func deleteUserRule(id: UUID) async {
        config.userRules.removeAll { $0.id == id }
        persistConfig()
        if isActive {
            await reloadRunningCoreIfNeeded()
        }
    }

    func moveUserRule(id: UUID, direction: Int) async {
        guard let idx = config.userRules.firstIndex(where: { $0.id == id }) else { return }
        let target = idx + direction
        guard config.userRules.indices.contains(target) else { return }
        config.userRules.swapAt(idx, target)
        persistConfig()
        if isActive {
            await reloadRunningCoreIfNeeded()
        }
    }

    func closeConnection(id: String) async {
        guard let client = controlClient else { return }
        do {
            try await client.closeConnection(id: id)
            connectionsStore.connections.removeAll { $0.id == id }
            if connectionsStore.selectedConnectionID == id {
                connectionsStore.selectedConnectionID = nil
            }
        } catch {
            presentError(error, context: "断开连接失败")
        }
    }

    func closeAllConnections() async {
        guard let client = controlClient else { return }
        do {
            try await client.closeAllConnections()
            connectionsStore.clear()
            showToast("已断开全部活跃连接", style: .info)
        } catch {
            presentError(error, context: "断开全部连接失败")
        }
    }

    func updateRulesets(tag: String? = nil) async {
        guard let client = controlClient, isActive else {
            showToast("请先启动代理后再更新规则集", style: .warning)
            return
        }
        guard !isUpdatingRulesets else { return }
        isUpdatingRulesets = true
        defer { isUpdatingRulesets = false }

        do {
            let result = try await client.updateRulesets(tag: tag)
            if tag != nil, let updated = result.rulesets.first {
                if let idx = rulesets.firstIndex(where: { $0.tag == updated.tag }) {
                    rulesets[idx] = updated
                } else {
                    rulesets.append(updated)
                }
            } else {
                rulesets = result.rulesets
            }
            showToast("规则集已更新", style: .success)
        } catch {
            presentError(error, context: "规则集更新失败")
        }
    }

    func clearCachesAndLogs() {
        rollingLogStore.removeAll()
        logStore.clear()
        logStore.diskUsageBytes = rollingLogStore.totalStorageBytes()
        try? FileManager.default.removeItem(at: paths.userCacheDBURL)
        showToast("已清理本地日志与缓存", style: .success)
    }

    func revealLogsInFinder() {
        paths.ensureDirectoriesExist()
        NSWorkspace.shared.activateFileViewerSelecting([paths.logsDirectory])
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try helperManager.setLaunchAtLogin(enabled)
            config.settings.desktopPreferences.launchAtLogin = helperManager.isLaunchAtLoginEnabled()
            persistConfig()
        } catch {
            config.settings.desktopPreferences.launchAtLogin = helperManager.isLaunchAtLoginEnabled()
            presentError(error, context: "更新开机启动失败")
        }
    }

    func refreshSingleSubscriptionInternal(id: UUID, silent: Bool = false) async -> Bool {
        guard let idx = config.subscriptions.firstIndex(where: { $0.id == id }) else {
            return false
        }
        let sub = config.subscriptions[idx]
        subscriptionLastAttemptAt[id] = Date()
        do {
            let outcome = try await SubscriptionFetcher.fetch(
                rawURL: sub.url,
                etag: sub.etag,
                ssotRuntime: ssotRuntime
            )
            guard let liveIdx = config.subscriptions.firstIndex(where: { $0.id == id }) else {
                return false
            }
            switch outcome {
            case let .notModified(userInfo):
                config.subscriptions[liveIdx].lastUpdatedAt = Date()
                config.subscriptions[liveIdx].lastError = nil
                if let userInfo {
                    config.subscriptions[liveIdx].userInfo = userInfo
                }
                return false
            case let .updated(parsed, etag, userInfo):
                let oldIDs = config.nodes.filter { $0.subscriptionID == id }.map(\.id)
                let imported = try buildAndStoreNodes(parsed, subscriptionID: id)
                config.replaceSubscriptionNodes(subscriptionID: id, imported: imported)
                for oldID in oldIDs {
                    secretStore.deleteSecret(account: TsubasaXKeychainStore.nodePasswordAccount(nodeID: oldID))
                    secretStore.deleteSecret(account: TsubasaXKeychainStore.nodeViaPasswordAccount(nodeID: oldID))
                }
                config.subscriptions[liveIdx].etag = etag
                config.subscriptions[liveIdx].lastUpdatedAt = Date()
                config.subscriptions[liveIdx].lastError = nil
                config.subscriptions[liveIdx].userInfo = userInfo
                config.disableOrphanedUserRules()
                return true
            }
        } catch {
            if let liveIdx = config.subscriptions.firstIndex(where: { $0.id == id }) {
                config.subscriptions[liveIdx].lastError = error.localizedDescription
            }
            if silent {
                recordAppLog(
                    level: "warn",
                    message: "后台刷新订阅 \(sub.name) 失败：\(error.localizedDescription)",
                    event: "subscription_auto_refresh_failed"
                )
            } else {
                presentError(error, context: "刷新订阅 \(sub.name) 失败")
            }
            return false
        }
    }

    private func storeImportedNodes(_ parsed: [ParsedTsubasaURI], subscriptionID: UUID?) throws {
        let imported = try buildAndStoreNodes(parsed, subscriptionID: subscriptionID)
        config.nodes.append(contentsOf: imported)
        config.deduplicateNodeNames()
    }

    private func buildAndStoreNodes(
        _ parsed: [ParsedTsubasaURI],
        subscriptionID: UUID?
    ) throws -> [TsubasaNode] {
        var nodes: [TsubasaNode] = []
        nodes.reserveCapacity(parsed.count)
        for item in parsed {
            let node = item.toNode(derivedPSK: "", derivedViaPSK: "", subscriptionID: subscriptionID)
            try secretStore.setSecret(
                item.password,
                account: TsubasaXKeychainStore.nodePasswordAccount(nodeID: node.id)
            )
            if !item.via.isEmpty {
                try secretStore.setSecret(
                    item.via,
                    account: TsubasaXKeychainStore.nodeViaPasswordAccount(nodeID: node.id)
                )
            }
            nodes.append(node)
        }
        return nodes
    }
}
