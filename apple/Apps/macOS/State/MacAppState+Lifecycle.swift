import AppKit
import Foundation
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

private enum MacLifecycleGuardError: LocalizedError {
    case transitioning
    case cannotStartCore

    var errorDescription: String? {
        switch self {
        case .transitioning:
            return "核心服务正在切换状态，请稍后再试"
        case .cannotStartCore:
            return "请先导入节点或开启设备组网"
        }
    }
}

extension MacAppState {
    func toggleProxy() async {
        if isActive {
            await stopProxy()
        } else {
            await startProxy()
        }
    }

    @discardableResult
    func startProxy(inboundOverride: DesktopInboundMode? = nil) async -> (any Error)? {
        guard !isTransitioning else {
            return MacLifecycleGuardError.transitioning
        }
        guard config.canStartCore else {
            showToast("请先导入节点或开启设备组网", style: .warning)
            return MacLifecycleGuardError.cannotStartCore
        }

        isTransitioning = true
        lifecycleState = .connecting
        actionBanner = nil
        defer { isTransitioning = false }

        let targetInbound = inboundOverride ?? config.settings.desktopNetwork.inboundMode
        let privilege = resolveAndLogFakeTCPPrivilege(for: targetInbound)

        let hadCachedClient = helperManager.currentActiveClient() != nil
        do {
            var conn = try await helperManager.ensureClient(preferPrivileged: privilege.preferPrivileged)
            helperMode = conn.mode
            daemonState = helperManager.queryDaemonState()

            do {
                try await executeStartCore(conn: conn, targetInbound: targetInbound)
            } catch where isRecoverableStaleIPCError(error, hadCachedClient: hadCachedClient) {
                recordAppLog(level: "warn", message: "检测到后台服务 IPC 连接已失效，正在重建连接并重试启动")
                await helperManager.disconnectClientOnly()
                conn = try await helperManager.ensureClient(preferPrivileged: privilege.preferPrivileged)
                helperMode = conn.mode
                daemonState = helperManager.queryDaemonState()
                try await executeStartCore(conn: conn, targetInbound: targetInbound)
            }

            try? AtomicFileStore.encodeAndWriteAtomic(config, to: paths.lastGoodConfigURL)
            lifecycleState = .connected
            connectedSince = Date()
            recordAppLog(level: "info", message: "代理已启动（模式：\(targetInbound.rawValue)）")
            showToast("代理已启动", style: .success)
            let activeClient = conn.client
            cancelPostStartSync()
            postStartSyncTask = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled else { return }
                await syncFromHelperStatus(client: activeClient)
            }
            return nil
        } catch {
            await handleStartProxyFailure(error, targetInbound: targetInbound)
            return error
        }
    }

    private func executeStartCore(conn: HelperConnection, targetInbound: DesktopInboundMode) async throws {
        let isDaemon = conn.mode == .privilegedDaemon
        let baseConfigURL = try renderCoreBaseConfigFile(forPrivilegedDaemon: isDaemon)
        let ipcInbound = desiredIPCInboundMode(override: targetInbound)
        let ipcOutbound = IPCOutboundMode(outboundMode: config.settings.outboundMode)

        let existingStatus = try await conn.client.getStatus()
        if existingStatus.coreState == .starting {
            return
        }
        if existingStatus.coreState == .running {
            if existingStatus.inboundMode == ipcInbound {
                _ = try await conn.client.restartCore(
                    configPath: baseConfigURL.path,
                    workingDir: isDaemon ? nil : paths.userWorkDirectory.path,
                    tempDir: isDaemon ? nil : paths.userTempDirectory.path
                )
                if existingStatus.outboundMode != ipcOutbound {
                    _ = try? await conn.client.setOutboundMode(ipcOutbound)
                }
            } else {
                do {
                    _ = try await conn.client.stopCore()
                } catch let stopErr as TsubasaXIPCClientError where stopErr.isCoreAlreadyStopped {
                    // Already stopped between status probe and stopCore.
                }
                try await startCoreForConnection(conn, configPath: baseConfigURL.path, inboundMode: ipcInbound)
            }
        } else {
            try await startCoreForConnection(conn, configPath: baseConfigURL.path, inboundMode: ipcInbound)
        }
    }

    private func isRecoverableStaleIPCError(_ error: any Error, hadCachedClient: Bool) -> Bool {
        guard let ipcErr = error as? TsubasaXIPCClientError else {
            return false
        }
        switch ipcErr {
        case .connectionClosed, .connectionFailed, .ioFailed:
            return true
        case .timeout:
            return hadCachedClient
        default:
            return false
        }
    }

    private func handleStartProxyFailure(_ error: Error, targetInbound: DesktopInboundMode) async {
        var liveStatus: HelperStatus?
        if let liveClient = await resolveLiveHelperClient() {
            liveStatus = await syncFromHelperStatus(client: liveClient)
        }
        let backendStillActive = switch liveStatus?.coreState {
        case .running, .starting, .stopping:
            true
        default:
            false
        }
        if !backendStillActive {
            cleanupRenderedCoreBaseConfig()
            lifecycleState = .disconnected
        }
        if targetInbound == .tun,
           let helperErr = error as? HelperLifecycleError,
           case .authorizationCancelled = helperErr
        {
            config.settings.desktopNetwork.inboundMode = .systemProxy
            persistConfig()
        }
        handleLifecycleError(error, requestedMode: targetInbound)
    }

    func stopProxy() async {
        guard !isTransitioning else { return }
        isTransitioning = true
        lifecycleState = .disconnecting
        defer { isTransitioning = false }

        cancelPostStartSync()
        stopAllLiveSubscriptions()
        if let client = await resolveLiveHelperClient() {
            do {
                _ = try await client.stopCore()
                helperStatus = try? await client.getStatus()
            } catch let ipcErr as TsubasaXIPCClientError where ipcErr.isCoreAlreadyStopped {
                helperStatus = try? await client.getStatus()
            } catch {
                let liveStatus = await syncFromHelperStatus(client: client)
                if liveStatus?.coreState == .stopped || liveStatus?.coreState == .failed {
                    // Backend finished stopping despite transport error; proceed to clean disconnect.
                } else {
                    if lifecycleState == .disconnecting, liveStatus?.coreState != .stopping {
                        lifecycleState = .connected
                        reconcileLiveSubscriptions()
                    }
                    presentError(error, context: "停止代理失败")
                    return
                }
            }
        }
        cleanupRenderedCoreBaseConfig()

        controlClient = nil
        meshStatus = nil
        meshNodeThings = [:]
        lastSession = telemetryStore.resetForDisconnect(startedAt: connectedSince)
        connectionsStore.clear()
        connectedSince = nil
        lifecycleState = .disconnected
        recordAppLog(level: "info", message: "代理已停止并恢复系统网络设置")
        showToast("代理已停止", style: .info)
    }

    func switchInboundMode(_ newMode: DesktopInboundMode) async {
        let previousMode = activeInboundMode
        guard newMode != previousMode || !isActive else { return }
        config.settings.desktopNetwork.inboundMode = newMode
        persistConfig()

        guard isActive, !isTransitioning else { return }
        cancelPostStartSync()

        if newMode == .tun, helperMode != .privilegedDaemon {
            await elevateAndSwitchToTUN(previousMode: previousMode)
            return
        }

        isTransitioning = true
        defer { isTransitioning = false }

        do {
            let privilege = resolveAndLogFakeTCPPrivilege(for: newMode)
            let conn = try await helperManager.ensureClient(preferPrivileged: privilege.preferPrivileged)
            helperMode = conn.mode
            daemonState = helperManager.queryDaemonState()
            let baseURL = try renderCoreBaseConfigFile(forPrivilegedDaemon: conn.mode == .privilegedDaemon)
            let ipcInbound = desiredIPCInboundMode(override: newMode)
            try await applyInboundOrStartCore(conn: conn, configPath: baseURL.path, inboundMode: ipcInbound)
            await syncFromHelperStatus(client: conn.client)
            let toastMsg = switch newMode {
            case .tun: "已切换至 TUN 增强模式"
            case .systemProxy: "已切换至系统代理模式"
            case .off: "已切换至仅本地端口模式"
            }
            showToast(toastMsg, style: .success)
        } catch {
            if newMode == .tun {
                config.settings.desktopNetwork.inboundMode = previousMode
                persistConfig()
            }
            handleLifecycleError(error, requestedMode: newMode)
        }
    }

    func switchOutboundMode(_ newMode: OutboundMode) async {
        config.settings.outboundMode = newMode
        persistConfig()

        guard isActive else { return }
        do {
            if let controlClient {
                try await controlClient.patchOutboundMode(newMode)
            }
            if let client = await resolveLiveHelperClient() {
                _ = try? await client.setOutboundMode(IPCOutboundMode(outboundMode: newMode))
            }
            showToast("已切换至\(newMode.displayTitle)", style: .info)
        } catch {
            presentError(error, context: "切换出站模式失败")
        }
    }

    @discardableResult
    func reloadRunningCoreIfNeeded() async -> (any Error)? {
        guard isActive else { return nil }
        guard !isTransitioning else {
            return MacLifecycleGuardError.transitioning
        }
        cancelPostStartSync()
        do {
            let targetInbound = activeInboundMode
            let privilege = resolveAndLogFakeTCPPrivilege(for: targetInbound)
            let conn = try await helperManager.ensureClient(preferPrivileged: privilege.preferPrivileged)
            helperMode = conn.mode
            daemonState = helperManager.queryDaemonState()
            let baseURL = try renderCoreBaseConfigFile(forPrivilegedDaemon: conn.mode == .privilegedDaemon)
            try await reloadOrStartCore(
                conn: conn,
                configPath: baseURL.path,
                inboundMode: desiredIPCInboundMode(override: targetInbound)
            )
            await syncFromHelperStatus(client: conn.client)
            showToast("配置已生效", style: .success)
            return nil
        } catch {
            presentError(error, context: "重新加载配置失败", requestedMode: activeInboundMode)
            return error
        }
    }

    func reapplyInboundSettingsIfActive() async {
        guard isActive, !isTransitioning else { return }
        cancelPostStartSync()
        do {
            let targetInbound = activeInboundMode
            let privilege = resolveAndLogFakeTCPPrivilege(for: targetInbound)
            let conn = try await helperManager.ensureClient(preferPrivileged: privilege.preferPrivileged)
            helperMode = conn.mode
            daemonState = helperManager.queryDaemonState()
            let baseURL = try renderCoreBaseConfigFile(forPrivilegedDaemon: conn.mode == .privilegedDaemon)
            let desiredInbound = desiredIPCInboundMode(override: targetInbound)
            if helperStatus?.inboundMode != desiredInbound {
                try await applyInboundOrStartCore(conn: conn, configPath: baseURL.path, inboundMode: desiredInbound)
            } else {
                try await reloadOrStartCore(conn: conn, configPath: baseURL.path, inboundMode: desiredInbound)
            }
            await syncFromHelperStatus(client: conn.client)
            showToast("网络设置已生效", style: .success)
        } catch {
            handleLifecycleError(error, requestedMode: activeInboundMode)
        }
    }

    func repairNetwork() async {
        do {
            let conn = try await helperManager.ensureClient(preferPrivileged: false)
            let report = try await conn.client.recoverNetwork(force: true)
            helperStatus = try? await conn.client.getStatus()
            if report.recovered {
                showToast("已恢复系统代理与 DNS 设置", style: .success)
                recordAppLog(level: "info", message: "手动网络修复完成")
            } else {
                let detail = report.warnings.first ?? "部分项目需要管理员权限"
                showToast("网络修复提示：\(detail)", style: .warning)
            }
        } catch {
            handleLifecycleError(error, requestedMode: .systemProxy)
        }
    }

    func handleSystemWillSleep() {
        isSystemAsleep = true
        cancelSubscriptionAutoRefresh()
        recordAppLog(level: "info", message: "系统即将休眠，暂停所有前端流与轮询")
    }

    func handleSystemDidWake() async {
        isSystemAsleep = false
        recordAppLog(level: "info", message: "系统已唤醒，校验核心链路状态")
        if let conn = await helperManager.probeExistingHelperIfAvailable() {
            helperMode = conn.mode
            await syncFromHelperStatus(client: conn.client)
        }
        scheduleSubscriptionAutoRefresh()
    }

    func handleNetworkPathSignatureChanged(_ signature: String, satisfied: Bool) async {
        defer { lastNetworkSignature = signature }
        guard let previous = lastNetworkSignature, previous != signature, satisfied, isActive else { return }
        recordAppLog(level: "info", message: "检测到本机网络接口切换，刷新控制面状态")
        await refreshControlCredentialsAndOverview()
    }

    func prepareForAppUpdate() async {
        await shutdownForQuit()
    }

    func shutdownForQuit() async {
        if let existing = shutdownTask {
            await existing.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            credentialRefreshTask?.cancel()
            credentialRefreshTask = nil
            cancelPostStartSync()
            cancelSubscriptionAutoRefresh()
            stopAllLiveSubscriptions()
            pathMonitor?.cancel()
            pathMonitor = nil
            if let observer = lowPowerObserver {
                NotificationCenter.default.removeObserver(observer)
                lowPowerObserver = nil
            }
            await helperManager.shutdownForAppTermination()
            cleanupRenderedCoreBaseConfig()
        }
        shutdownTask = task
        await task.value
    }

    @discardableResult
    func syncFromHelperStatus(client: TsubasaXIPCClient) async -> HelperStatus? {
        do {
            let status = try await client.getStatus()
            guard !Task.isCancelled else { return nil }
            helperStatus = status
            if let mixed = status.resolvedMixedAddr, !mixed.isEmpty {
                resolvedMixedAddr = mixed
            }
            switch status.coreState {
            case .running:
                guard !Task.isCancelled, lifecycleState != .disconnecting else { return nil }
                lifecycleState = .connected
                if connectedSince == nil {
                    connectedSince = Date()
                }
                let creds = try? await client.getControlAPICredentials()
                guard !Task.isCancelled, lifecycleState != .disconnected, lifecycleState != .disconnecting else {
                    return nil
                }
                if let creds, controlClient?.credentials != creds {
                    stopAllLiveSubscriptions()
                    controlClient = try? ControlAPIClient(credentials: creds)
                }
                reconcileLiveSubscriptions()
                await refreshOverviewSnapshotOnce()
            case .starting:
                lifecycleState = .connecting
            case .stopping:
                lifecycleState = .disconnecting
            case .stopped, .failed:
                lifecycleState = .disconnected
                controlClient = nil
                meshStatus = nil
                stopAllLiveSubscriptions()
                if let err = status.lastError, !err.isEmpty {
                    recordAppLog(level: "error", message: err)
                }
            }
            return status
        } catch {
            recordAppLog(level: "warn", message: "同步 Helper 状态失败：\(error.localizedDescription)")
            return nil
        }
    }

    func cancelPostStartSync() {
        postStartSyncTask?.cancel()
        postStartSyncTask = nil
    }

    private func resolveLiveHelperClient() async -> TsubasaXIPCClient? {
        if let active = helperManager.currentActiveClient() {
            return active
        }
        return await helperManager.probeExistingHelperIfAvailable()?.client
    }

    private func resolveAndLogFakeTCPPrivilege(
        for targetInbound: DesktopInboundMode
    ) -> MacFakeTCPPrivilegeDecision {
        let currentDaemonState = helperManager.queryDaemonState()
        daemonState = currentDaemonState
        let decision = MacFakeTCPRequirement.resolvePrivilege(
            nodes: config.activeNodes,
            inboundMode: targetInbound,
            daemonState: currentDaemonState
        )
        if decision.needsPrivilegedServiceSetup {
            let nodeList = decision.fakeTCPNodeNames.joined(separator: ", ")
            recordAppLog(
                level: "warn",
                message: "配置包含 FakeTCP 节点（\(nodeList)），系统特权服务未安装；将以用户态继续启动，FakeTCP 节点需启用特权服务",
                event: "macos_faketcp_requires_privileged_helper"
            )
        }
        return decision
    }

    private func reloadOrStartCore(
        conn: HelperConnection,
        configPath: String,
        inboundMode: IPCInboundMode
    ) async throws {
        let status = try? await conn.client.getStatus()
        if status?.coreState == .running {
            _ = try await conn.client.reloadConfig(configPath: configPath)
            return
        }
        try await startCoreForConnection(conn, configPath: configPath, inboundMode: inboundMode)
    }

    private func applyInboundOrStartCore(
        conn: HelperConnection,
        configPath: String,
        inboundMode: IPCInboundMode
    ) async throws {
        let status = try? await conn.client.getStatus()
        if status?.coreState == .running {
            _ = try await conn.client.setInboundMode(inboundMode)
            return
        }
        try await startCoreForConnection(conn, configPath: configPath, inboundMode: inboundMode)
    }

    private func startCoreForConnection(
        _ conn: HelperConnection,
        configPath: String,
        inboundMode: IPCInboundMode
    ) async throws {
        let isDaemon = conn.mode == .privilegedDaemon
        _ = try await conn.client.startCore(
            configPath: configPath,
            workingDir: isDaemon ? nil : paths.userWorkDirectory.path,
            tempDir: isDaemon ? nil : paths.userTempDirectory.path,
            inboundMode: inboundMode,
            outboundMode: IPCOutboundMode(outboundMode: config.settings.outboundMode)
        )
    }
}
