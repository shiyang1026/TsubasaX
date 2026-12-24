import Foundation
import NetworkExtension
import Observation
import OroCoreBridge
import OroShared
import SwiftUI
import UIKit

enum RootTab: String, CaseIterable, Hashable, Identifiable {
    case home
    case nodes
    case observability
    case settings

    var id: String {
        rawValue
    }

    var title: String {
        switch self {
        case .home:
            return "首页"
        case .nodes:
            return "节点"
        case .observability:
            return "活动"
        case .settings:
            return "设置"
        }
    }

    var symbolName: String {
        switch self {
        case .home:
            return "house"
        case .nodes:
            return "server.rack"
        case .observability:
            return "waveform.path.ecg"
        case .settings:
            return "gearshape"
        }
    }
}

enum ObservabilitySegment: String, CaseIterable, Identifiable {
    case connections = "连接"
    case logs = "日志"

    var id: String {
        rawValue
    }
}

@MainActor
@Observable
final class AppState {
    var selectedTab: RootTab = .home
    var observabilitySegment: ObservabilitySegment = .connections

    var config = AppConfig()
    var lifecycleState: ConnectionLifecycleState = .disconnected
    var connectedSince: Date?
    var vpnPermissionDenied = false
    var showVPNAuthorizationSheet = false
    var pendingVPNAuthorizationPrompt = false
    var hasConfiguredVPNProfile = false

    var selectedDefaultMember = OroConstants.groupAuto
    var rulesets: [RulesetRecord] = []
    var rulesetCachedBytes: UInt64 = 0
    var rulesetBackupTags: Set<String> = []

    var refreshingSubscriptionIDs: Set<UUID> = []
    var isUpdatingSubscriptions = false
    var isUpdatingRulesets = false
    var isExportingDiagnostic = false
    var isBusy = false
    var hasPendingConfigChanges = false

    var pendingExternalImport: PendingExternalImport?
    var crashHistory = CrashHistoryRecord()
    var activeToast: OroToastItem?
    var lastErrorMessage: String?
    var diagnosticExportError: String?
    var exportedDiagnosticURL: URL?

    let telemetry = TunnelTelemetryStore()
    let paths: OroContainerPaths
    let configStore: AppConfigStore
    let keychain: OroKeychainStore
    let rulesetStore: RulesetStore
    let stateCoordinator: TunnelStateCoordinator
    let appLogStore: OroRollingLogStore
    let tunnelClient: TunnelManagerClient
    let coreRuntime: any CoreRuntimeProvider

    let logger = OroLogging.logger(category: "AppState")
    let decoder = AtomicFileStore.makeDefaultDecoder()
    private var pollingTask: Task<Void, Never>?
    private var isForeground = true
    private var didBootstrap = false
    var lastDueRefreshCheckAt = Date.distantPast
    private var backgroundSaveTask: UIBackgroundTaskIdentifier = .invalid

    init() {
        let resolvedPaths = OroContainerPaths.resolve()
        paths = resolvedPaths
        configStore = AppConfigStore(
            configURL: resolvedPaths.appConfigURL,
            lastGoodURL: resolvedPaths.appLastGoodConfigURL
        )
        keychain = OroKeychainStore()
        rulesetStore = RulesetStore(directory: resolvedPaths.sharedRulesetsDirectory)
        stateCoordinator = TunnelStateCoordinator(paths: resolvedPaths)
        appLogStore = OroRollingLogStore(directory: resolvedPaths.appLogsDirectory, prefix: "oro-app")
        tunnelClient = TunnelManagerClient()
        #if canImport(Liboro)
        coreRuntime = LiveLiboroRuntime()
        #else
        coreRuntime = UnavailableCoreRuntime()
        #endif

        let loaded = configStore.load()
        config = loaded.config
        if let warning = loaded.warningMessage {
            lastErrorMessage = warning
        }

        // Wait for NETunnelProviderManager.loadAllFromPreferences() before marking tunnel connected,
        // preventing a stale App Group snapshot from flashing an active state after an ungraceful exit.
        selectedDefaultMember = config.selectedMembers[OroConstants.groupDefault] ?? OroConstants.groupAuto
        if let sharedSnap = stateCoordinator.readStatusSnapshot() {
            telemetry.seedFromSharedSnapshot(sharedSnap)
        }
        refreshCrashHistory()
        rulesets = rulesetStore.loadRecords()

        tunnelClient.onStatusChange = { [weak self] neStatus in
            self?.handleNEStatusChange(neStatus)
        }
    }

    var isTunnelActive: Bool {
        lifecycleState == .connected || lifecycleState == .degraded
    }

    var isTransitioning: Bool {
        lifecycleState == .authorizing
            || lifecycleState == .connecting
            || lifecycleState == .disconnecting
            || lifecycleState == .recovering
    }

    var currentSelectedDefaultOutbound: String {
        if isTunnelActive, !telemetry.resolvedDefaultNode.isEmpty {
            return telemetry.resolvedDefaultNode
        }
        return selectedDefaultMember
    }

    var isDirectPath: Bool {
        config.settings.outboundMode == .direct
            || currentSelectedDefaultOutbound == OroConstants.outboundDirect
    }

    var effectiveIsTCPFallbackActive: Bool {
        isTunnelActive && !isDirectPath && telemetry.isTCPFallbackActive
    }

    var isCircuitTripped: Bool {
        HomeBannerResolver.remainingCircuitCooldownSeconds(crashHistory: crashHistory) != nil
    }

    func presentPendingVPNAuthorizationIfNeeded() {
        guard pendingVPNAuthorizationPrompt else { return }
        pendingVPNAuthorizationPrompt = false
        guard config.hasActiveNodes, !hasConfiguredVPNProfile, !isTunnelActive else { return }
        showVPNAuthorizationSheet = true
    }

    func showToast(_ message: String, style: OroToastStyle = .success) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        activeToast = OroToastItem(style: style, message: trimmed)
    }

    func dismissToast(id: UUID? = nil) {
        if let id, activeToast?.id != id { return }
        activeToast = nil
    }

    func activeHomeBanner(at now: Date = Date()) -> HomeBannerKind? {
        HomeBannerResolver.resolve(
            HomeBannerInput(
                crashHistory: crashHistory,
                now: now,
                vpnPermissionDenied: vpnPermissionDenied,
                lastErrorMessage: lastErrorMessage,
                hasPendingConfigChanges: hasPendingConfigChanges,
                isTunnelActive: isTunnelActive,
                isIPCStale: telemetry.isIPCStale
            )
        )
    }

    func bootstrapIfNeeded() async {
        guard !didBootstrap else { return }
        didBootstrap = true
        appLogStore.pruneExpiredAndExcess()

        if let status = try? await tunnelClient.loadExistingManager() {
            hasConfiguredVPNProfile = tunnelClient.hasInstalledManager
            handleNEStatusChange(status)
        }

        await ensureBaselineRulesetsAsync()
        loadPersistedLogsIfEmpty()
        if isTunnelActive {
            await refreshGroups()
            startPollingIfNeeded()
        }
        await refreshDueSubscriptionsAndRulesetsIfNeeded()
    }

    func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .active:
            isForeground = true
            refreshCrashHistory()
            Task {
                if let status = try? await tunnelClient.loadExistingManager() {
                    hasConfiguredVPNProfile = tunnelClient.hasInstalledManager
                    handleNEStatusChange(status)
                }
                if isTunnelActive {
                    connectedSince = tunnelClient.connectedDate ?? connectedSince
                    startPollingIfNeeded()
                    await refreshGroups()
                }
                await refreshDueSubscriptionsAndRulesetsIfNeeded()
            }
        case .inactive:
            isForeground = false
            stopPolling()
        case .background:
            isForeground = false
            stopPolling()
            persistConfigSafelyInBackground()
        @unknown default:
            isForeground = false
            stopPolling()
        }
    }
}

extension AppState {
    func toggleConnection() async {
        guard !isTransitioning else { return }
        if isTunnelActive {
            await disconnect()
        } else {
            await connect()
        }
    }

    func connect() async {
        guard !isTransitioning else { return }
        guard config.hasActiveNodes else {
            lastErrorMessage = "请先导入订阅或添加至少一个可用节点"
            selectedTab = .nodes
            return
        }
        lastErrorMessage = nil
        vpnPermissionDenied = false
        lifecycleState = .connecting

        do {
            try await prepareRuntimeFilesForTunnel()
            lifecycleState = .authorizing
            try await tunnelClient.configureAndStart(networkSettings: config.settings.mobileNetwork)
            hasConfiguredVPNProfile = true
            let currentStatus = tunnelClient.currentStatus
            let effectiveStatus: NEVPNStatus =
                (currentStatus == .invalid || currentStatus == .disconnected) ? .connecting : currentStatus
            handleNEStatusChange(effectiveStatus)
            hasPendingConfigChanges = false
            recordAppLog(level: "info", event: "connect_requested", message: "已提交隧道启动请求")
        } catch TunnelManagerError.permissionDenied {
            vpnPermissionDenied = true
            lifecycleState = .disconnected
            lastErrorMessage = TunnelManagerError.permissionDenied.localizedDescription
            recordAppLog(level: "warn", event: "vpn_permission_denied", message: "用户拒绝 VPN 配置权限")
        } catch {
            lifecycleState = .disconnected
            lastErrorMessage = error.localizedDescription
            recordAppLog(level: "error", event: "connect_failed", message: error.localizedDescription)
        }
    }

    func disconnect(clearPendingChanges: Bool = true) async {
        lifecycleState = .disconnecting
        stopPolling()
        await tunnelClient.stopAndWait()
        telemetry.resetForDisconnect()
        if clearPendingChanges {
            hasPendingConfigChanges = false
        }
        lifecycleState = .disconnected
        recordAppLog(level: "info", event: "disconnect_requested", message: "用户主动断开隧道")
    }

    func reconnectToApplyChanges() async {
        guard !isTransitioning else { return }
        if isTunnelActive {
            // Keep pending-change flag until connect() succeeds so failed reconnects still warn the user.
            await disconnect(clearPendingChanges: false)
        }
        await connect()
    }

    func setOutboundMode(_ mode: OutboundMode) async {
        config.settings.outboundMode = mode
        saveConfig()
        guard isTunnelActive else { return }
        do {
            _ = try await tunnelClient.sendMessage(.setMode(mode))
            await pollStatusOnce()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    func selectOutbound(group: String, outbound: String) async {
        config.selectedMembers[group] = outbound
        if group == OroConstants.groupDefault, selectedDefaultMember != outbound {
            selectedDefaultMember = outbound
        }
        saveConfig()
        guard isTunnelActive else { return }
        do {
            _ = try await tunnelClient.sendMessage(.selectOutbound(group: group, outbound: outbound))
            await refreshGroups()
            await pollStatusOnce()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    func saveConfig(requiresReconnect: Bool = false) {
        if requiresReconnect, isTunnelActive {
            hasPendingConfigChanges = true
        }
        do {
            try configStore.save(config)
        } catch {
            lastErrorMessage = "保存配置失败：\(error.localizedDescription)"
        }
    }

    func persistConfigSafelyInBackground() {
        endBackgroundSaveTask()
        backgroundSaveTask = UIApplication.shared.beginBackgroundTask(withName: "OroSaveConfig") { [weak self] in
            self?.endBackgroundSaveTask()
        }
        try? configStore.save(config)
        endBackgroundSaveTask()
    }

    private func endBackgroundSaveTask() {
        guard backgroundSaveTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundSaveTask)
        backgroundSaveTask = .invalid
    }
}

extension AppState {
    func handleNEStatusChange(_ neStatus: NEVPNStatus) {
        let wasActiveOrConnecting = isTunnelActive || lifecycleState == .connecting
            || lifecycleState == .authorizing || lifecycleState == .recovering
        switch neStatus {
        case .connected:
            vpnPermissionDenied = false
            lastErrorMessage = nil
            hasConfiguredVPNProfile = true
            refreshCrashHistory()
            try? configStore.markLastGood(config)
            connectedSince = tunnelClient.connectedDate ?? connectedSince ?? Date()
            lifecycleState = (!isDirectPath && telemetry.linkHealth.isDegraded) ? .degraded : .connected
            if isForeground {
                startPollingIfNeeded()
                Task { await refreshGroups() }
            }
        case .connecting:
            lifecycleState = .connecting
        case .reasserting:
            lifecycleState = .recovering
        case .disconnecting:
            lifecycleState = .disconnecting
            stopPolling()
        case .disconnected, .invalid:
            lifecycleState = .disconnected
            connectedSince = nil
            stopPolling()
            telemetry.resetForDisconnect()
            syncSelectedDefaultMember()
            refreshCrashHistory()
            if wasActiveOrConnecting,
               let snapErr = stateCoordinator.readStatusSnapshot()?.lastError,
               !snapErr.isEmpty
            {
                lastErrorMessage = snapErr
            }
            loadPersistedLogsIfEmpty(forceReload: true)
        @unknown default:
            lifecycleState = .disconnected
            connectedSince = nil
            stopPolling()
        }
    }

    func startPollingIfNeeded() {
        guard isForeground, isTunnelActive, pollingTask == nil else { return }
        pollingTask = Task { [weak self] in
            while let self, !Task.isCancelled, isForeground, isTunnelActive {
                await pollStatusOnce()
                if selectedTab == .observability {
                    if observabilitySegment == .connections {
                        await refreshConnections()
                    } else if observabilitySegment == .logs {
                        await refreshLogsIncremental()
                    }
                }
                try? await Task.sleep(for: .milliseconds(1500))
            }
        }
    }

    func stopPolling() {
        pollingTask?.cancel()
        pollingTask = nil
    }

    func pollStatusOnce() async {
        guard isTunnelActive else { return }
        do {
            let reply = try await tunnelClient.sendMessage(.status)
            guard let json = reply.payloadJSON, let data = json.data(using: .utf8) else { return }
            let snapshot = try decoder.decode(CoreStatusSnapshot.self, from: data)
            telemetry.applyStatusSnapshot(snapshot)
            let nextState: ConnectionLifecycleState =
                (!isDirectPath && telemetry.linkHealth.isDegraded) ? .degraded : .connected
            if lifecycleState != nextState {
                lifecycleState = nextState
            }
        } catch {
            if telemetry.recordPollFailure() {
                recordAppLog(level: "warn", event: "ipc_status_stale", message: "扩展状态轮询连续超时")
            }
        }
    }

    func refreshGroups() async {
        guard isTunnelActive else { return }
        do {
            let reply = try await tunnelClient.sendMessage(.groups)
            guard let json = reply.payloadJSON, let data = json.data(using: .utf8) else { return }
            let envelope = try decoder.decode(GroupsSnapshotEnvelope.self, from: data)
            if let defNow = telemetry.applyGroups(envelope.groups), selectedDefaultMember != defNow {
                selectedDefaultMember = defNow
            }
        } catch {
            recordAppLog(level: "warn", event: "refresh_groups_failed", message: error.localizedDescription)
        }
    }

    func refreshConnections() async {
        guard isTunnelActive else { return }
        do {
            let reply = try await tunnelClient.sendMessage(.connections(limit: 200))
            guard let json = reply.payloadJSON, let data = json.data(using: .utf8) else { return }
            let parsed = try decoder.decode(ConnectionsSnapshotEnvelope.self, from: data)
            telemetry.applyConnections(parsed)
        } catch {
            recordAppLog(level: "warn", event: "refresh_connections_failed", message: error.localizedDescription)
        }
    }

    func refreshLogsIncremental() async {
        guard isTunnelActive else { return }
        do {
            let reply = try await tunnelClient.sendMessage(.logs(sinceSeq: telemetry.lastLogSeq, limit: 150))
            if let incoming = reply.logs {
                telemetry.appendLiveLogs(incoming)
            }
        } catch {
            recordAppLog(level: "warn", event: "refresh_logs_failed", message: error.localizedDescription)
        }
    }
}
