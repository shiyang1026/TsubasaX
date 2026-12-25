import AppKit
import Foundation
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

extension MacAppState {
    func toggleProxy() async {
        if isActive {
            await stopProxy()
        } else {
            await startProxy()
        }
    }

    func startProxy(inboundOverride: DesktopInboundMode? = nil) async {
        guard !isTransitioning else { return }
        guard config.hasActiveNodes else {
            showToast("请先导入至少一个节点", style: .warning)
            return
        }

        approvalPollTask?.cancel()
        approvalPollTask = nil
        isTransitioning = true
        lifecycleState = .connecting
        actionBanner = nil
        defer { isTransitioning = false }

        let targetInbound = inboundOverride ?? config.settings.desktopNetwork.inboundMode
        let needsPrivilege = targetInbound == .tun

        do {
            let conn = try await helperManager.ensureClient(preferPrivileged: needsPrivilege)
            helperMode = conn.mode
            daemonState = helperManager.queryDaemonState()

            let isDaemon = conn.mode == .privilegedDaemon
            let baseConfigURL = try renderCoreBaseConfigFile(forPrivilegedDaemon: isDaemon)
            let ipcInbound = desiredIPCInboundMode(override: targetInbound)
            let ipcOutbound = IPCOutboundMode(outboundMode: config.settings.outboundMode)

            let existingStatus = try? await conn.client.getStatus()
            if existingStatus?.coreState == .running {
                if existingStatus?.inboundMode == ipcInbound {
                    _ = try await conn.client.restartCore(
                        configPath: baseConfigURL.path,
                        workingDir: isDaemon ? nil : paths.userWorkDirectory.path,
                        tempDir: isDaemon ? nil : paths.userTempDirectory.path
                    )
                    if existingStatus?.outboundMode != ipcOutbound {
                        _ = try? await conn.client.setOutboundMode(ipcOutbound)
                    }
                } else {
                    do {
                        _ = try await conn.client.stopCore()
                    } catch let stopErr as TsubasaXIPCClientError where stopErr.isCoreAlreadyStopped {
                        // Already stopped between status probe and stopCore.
                    }
                    _ = try await conn.client.startCore(
                        configPath: baseConfigURL.path,
                        workingDir: isDaemon ? nil : paths.userWorkDirectory.path,
                        tempDir: isDaemon ? nil : paths.userTempDirectory.path,
                        inboundMode: ipcInbound,
                        outboundMode: ipcOutbound
                    )
                }
            } else {
                _ = try await conn.client.startCore(
                    configPath: baseConfigURL.path,
                    workingDir: isDaemon ? nil : paths.userWorkDirectory.path,
                    tempDir: isDaemon ? nil : paths.userTempDirectory.path,
                    inboundMode: ipcInbound,
                    outboundMode: ipcOutbound
                )
            }

            try? AtomicFileStore.encodeAndWriteAtomic(config, to: paths.lastGoodConfigURL)
            connectedSince = Date()
            await syncFromHelperStatus(client: conn.client)
            recordAppLog(level: "info", message: "代理已启动（模式：\(targetInbound.rawValue)）")
            showToast("代理已启动", style: .success)
        } catch {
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
            handleLifecycleError(error, requestedMode: targetInbound)
        }
    }

    func stopProxy() async {
        guard !isTransitioning else { return }
        isTransitioning = true
        lifecycleState = .disconnecting
        defer { isTransitioning = false }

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
        lastSession = telemetryStore.resetForDisconnect(startedAt: connectedSince)
        connectionsStore.clear()
        connectedSince = nil
        lifecycleState = .disconnected
        recordAppLog(level: "info", message: "代理已停止并恢复系统网络设置")
        showToast("代理已停止", style: .info)
    }

    func switchInboundMode(_ newMode: DesktopInboundMode) async {
        guard newMode != activeInboundMode || !isActive else { return }
        config.settings.desktopNetwork.inboundMode = newMode
        persistConfig()

        guard isActive, !isTransitioning else { return }

        if newMode == .tun, helperMode != .privilegedDaemon {
            await elevateAndSwitchToTUN()
            return
        }

        isTransitioning = true
        defer { isTransitioning = false }

        do {
            let conn = try await helperManager.ensureClient(preferPrivileged: newMode == .tun)
            _ = try renderCoreBaseConfigFile(forPrivilegedDaemon: conn.mode == .privilegedDaemon)
            let ipcInbound = desiredIPCInboundMode(override: newMode)
            _ = try await conn.client.setInboundMode(ipcInbound)
            await syncFromHelperStatus(client: conn.client)
            let toastMsg = switch newMode {
            case .tun: "已切换至 TUN 增强模式"
            case .systemProxy: "已切换至系统代理模式"
            case .off: "已切换至仅本地端口模式"
            }
            showToast(toastMsg, style: .success)
        } catch {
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

    func reloadRunningCoreIfNeeded() async {
        guard isActive, !isTransitioning else { return }
        do {
            let conn = try await helperManager.ensureClient(preferPrivileged: activeInboundMode == .tun)
            let baseURL = try renderCoreBaseConfigFile(forPrivilegedDaemon: conn.mode == .privilegedDaemon)
            _ = try await conn.client.reloadConfig(configPath: baseURL.path)
            await syncFromHelperStatus(client: conn.client)
            showToast("配置已生效", style: .success)
        } catch {
            presentError(error, context: "重新加载配置失败", requestedMode: activeInboundMode)
        }
    }

    func reapplyInboundSettingsIfActive() async {
        guard isActive, !isTransitioning else { return }
        do {
            let targetInbound = activeInboundMode
            let conn = try await helperManager.ensureClient(preferPrivileged: targetInbound == .tun)
            let baseURL = try renderCoreBaseConfigFile(forPrivilegedDaemon: conn.mode == .privilegedDaemon)
            let desiredInbound = desiredIPCInboundMode(override: targetInbound)
            if helperStatus?.inboundMode != desiredInbound {
                _ = try await conn.client.setInboundMode(desiredInbound)
            } else {
                _ = try await conn.client.reloadConfig(configPath: baseURL.path)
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

    func handleBannerAction() async {
        guard let banner = actionBanner else { return }
        switch banner.kind {
        case .adminPrivilegeRequired:
            await enablePrivilegedServiceAndRetry()
        case .daemonApprovalRequired:
            helperManager.openLoginItemsSettings()
            startPollingDaemonApproval()
        case .daemonVersionMismatch:
            await updatePrivilegedDaemonVersion()
        case .generalError:
            actionBanner = nil
        }
    }

    func enablePrivilegedServiceAndRetry() async {
        guard !isTransitioning else { return }
        approvalPollTask?.cancel()
        approvalPollTask = nil
        isTransitioning = true
        defer { isTransitioning = false }

        do {
            let wasRunning = isActive
            if wasRunning {
                stopAllLiveSubscriptions()
                if let client = await resolveLiveHelperClient() {
                    _ = try? await client.stopCore()
                }
                await helperManager.disconnectClientOnly()
                cleanupRenderedCoreBaseConfig()
                controlClient = nil
                connectionsStore.clear()
                connectedSince = nil
                lifecycleState = .disconnected
            }
            let conn = try await helperManager.ensureClient(preferPrivileged: true)
            helperMode = conn.mode
            daemonState = helperManager.queryDaemonState()
            actionBanner = nil
            showToast("已启用后台特权服务", style: .success)
            if wasRunning || config.hasActiveNodes {
                isTransitioning = false
                await startProxy()
            }
        } catch {
            handleLifecycleError(error, requestedMode: config.settings.desktopNetwork.inboundMode)
        }
    }

    func removePrivilegedService() async {
        stopAllLiveSubscriptions()
        do {
            try await helperManager.removePrivilegedService()
            cleanupRenderedCoreBaseConfig()
            controlClient = nil
            helperStatus = nil
            lifecycleState = .disconnected
            helperMode = .userMode
            daemonState = helperManager.queryDaemonState()
            config.settings.desktopPreferences.launchAtLogin = false
            if config.settings.desktopNetwork.inboundMode == .tun {
                config.settings.desktopNetwork.inboundMode = .systemProxy
            }
            persistConfig()
            actionBanner = nil
            showToast("已停止代理并移除后台特权服务", style: .success)
            recordAppLog(level: "info", message: "用户已移除后台特权服务并关闭开机启动")
        } catch {
            presentError(error, context: "移除服务失败")
        }
    }

    func handleSystemWillSleep() {
        isSystemAsleep = true
        recordAppLog(level: "info", message: "系统即将休眠，暂停所有前端流与轮询")
    }

    func handleSystemDidWake() async {
        isSystemAsleep = false
        recordAppLog(level: "info", message: "系统已唤醒，校验核心链路状态")
        if let conn = await helperManager.probeExistingHelperIfAvailable() {
            helperMode = conn.mode
            await syncFromHelperStatus(client: conn.client)
        }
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
            approvalPollTask?.cancel()
            approvalPollTask = nil
            credentialRefreshTask?.cancel()
            credentialRefreshTask = nil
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

    func exportDiagnosticBundle() {
        let panel = NSSavePanel()
        panel.title = "导出脱敏诊断包"
        panel.nameFieldStringValue = "tsubasax-diagnostic-\(Int(Date().timeIntervalSince1970)).txt"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        let env = DiagnosticEnvironmentInfo(
            appVersion: appVersionString,
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            coreVersion: helperStatus?.helperVersion ?? "unknown"
        )
        let recentMemLogs = logStore.entries.suffix(400).map { entry in
            "[\(logStore.formatTimestamp(entry.timestamp))] [\(entry.badgeText)] \(entry.message)"
        }.joined(separator: "\n")

        let input = DiagnosticBundleInput(
            config: config,
            environment: env,
            statusSnapshot: nil,
            crashHistory: CrashHistoryRecord(),
            appLogStore: rollingLogStore,
            extensionLogTail: recentMemLogs
        )
        do {
            let tempOut = try DiagnosticBundleBuilder.buildRedactedBundle(
                input: input,
                outputDirectory: paths.tempDirectory
            )
            let fm = FileManager.default
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: tempOut, to: destination)
            showToast("已导出脱敏诊断包", style: .success)
        } catch {
            presentError(error, context: "导出诊断包失败")
        }
    }

    @discardableResult
    func syncFromHelperStatus(client: TsubasaXIPCClient) async -> HelperStatus? {
        do {
            let status = try await client.getStatus()
            helperStatus = status
            if let mixed = status.resolvedMixedAddr, !mixed.isEmpty {
                resolvedMixedAddr = mixed
            }
            switch status.coreState {
            case .running:
                lifecycleState = .connected
                if connectedSince == nil {
                    connectedSince = Date()
                }
                if let creds = try? await client.getControlAPICredentials(), controlClient?.credentials != creds {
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

    private func resolveLiveHelperClient() async -> TsubasaXIPCClient? {
        if let active = helperManager.currentActiveClient() {
            return active
        }
        return await helperManager.probeExistingHelperIfAvailable()?.client
    }

    private func elevateAndSwitchToTUN() async {
        await stopProxy()
        await startProxy(inboundOverride: .tun)
    }

    private func updatePrivilegedDaemonVersion() async {
        guard !isTransitioning else { return }
        approvalPollTask?.cancel()
        approvalPollTask = nil
        isTransitioning = true
        defer { isTransitioning = false }
        do {
            let conn = try await helperManager.reregisterPrivilegedDaemon()
            helperMode = conn.mode
            daemonState = helperManager.queryDaemonState()
            actionBanner = nil
            await syncFromHelperStatus(client: conn.client)
            showToast("后台特权服务已更新", style: .success)
        } catch {
            handleLifecycleError(error, requestedMode: config.settings.desktopNetwork.inboundMode)
        }
    }

    private func startPollingDaemonApproval() {
        approvalPollTask?.cancel()
        approvalPollTask = Task { [weak self] in
            guard let self else { return }
            do {
                let conn = try await helperManager.waitForDaemonApprovalAndConnect()
                helperMode = conn.mode
                daemonState = helperManager.queryDaemonState()
                actionBanner = nil
                showToast("后台特权服务已获批准", style: .success)
                if config.hasActiveNodes {
                    await startProxy()
                }
            } catch {
                daemonState = helperManager.queryDaemonState()
            }
        }
    }

    private func handleLifecycleError(_ error: Error, requestedMode: DesktopInboundMode) {
        daemonState = helperManager.queryDaemonState()
        presentError(error, requestedMode: requestedMode)
        if actionBanner?.kind == .daemonApprovalRequired {
            startPollingDaemonApproval()
        }
    }
}
