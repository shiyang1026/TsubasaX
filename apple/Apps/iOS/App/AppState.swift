import Foundation
import NetworkExtension
import Observation
import SwiftUI
import TsubasaXCoreBridge
import TsubasaXShared
import UIKit

enum RootTab: String, CaseIterable, Hashable, Identifiable {
    case home
    case nodes
    case machines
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
            return "策略"
        case .machines:
            return "设备"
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
            return "square.stack.3d.up"
        case .machines:
            return "laptopcomputer.and.iphone"
        case .observability:
            return "waveform.path.ecg"
        case .settings:
            return "gearshape"
        }
    }
}

enum ObservabilitySegment: String, CaseIterable, Identifiable {
    case connections = "连接"
    case dns = "DNS"
    case logs = "日志"

    var id: String {
        rawValue
    }
}

@MainActor
@Observable
final class AppState {
    static let shared = AppState()

    var selectedTab: RootTab = .home
    var observabilitySegment: ObservabilitySegment = .connections

    var config = AppConfig.defaultConfig(isIOS: true)
    var lifecycleState: ConnectionLifecycleState = .disconnected {
        didSet {
            if oldValue != lifecycleState {
                syncWidgetSnapshot()
            }
        }
    }

    var connectedSince: Date?
    var vpnPermissionDenied = false
    var showVPNAuthorizationSheet = false
    var pendingVPNAuthorizationPrompt = false
    var hasConfiguredVPNProfile = false

    var selectedDefaultMember = TsubasaXConstants.groupAuto {
        didSet {
            if oldValue != selectedDefaultMember {
                syncWidgetSnapshot()
            }
        }
    }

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
    var pendingForceSwitch: PendingForceSwitch?
    var crashHistory = CrashHistoryRecord()
    var activeToast: TsubasaXToastItem?
    var lastHapticEvent: TunnelHapticEvent?
    var lastForegroundDate = Date()
    var lastErrorMessage: String?
    var diagnosticExportError: String?
    var exportedDiagnosticURL: URL?

    var meshStatus: MeshControlStatus?
    var meshNodeThings: [String: [MeshNodeThing]] = [:]
    var loadingMeshThingsNode: String?
    var meshRemoteSnapshots: [String: MeshRemoteNodeSnapshot] = [:]
    var loadingMeshRemoteNode: String?
    var switchingMeshRemoteNode: String?
    var isRefreshingMesh = false

    let telemetry = TunnelTelemetryStore()
    let paths: TsubasaXContainerPaths
    let configStore: AppConfigStore
    let widgetSnapshotStore: AppGroupWidgetSnapshotStore
    let keychain: TsubasaXKeychainStore
    let rulesetStore: RulesetStore
    let stateCoordinator: TunnelStateCoordinator
    let appLogStore: TsubasaXRollingLogStore
    let tunnelClient: TunnelManagerClient
    let coreRuntime: any CoreRuntimeProvider
    let offlineProbeRunner: OfflineDelayProbeRunner

    let logger = TsubasaXLogging.logger(category: "AppState")
    let decoder = AtomicFileStore.makeDefaultDecoder()
    var outcomeTracker = TunnelOutcomeTracker()
    var isConfiguringVPNPreferences = false
    var awaitingInitialNEConnectingSince: Date?
    var connectReconcileTask: Task<Void, Never>?
    var isAppInitiatedConnect = false
    var isAppInitiatedDisconnect = false
    var isReconnectingToApplyChanges = false
    var pollingGeneration: UInt64 = 0
    var pollingTask: Task<Void, Never>?
    var offlineProbeTask: Task<Void, Never>?
    var lastSyncedWidgetSnapshot: WidgetStatusSnapshot?
    var lastWidgetReloadAt: Date?
    var nodeSecretsRevision: UInt64 = 0
    var runtimePrepareGeneration: UInt64 = 0
    var lastPreparedRuntimeFingerprint: String?
    var runtimePrerenderTask: Task<Void, Never>?
    var isForeground = true
    private var didBootstrap = false
    var lastDueRefreshCheckAt = Date.distantPast
    private var backgroundSaveTask: UIBackgroundTaskIdentifier = .invalid

    init() {
        let resolvedPaths = TsubasaXContainerPaths.resolve()
        paths = resolvedPaths
        configStore = AppConfigStore(
            configURL: resolvedPaths.appConfigURL,
            lastGoodURL: resolvedPaths.appLastGoodConfigURL,
            defaultConfig: { AppConfig.defaultConfig(isIOS: true) }
        )
        widgetSnapshotStore = AppGroupWidgetSnapshotStore(paths: resolvedPaths)
        keychain = TsubasaXKeychainStore()
        rulesetStore = RulesetStore(directory: resolvedPaths.sharedRulesetsDirectory)
        stateCoordinator = TunnelStateCoordinator(paths: resolvedPaths)
        appLogStore = TsubasaXRollingLogStore(directory: resolvedPaths.appLogsDirectory, prefix: "tsubasax-app")
        tunnelClient = TunnelManagerClient()
        #if canImport(Libtsubasax)
        let liveRuntime = LiveLibtsubasaxRuntime()
        coreRuntime = liveRuntime
        offlineProbeRunner = OfflineDelayProbeRunner(
            runtime: liveRuntime,
            prepareRuntime: {
                try liveRuntime.configure(
                    paths: resolvedPaths,
                    memoryLimitBytes: TsubasaXConstants.extensionMemoryHardLimitBytes
                )
            }
        )
        #else
        let unavailable = UnavailableCoreRuntime()
        coreRuntime = unavailable
        offlineProbeRunner = OfflineDelayProbeRunner(runtime: unavailable)
        #endif

        let loaded = configStore.load()
        config = loaded.config
        if let warning = loaded.warningMessage {
            lastErrorMessage = warning
        }

        // Wait for NETunnelProviderManager.loadAllFromPreferences() before marking tunnel connected,
        // preventing a stale App Group snapshot from flashing an active state after an ungraceful exit.
        selectedDefaultMember = config.selectedMembers[TsubasaXConstants.groupDefault] ?? TsubasaXConstants.groupAuto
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
            || currentSelectedDefaultOutbound == TsubasaXConstants.outboundDirect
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
        guard config.canStartCore, !hasConfiguredVPNProfile, !isTunnelActive else { return }
        showVPNAuthorizationSheet = true
    }

    func showToast(_ message: String, style: TsubasaXToastStyle = .success) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        activeToast = TsubasaXToastItem(style: style, message: trimmed)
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
            await reconcileSystemOnDemandIfNeeded()
        }

        await ensureBaselineRulesetsAsync()
        loadPersistedLogsIfEmpty()
        if isTunnelActive {
            await refreshGroups()
            startPollingIfNeeded()
        }
        await refreshDueSubscriptionsAndRulesetsIfNeeded()
        scheduleRuntimeProfilePrerender()
    }

    func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .active:
            isForeground = true
            lastForegroundDate = Date()
            refreshCrashHistory()
            Task {
                if let status = try? await tunnelClient.loadExistingManager() {
                    hasConfiguredVPNProfile = tunnelClient.hasInstalledManager
                    handleNEStatusChange(status)
                    await reconcileSystemOnDemandIfNeeded()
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
            telemetry.pauseDeltaSampling()
        case .background:
            isForeground = false
            cancelOfflineProbe()
            stopPolling()
            telemetry.pauseDeltaSampling()
            persistConfigSafelyInBackground()
        @unknown default:
            isForeground = false
            stopPolling()
            telemetry.pauseDeltaSampling()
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
        cancelOfflineProbe()
        guard config.canStartCore else {
            lastErrorMessage = "请先导入订阅、添加节点或开启设备组网"
            selectedTab = .nodes
            return
        }
        lastErrorMessage = nil
        vpnPermissionDenied = false
        outcomeTracker.markUserConnectRequested()
        isAppInitiatedConnect = true
        defer { isAppInitiatedConnect = false }
        isConfiguringVPNPreferences = true
        defer { isConfiguringVPNPreferences = false }
        // Only display authorizing on first-time VPN profile installation to avoid status flicker.
        lifecycleState = hasConfiguredVPNProfile ? .connecting : .authorizing

        do {
            try await prepareRuntimeFilesForTunnel()
            stateCoordinator.consumeCleanStopMarker()
            connectReconcileTask?.cancel()
            connectReconcileTask = nil
            try await tunnelClient.configureAndStart(
                networkSettings: config.settings.mobileNetwork
            ) { [weak self] in
                guard let self else { return }
                // Track brief pre-connecting grace window so an async .disconnected echo from
                // saveToPreferences() cannot revert the UI before nesessionmanager emits .connecting.
                awaitingInitialNEConnectingSince = Date()
                isConfiguringVPNPreferences = false
                if lifecycleState == .authorizing {
                    lifecycleState = .connecting
                }
            }
            hasConfiguredVPNProfile = true
            guard lifecycleState != .disconnected else { return }
            let currentStatus = tunnelClient.currentStatus
            let effectiveStatus: NEVPNStatus =
                (currentStatus == .invalid || currentStatus == .disconnected) ? .connecting : currentStatus
            if currentStatus == .disconnected || currentStatus == .invalid {
                scheduleInitialConnectReconcile()
            } else {
                awaitingInitialNEConnectingSince = nil
            }
            handleNEStatusChange(effectiveStatus, fromSystemNotification: false)
            hasPendingConfigChanges = false
            recordAppLog(level: "info", event: "connect_requested", message: "已提交隧道启动请求")
        } catch TunnelManagerError.permissionDenied {
            clearInitialConnectGraceWindow()
            vpnPermissionDenied = true
            lifecycleState = .disconnected
            emitHapticIfNeeded(lifecycleState: .disconnected, didFail: true)
            lastErrorMessage = TunnelManagerError.permissionDenied.localizedDescription
            recordAppLog(level: "warn", event: "vpn_permission_denied", message: "用户拒绝 VPN 配置权限")
        } catch {
            clearInitialConnectGraceWindow()
            lifecycleState = .disconnected
            emitHapticIfNeeded(lifecycleState: .disconnected, didFail: true)
            lastErrorMessage = error.localizedDescription
            recordAppLog(level: "error", event: "connect_failed", message: error.localizedDescription)
        }
    }

    func disconnect(clearPendingChanges: Bool = true, userInitiated: Bool = true) async {
        clearInitialConnectGraceWindow()
        isAppInitiatedDisconnect = true
        defer { isAppInitiatedDisconnect = false }
        if userInitiated {
            outcomeTracker.markUserDisconnectRequested()
        } else {
            outcomeTracker.clearPending()
        }
        telemetry.captureSessionSummaryIfNeeded(startedAt: connectedSince)
        lifecycleState = .disconnecting
        stopPolling()
        await tunnelClient.stopAndWait()
        stateCoordinator.consumeCleanStopMarker()
        telemetry.resetForDisconnect()
        meshStatus = nil
        meshNodeThings = [:]
        if clearPendingChanges {
            hasPendingConfigChanges = false
        }
        lifecycleState = .disconnected
        connectedSince = nil
        emitHapticIfNeeded(lifecycleState: .disconnected, didFail: false)
        recordAppLog(level: "info", event: "disconnect_requested", message: "用户主动断开隧道")
    }

    func reconnectToApplyChanges() async {
        guard !isTransitioning else { return }
        isReconnectingToApplyChanges = true
        defer { isReconnectingToApplyChanges = false }
        if isTunnelActive {
            // Keep pending-change flag until connect() succeeds so failed reconnects still warn the user.
            await disconnect(clearPendingChanges: false, userInitiated: false)
        }
        await connect()
    }

    func handleSelectedTabChange(to newTab: RootTab) {
        if isForeground, isTunnelActive {
            if newTab == .home || newTab == .observability {
                restartPollingImmediately()
            } else if newTab == .machines, config.settings.mesh.enabled {
                Task { await refreshMeshStatus(silent: true) }
            }
            return
        }
        if newTab == .observability {
            Task { await refreshObservabilityNow() }
        }
    }

    func setOutboundMode(_ mode: OutboundMode) async {
        config.settings.outboundMode = mode
        saveConfig()
        syncWidgetSnapshot(forceReload: true)
        guard isTunnelActive else { return }
        do {
            _ = try await tunnelClient.sendMessage(.setMode(mode))
            await pollStatusOnce()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    func saveConfig(requiresReconnect: Bool = false, schedulePrerender: Bool = true) {
        if requiresReconnect, isTunnelActive {
            hasPendingConfigChanges = true
        }
        do {
            try configStore.save(config)
            if schedulePrerender {
                scheduleRuntimeProfilePrerender()
            }
        } catch {
            lastErrorMessage = "保存配置失败：\(error.localizedDescription)"
        }
    }

    func persistConfigSafelyInBackground() {
        endBackgroundSaveTask()
        backgroundSaveTask = UIApplication.shared.beginBackgroundTask(withName: "TsubasaXSaveConfig") { [weak self] in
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
