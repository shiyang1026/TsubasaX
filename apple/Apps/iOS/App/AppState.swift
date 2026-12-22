import Foundation
import NetworkExtension
import Observation
import OroCoreBridge
import OroShared
import SwiftUI
import UIKit

enum RootTab: Hashable {
    case home
    case nodes
    case observability
    case settings
}

enum ObservabilitySegment: String, CaseIterable, Identifiable {
    case connections = "活跃连接"
    case logs = "实时日志"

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
    var showOnboarding = false

    var coreStatus = CoreStatusSnapshot()
    var selectedDefaultMember = OroConstants.groupAuto
    var resolvedDefaultNode = ""
    var groups: [GroupSnapshotInfo] = []
    var connections = ConnectionsSnapshotEnvelope()
    var logs: [OroLogEntry] = []
    var trafficSamples: [TrafficSample] = []
    var rulesets: [RulesetRecord] = []
    var rulesetCachedBytes: UInt64 = 0
    var rulesetBackupTags: Set<String> = []

    var nodeDelays: [String: Int] = [:]
    var testingNodeTags: Set<String> = []
    var refreshingSubscriptionIDs: Set<UUID> = []
    var isUpdatingSubscriptions = false
    var isUpdatingRulesets = false
    var isExportingDiagnostic = false
    var isBusy = false
    var hasPendingConfigChanges = false

    var pendingExternalImport: PendingExternalImport?
    var bannerMessage: String?
    var crashWarningSummary: String?
    var lastErrorMessage: String?
    var exportedDiagnosticURL: URL?

    let paths: OroContainerPaths
    let configStore: AppConfigStore
    let keychain: OroKeychainStore
    let rulesetStore: RulesetStore
    let stateCoordinator: TunnelStateCoordinator
    let appLogStore: OroRollingLogStore
    let tunnelClient: TunnelManagerClient
    let coreRuntime: any CoreRuntimeProvider

    let logger = OroLogging.logger(category: "AppState")
    private let decoder = AtomicFileStore.makeDefaultDecoder()
    private var pollingTask: Task<Void, Never>?
    private var isForeground = true
    private var lastUploadBytes: Int64?
    private var lastDownloadBytes: Int64?
    private var lastSampleTime: Date?
    private var lastLogSeq: UInt64 = 0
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
        bannerMessage = loaded.warningMessage
        showOnboarding = !config.settings.onboardingCompleted && !config.hasActiveNodes

        // Wait for NETunnelProviderManager.loadAllFromPreferences() before marking tunnel connected,
        // preventing a stale App Group snapshot from flashing an active state after an ungraceful exit.
        selectedDefaultMember = config.selectedMembers[OroConstants.groupDefault] ?? OroConstants.groupAuto
        if let sharedSnap = stateCoordinator.readStatusSnapshot(), sharedSnap.processFootprintBytes > 0 {
            coreStatus = CoreStatusSnapshot(
                mode: sharedSnap.outboundMode.clashModeName,
                selectedDefault: sharedSnap.selectedDefault.isEmpty ? nil : sharedSnap.selectedDefault,
                memory: MemoryStatsSnapshot(processFootprint: sharedSnap.processFootprintBytes)
            )
            if !sharedSnap.selectedDefault.isEmpty {
                resolvedDefaultNode = sharedSnap.selectedDefault
            }
        }
        refreshCrashWarning()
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

    var isTCPFallbackActive: Bool {
        guard let primary = coreStatus.primaryTsubasaTelemetry else { return false }
        return primary.activeTransport == "tcp" || primary.activeTransport == "tcp_tls"
    }

    var currentSelectedDefaultOutbound: String {
        if isTunnelActive, !resolvedDefaultNode.isEmpty {
            return resolvedDefaultNode
        }
        return selectedDefaultMember
    }

    func bootstrapIfNeeded() async {
        guard !didBootstrap else { return }
        didBootstrap = true
        appLogStore.pruneExpiredAndExcess()

        let status = try? await tunnelClient.loadExistingManager()
        if let status {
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
            refreshCrashWarning()
            Task {
                if let status = try? await tunnelClient.loadExistingManager() {
                    handleNEStatusChange(status)
                }
                if isTunnelActive {
                    connectedSince = tunnelClient.connectedDate ?? connectedSince
                    startPollingIfNeeded()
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
            lastErrorMessage = "请先在“节点”页导入订阅或添加 tsubasa:// 节点"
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
            let currentStatus = tunnelClient.currentStatus
            let effectiveStatus: NEVPNStatus =
                (currentStatus == .invalid || currentStatus == .disconnected) ? .connecting : currentStatus
            handleNEStatusChange(effectiveStatus)
            hasPendingConfigChanges = false
            try? configStore.markLastGood(config)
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

    func disconnect() async {
        lifecycleState = .disconnecting
        stopPolling()
        await tunnelClient.stopAndWait()
        resetTrafficTrackers()
        lastLogSeq = 0
        resolvedDefaultNode = ""
        hasPendingConfigChanges = false
        lifecycleState = .disconnected
        recordAppLog(level: "info", event: "disconnect_requested", message: "用户主动断开隧道")
    }

    func reconnectToApplyChanges() async {
        guard !isTransitioning else { return }
        if isTunnelActive {
            await disconnect()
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
            connectedSince = tunnelClient.connectedDate ?? connectedSince ?? Date()
            lifecycleState = coreStatus.primaryTsubasaTelemetry?.isDegraded == true ? .degraded : .connected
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
            resolvedDefaultNode = ""
            stopPolling()
            resetTrafficTrackers()
            lastLogSeq = 0
            syncSelectedDefaultMember()
            refreshCrashWarning()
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
                    } else {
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

    func resetTrafficTrackers() {
        lastUploadBytes = nil
        lastDownloadBytes = nil
        lastSampleTime = nil
    }

    func pollStatusOnce() async {
        guard isTunnelActive else { return }
        do {
            let reply = try await tunnelClient.sendMessage(.status)
            guard let json = reply.payloadJSON, let data = json.data(using: .utf8) else { return }
            let snapshot = try decoder.decode(CoreStatusSnapshot.self, from: data)
            if coreStatus != snapshot {
                coreStatus = snapshot
            }
            let nextState: ConnectionLifecycleState =
                snapshot.primaryTsubasaTelemetry?.isDegraded == true ? .degraded : .connected
            if lifecycleState != nextState {
                lifecycleState = nextState
            }
            if let selected = snapshot.selectedDefault, !selected.isEmpty, resolvedDefaultNode != selected {
                resolvedDefaultNode = selected
            }
            recordTrafficSample(uploadTotal: snapshot.uploadTotal, downloadTotal: snapshot.downloadTotal)
        } catch {
            // Transient IPC timeouts during interface handoff are tolerated without tearing down state.
        }
    }

    func refreshGroups() async {
        guard isTunnelActive else { return }
        do {
            let reply = try await tunnelClient.sendMessage(.groups)
            guard let json = reply.payloadJSON, let data = json.data(using: .utf8) else { return }
            let envelope = try decoder.decode(GroupsSnapshotEnvelope.self, from: data)
            if groups != envelope.groups {
                groups = envelope.groups
            }
            if let defNow = envelope.groups.first(where: { $0.tag == OroConstants.groupDefault })?.now,
               !defNow.isEmpty,
               selectedDefaultMember != defNow
            {
                selectedDefaultMember = defNow
            }
            for grp in envelope.groups {
                if let delays = grp.delays {
                    for (tag, ms) in delays where nodeDelays[tag] != Int(ms) {
                        nodeDelays[tag] = Int(ms)
                    }
                }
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
            if connections != parsed {
                connections = parsed
            }
        } catch {
            recordAppLog(level: "warn", event: "refresh_connections_failed", message: error.localizedDescription)
        }
    }

    func refreshLogsIncremental() async {
        guard isTunnelActive else { return }
        do {
            let reply = try await tunnelClient.sendMessage(.logs(sinceSeq: lastLogSeq, limit: 150))
            if let incoming = reply.logs, !incoming.isEmpty {
                if let newest = incoming.last?.seq {
                    lastLogSeq = max(lastLogSeq, newest)
                }
                logs.append(contentsOf: incoming)
                if logs.count > 500 {
                    logs.removeFirst(logs.count - 500)
                }
            }
        } catch {
            recordAppLog(level: "warn", event: "refresh_logs_failed", message: error.localizedDescription)
        }
    }

    private func recordTrafficSample(uploadTotal: Int64, downloadTotal: Int64) {
        let now = Date()
        if let prevUp = lastUploadBytes, let prevDn = lastDownloadBytes, let prevTime = lastSampleTime {
            let dt = max(0.2, now.timeIntervalSince(prevTime))
            let upRate = Double(max(0, uploadTotal - prevUp)) / dt
            let dnRate = Double(max(0, downloadTotal - prevDn)) / dt
            trafficSamples.append(
                TrafficSample(timestamp: now, uploadBytesPerSec: upRate, downloadBytesPerSec: dnRate)
            )
            if trafficSamples.count > 60 {
                trafficSamples.removeFirst(trafficSamples.count - 60)
            }
        }
        lastUploadBytes = uploadTotal
        lastDownloadBytes = downloadTotal
        lastSampleTime = now
    }
}
