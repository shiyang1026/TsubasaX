import Foundation
import TsubasaXDesktopCore
import TsubasaXShared

extension MacAppState {
    func reconcileLiveSubscriptions() {
        let visibility = MacPollingVisibility(
            isCoreRunning: isActive && controlClient != nil,
            isMainWindowVisible: isMainWindowVisible,
            activeTab: activeTab,
            isMenuBarPopoverOpen: isMenuBarPopoverOpen,
            showMenuBarSpeed: config.settings.desktopPreferences.showMenuBarSpeed,
            isLowPowerMode: isLowPowerMode,
            isSystemAsleep: isSystemAsleep
        )
        let nextPlan = MacPollingCoordinator.plan(for: visibility)
        guard nextPlan != currentPlan else { return }
        let oldPlan = currentPlan
        currentPlan = nextPlan

        reconcileTrafficStream(wasOn: oldPlan.connectTrafficStream, isOn: nextPlan.connectTrafficStream)
        reconcileLogStream(wasOn: oldPlan.connectLogStream, isOn: nextPlan.connectLogStream)
        reconcileConnectionsPoll(
            oldInterval: oldPlan.connectionsPollIntervalMS,
            newInterval: nextPlan.connectionsPollIntervalMS
        )
        reconcileTelemetryPoll(
            oldInterval: oldPlan.telemetryPollIntervalMS,
            newInterval: nextPlan.telemetryPollIntervalMS
        )
        reconcileGroupsPoll(
            oldInterval: oldPlan.groupsPollIntervalMS,
            newInterval: nextPlan.groupsPollIntervalMS
        )
        reconcileMeshPoll(
            oldInterval: oldPlan.meshPollIntervalMS,
            newInterval: nextPlan.meshPollIntervalMS
        )
    }

    func stopAllLiveSubscriptions() {
        currentPlan = .idle
        trafficStreamTask?.cancel()
        trafficStreamTask = nil
        logStreamTask?.cancel()
        logStreamTask = nil
        connectionsPollTask?.cancel()
        connectionsPollTask = nil
        telemetryPollTask?.cancel()
        telemetryPollTask = nil
        groupsPollTask?.cancel()
        groupsPollTask = nil
        meshPollTask?.cancel()
        meshPollTask = nil
    }

    func refreshOverviewSnapshotOnce() async {
        guard let client = controlClient else { return }
        let expectedCredentials = client.credentials
        let meshEnabled = config.settings.mesh.enabled

        async let historyTask = try? client.fetchTrafficHistory()
        async let groupsTask = try? client.fetchGroups()
        async let telemetryTask = try? client.fetchTsubasaTelemetry()
        async let connsTask = try? client.fetchConnections()
        async let rulesetsTask = try? client.fetchRulesets()
        async let meshTask: Void = refreshMeshOverviewIfEnabled(meshEnabled)

        let (history, fetchedGroups, telemetryList, conns, rs, _) = await (
            historyTask,
            groupsTask,
            telemetryTask,
            connsTask,
            rulesetsTask,
            meshTask
        )
        guard !Task.isCancelled, controlClient?.credentials == expectedCredentials else { return }

        if let history {
            telemetryStore.hydrate(from: history)
        }
        if let fetchedGroups {
            groups = fetchedGroups
        }
        if let telemetryList {
            applyTsubasaTelemetryList(telemetryList)
        }
        if let conns {
            telemetryStore.updateConnectionTotals(
                download: conns.downloadTotal,
                upload: conns.uploadTotal,
                activeCount: conns.connections.count
            )
            if activeTab == .connections {
                connectionsStore.apply(snapshot: conns)
            }
        }
        if let rs {
            rulesets = rs.rulesets
        }
    }

    private func refreshMeshOverviewIfEnabled(_ enabled: Bool) async {
        guard enabled else { return }
        await refreshMeshStatus(silent: true)
    }

    func refreshControlCredentialsAndOverview() async {
        let client: TsubasaXIPCClient? = if let active = helperManager.currentActiveClient() {
            active
        } else {
            await helperManager.probeExistingHelperIfAvailable()?.client
        }
        guard let client else { return }
        await syncFromHelperStatus(client: client)
    }

    private func reconcileTrafficStream(wasOn: Bool, isOn: Bool) {
        if !isOn {
            trafficStreamTask?.cancel()
            trafficStreamTask = nil
            return
        }
        if wasOn, trafficStreamTask != nil { return }
        trafficStreamTask?.cancel()
        trafficStreamTask = Task { [weak self] in
            guard let self else { return }
            await runTrafficStreamLoop()
        }
    }

    private func reconcileLogStream(wasOn: Bool, isOn: Bool) {
        if !isOn {
            logStreamTask?.cancel()
            logStreamTask = nil
            return
        }
        if wasOn, logStreamTask != nil { return }
        logStreamTask?.cancel()
        logStreamTask = Task { [weak self] in
            guard let self else { return }
            await runLogStreamLoop()
        }
    }

    private func reconcileConnectionsPoll(oldInterval: Int?, newInterval: Int?) {
        if oldInterval == newInterval, (newInterval == nil) == (connectionsPollTask == nil) {
            return
        }
        connectionsPollTask?.cancel()
        connectionsPollTask = nil
        guard let intervalMS = newInterval else { return }
        connectionsPollTask = Task { [weak self] in
            guard let self else { return }
            await runConnectionsPollLoop(intervalMS: intervalMS)
        }
    }

    private func reconcileTelemetryPoll(oldInterval: Int?, newInterval: Int?) {
        if oldInterval == newInterval, (newInterval == nil) == (telemetryPollTask == nil) {
            return
        }
        telemetryPollTask?.cancel()
        telemetryPollTask = nil
        guard let intervalMS = newInterval else { return }
        telemetryPollTask = Task { [weak self] in
            guard let self else { return }
            await runTelemetryPollLoop(intervalMS: intervalMS)
        }
    }

    private func reconcileGroupsPoll(oldInterval: Int?, newInterval: Int?) {
        if oldInterval == newInterval, (newInterval == nil) == (groupsPollTask == nil) {
            return
        }
        groupsPollTask?.cancel()
        groupsPollTask = nil
        guard let intervalMS = newInterval else { return }
        groupsPollTask = Task { [weak self] in
            guard let self else { return }
            await runGroupsPollLoop(intervalMS: intervalMS)
        }
    }

    private func reconcileMeshPoll(oldInterval: Int?, newInterval: Int?) {
        if oldInterval == newInterval, (newInterval == nil) == (meshPollTask == nil) {
            return
        }
        meshPollTask?.cancel()
        meshPollTask = nil
        guard let intervalMS = newInterval else { return }
        meshPollTask = Task { [weak self] in
            guard let self else { return }
            await runMeshPollLoop(intervalMS: intervalMS)
        }
    }

    private func runMeshPollLoop(intervalMS: Int) async {
        while !Task.isCancelled {
            if config.settings.mesh.enabled, controlClient != nil {
                await refreshMeshStatus(silent: true)
            }
            try? await Task.sleep(for: .milliseconds(intervalMS))
        }
    }

    private func runTrafficStreamLoop() async {
        // Hydrate the last 60 seconds immediately from core's lock-free ring buffer.
        if let client = controlClient, let history = try? await client.fetchTrafficHistory() {
            telemetryStore.hydrate(from: history)
        }

        while !Task.isCancelled {
            guard let client = controlClient else { break }
            do {
                for try await tick in client.streamTraffic() {
                    if Task.isCancelled { break }
                    telemetryStore.appendTrafficTick(tick)
                }
            } catch {
                if Task.isCancelled { break }
                try? await Task.sleep(for: .seconds(2))
                await refreshCredentialsIfUnauthorized(error)
            }
            if !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func runLogStreamLoop() async {
        while !Task.isCancelled {
            guard let client = controlClient else { break }
            let level = config.settings.logLevel.isEmpty ? "info" : config.settings.logLevel
            do {
                for try await event in client.streamLogs(level: level) {
                    if Task.isCancelled { break }
                    logStore.append(event: event)
                }
            } catch {
                if Task.isCancelled { break }
                try? await Task.sleep(for: .seconds(2))
                await refreshCredentialsIfUnauthorized(error)
            }
            if !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func runConnectionsPollLoop(intervalMS: Int) async {
        while !Task.isCancelled {
            if let client = controlClient {
                do {
                    let snap = try await client.fetchConnections()
                    telemetryStore.updateConnectionTotals(
                        download: snap.downloadTotal,
                        upload: snap.uploadTotal,
                        activeCount: snap.connections.count
                    )
                    if activeTab == .connections {
                        connectionsStore.apply(snapshot: snap)
                    }
                } catch {
                    await refreshCredentialsIfUnauthorized(error)
                }
            }
            try? await Task.sleep(for: .milliseconds(intervalMS))
        }
    }

    private func runTelemetryPollLoop(intervalMS: Int) async {
        while !Task.isCancelled {
            if let client = controlClient {
                do {
                    let list = try await client.fetchTsubasaTelemetry()
                    applyTsubasaTelemetryList(list)
                } catch {
                    await refreshCredentialsIfUnauthorized(error)
                }
            }
            try? await Task.sleep(for: .milliseconds(intervalMS))
        }
    }

    private func runGroupsPollLoop(intervalMS: Int) async {
        while !Task.isCancelled {
            if let client = controlClient {
                do {
                    groups = try await client.fetchGroups()
                } catch {
                    await refreshCredentialsIfUnauthorized(error)
                }
            }
            try? await Task.sleep(for: .milliseconds(intervalMS))
        }
    }

    private func applyTsubasaTelemetryList(_ list: [TsubasaOutboundTelemetry]) {
        let selectedTag = OutboundDisplayName.logicalTag(for: resolvedDefaultNodeName)
        let match = list.first(where: { OutboundDisplayName.logicalTag(for: $0.tag) == selectedTag })
            ?? list.first(where: { !$0.quiesced })
            ?? list.first
        telemetryStore.updateTsubasaTelemetry(match)
        if isActive {
            lifecycleState = telemetryStore.linkHealth.isDegraded ? .degraded : .connected
        }
    }

    private func refreshCredentialsIfUnauthorized(_ error: Error) async {
        let shouldResync: Bool = if let apiErr = error as? ControlAPIError {
            switch apiErr {
            case .httpStatus(401, _), .transport: true
            default: false
            }
        } else {
            error is URLError
        }
        guard shouldResync else { return }
        if let existing = credentialRefreshTask {
            await existing.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { credentialRefreshTask = nil }
            let client: TsubasaXIPCClient? = if let active = helperManager.currentActiveClient() {
                active
            } else {
                await helperManager.probeExistingHelperIfAvailable()?.client
            }
            guard let client else { return }
            if let creds = try? await client.getControlAPICredentials() {
                if controlClient?.credentials != creds {
                    controlClient = try? ControlAPIClient(credentials: creds)
                }
            } else {
                await syncFromHelperStatus(client: client)
            }
        }
        credentialRefreshTask = task
        await task.value
    }
}
