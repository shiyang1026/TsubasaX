import AppKit
import Foundation
import Network
import Observation
import TsubasaXCoreBridge
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

struct MacActionBanner: Identifiable, Equatable {
    enum Kind: Equatable {
        case adminPrivilegeRequired
        case moveToApplicationsRequired
        case daemonVersionMismatch
        case forceSwitchOutbound(groupTag: String, memberTag: String)
        case generalError
    }

    let id = UUID()
    let kind: Kind
    let style: NoticeBannerStyle
    let title: String
    let detail: String
    let actionTitle: String?
}

@Observable
@MainActor
final class MacAppState {
    let paths: MacAppPaths
    let secretStore: DesktopSecretFileStore
    let ssotRuntime: any CoreRuntimeProvider
    let offlineProbeRunner: EphemeralDelayProbeRunner
    let rollingLogStore: TsubasaXRollingLogStore
    let rulesetStore: RulesetStore
    let helperManager: HelperLifecycleManager
    let telemetryStore = MacTelemetryStore()
    let connectionsStore = MacConnectionsStore()
    let logStore = MacLogStore()

    var config: AppConfig
    var activeTab: MacNavigationTab = .overview {
        didSet { reconcileLiveSubscriptions() }
    }

    var effectiveLocale: Locale {
        if let id = config.settings.language.localeIdentifier {
            return Locale(identifier: id)
        }
        return .autoupdatingCurrent
    }

    var lifecycleState: ConnectionLifecycleState = .disconnected
    var isTransitioning = false
    var helperMode: HelperRunMode = .userMode
    var daemonState: HelperDaemonState = .notInstalled
    var helperStatus: HelperStatus?
    var resolvedMixedAddr = "127.0.0.1:7890"
    var connectedSince: Date?
    var lastSession: LastSessionSummary?

    var groups: [GroupSnapshotInfo] = []
    var nodeDelays: [String: Int?] = [:]
    var testingNodes: Set<String> = []
    var rulesets: [CoreRulesetRecord] = []
    var customRulesetErrors: [String: String] = [:]
    var isRefreshingSubscriptions = false
    var isUpdatingRulesets = false
    var isTestingAllNodes = false
    var serviceProbeResults: [ServiceProbeResult] = DesktopServiceProbe.initialResults()
    var isProbingServices = false

    var meshStatus: MeshControlStatus?
    var meshNodeThings: [String: [MeshNodeThing]] = [:]
    var loadingMeshThingsNode: String?
    var meshRemoteSnapshots: [String: MeshRemoteNodeSnapshot] = [:]
    var loadingMeshRemoteNode: String?
    var switchingMeshRemoteNode: String?
    var isRefreshingMesh = false
    var selectedMeshNodeID: String?
    var isMeshInspectorPresented = true

    var toast: TsubasaXToastItem?
    var actionBanner: MacActionBanner?

    var isMainWindowVisible = true {
        didSet {
            if oldValue != isMainWindowVisible {
                reconcileLiveSubscriptions()
            }
        }
    }

    var isMenuBarPopoverOpen = false {
        didSet {
            if oldValue != isMenuBarPopoverOpen {
                reconcileLiveSubscriptions()
            }
        }
    }

    var isSystemAsleep = false {
        didSet {
            if oldValue != isSystemAsleep {
                reconcileLiveSubscriptions()
            }
        }
    }

    var isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled {
        didSet {
            if oldValue != isLowPowerMode {
                reconcileLiveSubscriptions()
            }
        }
    }

    let updater: SparkleUpdaterController
    var controlClient: ControlAPIClient?
    var currentPlan: MacSubscriptionPlan = .idle

    var trafficStreamTask: Task<Void, Never>?
    var logStreamTask: Task<Void, Never>?
    var connectionsPollTask: Task<Void, Never>?
    var telemetryPollTask: Task<Void, Never>?
    var groupsPollTask: Task<Void, Never>?
    var meshPollTask: Task<Void, Never>?
    var toastDismissTask: Task<Void, Never>?
    var credentialRefreshTask: Task<Void, Never>?
    var subscriptionRefreshTask: Task<Void, Never>?
    var postStartSyncTask: Task<Void, Never>?
    var nodeSecretsRevision: UInt64 = 0
    var cachedRenderedCoreConfig: CachedRenderedCoreConfig?
    var subscriptionLastAttemptAt: [UUID: Date] = [:]
    var shutdownTask: Task<Void, Never>?
    var pathMonitor: NWPathMonitor?
    var lowPowerObserver: NSObjectProtocol?
    var lastNetworkSignature: String?

    init(
        paths: MacAppPaths = .resolve(),
        secretStore: DesktopSecretFileStore? = nil,
        ssotRuntime: (any CoreRuntimeProvider)? = nil
    ) {
        self.paths = paths
        self.secretStore = secretStore ?? DesktopSecretFileStore(fileURL: paths.secretsURL)
        let resolvedRuntime = ssotRuntime ?? CoreCLISSOTRuntime(executableURL: paths.bundledCoreURL)
        self.ssotRuntime = resolvedRuntime
        offlineProbeRunner = EphemeralDelayProbeRunner(
            coreExecutableURL: paths.bundledCoreURL,
            tempDirectory: paths.tempDirectory,
            ssotRuntime: resolvedRuntime
        )
        paths.ensureDirectoriesExist()

        rollingLogStore = TsubasaXRollingLogStore(directory: paths.logsDirectory)
        rulesetStore = RulesetStore(directory: paths.rulesetsDirectory)
        helperManager = HelperLifecycleManager(paths: paths)

        let loaded = Self.loadConfig(from: paths)
        config = loaded
        resolvedMixedAddr = "127.0.0.1:\(loaded.settings.desktopNetwork.mixedPort)"
        daemonState = helperManager.queryDaemonState()
        logStore.diskUsageBytes = rollingLogStore.totalStorageBytes()

        updater = SparkleUpdaterController(
            autoCheck: loaded.settings.desktopPreferences.autoCheckUpdates,
            autoDownload: loaded.settings.desktopPreferences.autoDownloadUpdates
        )
        updater.onBeforeInstallUpdate = { [weak self] in
            await self?.prepareForAppUpdate()
        }
        updater.onBeforeOpenDMGInstaller = { [weak self] in
            guard let self, isActive else { return }
            await stopProxy()
        }

        observeLowPowerMode()
        startNetworkPathMonitoring()
        rollingLogStore.pruneExpiredAndExcess()
    }
}

extension MacAppState {
    var isActive: Bool {
        lifecycleState == .connected || lifecycleState == .degraded
    }

    var activeInboundMode: DesktopInboundMode {
        if isActive, let status = helperStatus {
            return status.inboundMode.desktopMode
        }
        return config.settings.desktopNetwork.inboundMode
    }

    var activeOutboundMode: OutboundMode {
        config.settings.outboundMode
    }

    var resolvedDefaultNodeName: String {
        if let defaultGroup = groups.first(where: { $0.tag == TsubasaXConstants.groupDefault }) {
            var current = defaultGroup.now
            var visited: Set<String> = [current]
            while let nested = groups.first(where: { $0.tag == current }),
                  !nested.now.isEmpty,
                  visited.insert(nested.now).inserted
            {
                current = nested.now
            }
            return OutboundDisplayName.logicalTag(for: current)
        }
        let fallback = config.selectedMembers[TsubasaXConstants.groupDefault]
            ?? config.activeNodes.first?.name
            ?? TsubasaXConstants.outboundDirect
        return OutboundDisplayName.logicalTag(for: fallback)
    }

    var defaultGroupSelectedLabel: String {
        let raw = groups.first(where: { $0.tag == TsubasaXConstants.groupDefault })?.now
            ?? config.selectedMembers[TsubasaXConstants.groupDefault]
            ?? (config.hasActiveNodes ? TsubasaXConstants.groupAuto : TsubasaXConstants.outboundDirect)
        return OutboundDisplayName.logicalTag(for: raw)
    }

    var channelIndicator: TsubasaXChannelIndicator? {
        TsubasaXChannelIndicator(telemetry: telemetryStore.tsubasaTelemetry)
    }

    var isTCPFallback: Bool {
        channelIndicator == .tcpFallback
    }

    var fakeTCPActiveNodeNames: [String] {
        MacFakeTCPRequirement.fakeTCPNodes(in: config.activeNodes).map(\.name)
    }

    var shouldShowFakeTCPPrivilegeBanner: Bool {
        MacFakeTCPRequirement.shouldShowPrivilegedServiceBanner(
            activeNodes: config.activeNodes,
            helperMode: helperMode,
            daemonState: daemonState,
            isActive: isActive
        )
    }

    var appShortVersion: String {
        AppBundleVersion.shortVersion()
    }

    var appVersionString: String {
        AppBundleVersion.displayVersion()
    }

    func bootstrapOnLaunch() async {
        daemonState = helperManager.queryDaemonState()
        config.settings.desktopPreferences.launchAtLogin = helperManager.isLaunchAtLoginEnabled()

        if let conn = await helperManager.probeExistingHelperIfAvailable() {
            helperMode = conn.mode
            if helperManager.checkDaemonVersionMismatch(handshake: conn.handshake) {
                actionBanner = MacActionBanner(
                    kind: .daemonVersionMismatch,
                    style: .warning,
                    title: "系统特权服务需要更新",
                    detail: "已安装的系统服务与当前客户端组件不一致，建议立即更新。",
                    actionTitle: AppStrings.text(.macDaemonActionUpdate, language: config.settings.language)
                )
            }
            await syncFromHelperStatus(client: conn.client)
        } else if daemonState == .needsUpdate {
            actionBanner = MacActionBanner(
                kind: .daemonVersionMismatch,
                style: .warning,
                title: "系统特权服务需要更新",
                detail: "已安装的系统服务与当前客户端组件不一致，建议立即更新。",
                actionTitle: AppStrings.text(.macDaemonActionUpdate, language: config.settings.language)
            )
        }
        scheduleSubscriptionAutoRefresh()
    }

    func persistConfig() {
        do {
            try AtomicFileStore.encodeAndWriteAtomic(config, to: paths.configURL)
        } catch {
            recordAppLog(level: "error", message: "保存配置失败：\(error.localizedDescription)")
        }
    }

    func showToast(_ message: String, style: TsubasaXToastStyle = .info) {
        toastDismissTask?.cancel()
        toast = TsubasaXToastItem(style: style, message: message)
        toastDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3.2))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    func dismissToast() {
        toastDismissTask?.cancel()
        toast = nil
    }

    func recordAppLog(level: String, message: String, event: String = "app_event") {
        let safeMsg = TsubasaXLogging.redactText(message)
        logStore.appendAppEvent(level: level, message: safeMsg)
        let normalizedLevel = switch level.lowercased() {
        case "error", "fatal": "error"
        case "warn", "warning": "warn"
        case "debug": "debug"
        default: "info"
        }
        rollingLogStore.append(
            TsubasaXLogEntry(level: normalizedLevel, component: "tsubasax-macos", event: event, message: safeMsg)
        )
        logStore.diskUsageBytes = rollingLogStore.totalStorageBytes()
    }

    private func observeLowPowerMode() {
        lowPowerObserver = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
            }
        }
    }

    private func startNetworkPathMonitoring() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let interfaces = path.availableInterfaces.map { "\($0.name):\($0.type)" }.sorted().joined(separator: ",")
            let signature = "\(path.status)-\(interfaces)"
            Task { @MainActor [weak self] in
                await self?.handleNetworkPathSignatureChanged(signature, satisfied: path.status == .satisfied)
            }
        }
        monitor.start(queue: DispatchQueue(label: "io.github.shiyang1026.tsubasax.pathmonitor", qos: .utility))
        pathMonitor = monitor
    }

    private static func loadConfig(from paths: MacAppPaths) -> AppConfig {
        if let decoded = try? AtomicFileStore.readAndDecode(AppConfig.self, from: paths.configURL) {
            let (migrated, didMigrate) = decoded.migrated()
            if didMigrate {
                try? AtomicFileStore.encodeAndWriteAtomic(migrated, to: paths.configURL)
            }
            return migrated
        }
        if let fallback = try? AtomicFileStore.readAndDecode(AppConfig.self, from: paths.lastGoodConfigURL) {
            return fallback.migrated().config
        }
        return AppConfig()
    }
}

extension MacAppState {
    func presentError(
        _ error: Error,
        context: String? = nil,
        requestedMode: DesktopInboundMode? = nil
    ) {
        let isAuthCancelled = if let helperErr = error as? HelperLifecycleError,
                                 case .authorizationCancelled = helperErr
        {
            true
        } else {
            false
        }
        recordAppLog(level: isAuthCancelled ? "info" : "error", message: error.localizedDescription)
        let disposition = MacErrorPresenter.classify(
            error,
            context: context,
            requestedMode: requestedMode,
            language: config.settings.language
        )
        switch disposition {
        case let .toast(style, message):
            showToast(message, style: style)
        case let .floatingAction(banner):
            actionBanner = banner
        }
    }

    func collectAllManualNodeSecrets() -> [UUID: NodeSecretCredentials] {
        var secrets: [UUID: NodeSecretCredentials] = [:]
        for node in config.nodes where node.subscriptionID == nil {
            let pass = secretStore.getSecret(account: TsubasaXKeychainStore.nodePasswordAccount(nodeID: node.id)) ?? ""
            let via = secretStore.getSecret(
                account: TsubasaXKeychainStore.nodeViaPasswordAccount(nodeID: node.id)
            ) ?? ""
            if !pass.isEmpty || !via.isEmpty {
                secrets[node.id] = NodeSecretCredentials(password: pass, viaPassword: via)
            }
        }
        return secrets
    }

    func collectActiveNodeSecrets() -> (secrets: [UUID: NodeSecretCredentials], missingNodes: [String]) {
        var secrets: [UUID: NodeSecretCredentials] = [:]
        var missingNodes: [String] = []
        for node in config.activeNodes {
            let pass = secretStore.getSecret(account: TsubasaXKeychainStore.nodePasswordAccount(nodeID: node.id)) ?? ""
            let via = secretStore.getSecret(account: TsubasaXKeychainStore.nodeViaPasswordAccount(
                nodeID: node.id
            )) ?? ""
            if pass.isEmpty, node.derivedPSK.isEmpty {
                missingNodes.append(node.name)
            }
            if !pass.isEmpty || !via.isEmpty {
                secrets[node.id] = NodeSecretCredentials(password: pass, viaPassword: via)
            }
        }
        return (secrets, missingNodes)
    }

    func bumpNodeSecretsRevision() {
        nodeSecretsRevision &+= 1
        cachedRenderedCoreConfig = nil
    }

    func renderCoreBaseConfigFile(forPrivilegedDaemon: Bool) throws -> URL {
        paths.ensureDirectoriesExist()
        // Keep root daemon cache.db inside helper's root-owned workdir so dropping back to
        // unprivileged user-mode never encounters root-owned cache files under ~/Library/Caches.
        let cachePath = forPrivilegedDaemon ? "cache.db" : paths.userCacheDBURL.path
        let fingerprint = RuntimeProfileFingerprint.macOSFingerprint(
            config: config,
            nodeSecretsRevision: nodeSecretsRevision,
            forPrivilegedDaemon: forPrivilegedDaemon,
            cacheFilePath: cachePath,
            meshStateDirectory: paths.meshStateDirectory.path
        )
        let configData: Data
        if let cached = cachedRenderedCoreConfig,
           cached.fingerprint == fingerprint,
           cached.forPrivilegedDaemon == forPrivilegedDaemon
        {
            configData = cached.jsonData
        } else {
            let collected = collectActiveNodeSecrets()
            if !collected.missingNodes.isEmpty {
                throw MacConfigValidationError.missingNodeCredentials(collected.missingNodes)
            }
            let rendered = try CoreSSOTBridge.generateProfile(
                config: config,
                options: ProfileRenderOptions(
                    isIOS: false,
                    cacheFilePath: cachePath,
                    rulesetDirectory: nil,
                    meshStateDirectory: paths.meshStateDirectory.path,
                    nodeSecrets: collected.secrets
                ),
                runtime: ssotRuntime
            )
            configData = Data(rendered.json.utf8)
            cachedRenderedCoreConfig = CachedRenderedCoreConfig(
                fingerprint: fingerprint,
                forPrivilegedDaemon: forPrivilegedDaemon,
                jsonData: configData
            )
        }
        try AtomicFileStore.writeAtomic(configData, to: paths.coreBaseConfigURL)
        try? FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: paths.coreBaseConfigURL.path
        )
        return paths.coreBaseConfigURL
    }

    func cleanupRenderedCoreBaseConfig() {
        try? FileManager.default.removeItem(at: paths.coreBaseConfigURL)
    }

    func desiredIPCInboundMode(override: DesktopInboundMode? = nil) -> IPCInboundMode {
        let target = override ?? config.settings.desktopNetwork.inboundMode
        let net = config.settings.desktopNetwork
        switch target {
        case .off:
            return .off
        case .systemProxy:
            let port = net.mixedPort > 0 ? net.mixedPort : 7890
            return .systemProxy(
                listenAddr: "127.0.0.1:\(port)",
                bypassList: net.systemProxyBypassDomains
            )
        case .tun:
            return .tun(
                interfaceName: net.tunInterfaceName.isEmpty ? "utun" : net.tunInterfaceName,
                mtu: max(576, net.tunMTU),
                strictRoute: net.tunStrictRoute,
                ipv6: config.settings.dns.enableIPv6
            )
        }
    }
}
