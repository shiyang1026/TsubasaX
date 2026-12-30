import Foundation
import NetworkExtension
import TsubasaXShared

extension AppState {
    func handleNEStatusChange(_ neStatus: NEVPNStatus, fromSystemNotification: Bool = true) {
        let wasActiveOrConnecting = isTunnelActive || lifecycleState == .connecting
            || lifecycleState == .authorizing || lifecycleState == .recovering
        switch neStatus {
        case .connected:
            clearInitialConnectGraceWindow()
            vpnPermissionDenied = false
            lastErrorMessage = nil
            hasConfiguredVPNProfile = true
            refreshCrashHistory()
            try? configStore.markLastGood(config)
            connectedSince = tunnelClient.connectedDate ?? connectedSince ?? Date()
            lifecycleState = (!isDirectPath && telemetry.linkHealth.isDegraded) ? .degraded : .connected
            emitHapticIfNeeded(lifecycleState: lifecycleState, didFail: false)
            if isForeground {
                startPollingIfNeeded()
                Task { await refreshGroups() }
                if config.settings.mesh.enabled {
                    Task { await refreshMeshStatus(silent: true) }
                }
            }
            if !isAppInitiatedConnect, !isAppInitiatedDisconnect, !isReconnectingToApplyChanges {
                Task { await reconcileSystemOnDemandIfNeeded() }
            }
        case .connecting:
            if fromSystemNotification {
                clearInitialConnectGraceWindow()
            }
            if lifecycleState != .authorizing {
                lifecycleState = .connecting
            }
            if !isAppInitiatedConnect, !isAppInitiatedDisconnect, !isReconnectingToApplyChanges {
                Task { await reconcileSystemOnDemandIfNeeded() }
            }
        case .reasserting:
            clearInitialConnectGraceWindow()
            lifecycleState = .recovering
            telemetry.pauseDeltaSampling()
            if !isAppInitiatedConnect, !isAppInitiatedDisconnect, !isReconnectingToApplyChanges {
                Task { await reconcileSystemOnDemandIfNeeded() }
            }
        case .disconnecting:
            clearInitialConnectGraceWindow()
            telemetry.captureSessionSummaryIfNeeded(startedAt: connectedSince)
            lifecycleState = .disconnecting
            stopPolling()
        case .disconnected, .invalid:
            guard !isConfiguringVPNPreferences else { return }
            if let pendingAt = awaitingInitialNEConnectingSince,
               Date().timeIntervalSince(pendingAt) < 1.8
            {
                return
            }
            clearInitialConnectGraceWindow()
            telemetry.captureSessionSummaryIfNeeded(startedAt: connectedSince)
            lifecycleState = .disconnected
            connectedSince = nil
            stopPolling()
            telemetry.resetForDisconnect()
            syncSelectedDefaultMember()
            refreshCrashHistory()
            var didFail = false
            if wasActiveOrConnecting,
               let snapErr = stateCoordinator.readStatusSnapshot()?.lastError,
               !snapErr.isEmpty
            {
                lastErrorMessage = snapErr
                didFail = true
            }
            emitHapticIfNeeded(lifecycleState: .disconnected, didFail: didFail)
            loadPersistedLogsIfEmpty(forceReload: true)
            if !isAppInitiatedDisconnect, !isReconnectingToApplyChanges {
                Task { await reconcileSystemOnDemandIfNeeded() }
            }
        @unknown default:
            lifecycleState = .disconnected
            connectedSince = nil
            stopPolling()
        }
    }

    func clearInitialConnectGraceWindow() {
        connectReconcileTask?.cancel()
        connectReconcileTask = nil
        awaitingInitialNEConnectingSince = nil
    }

    func scheduleInitialConnectReconcile() {
        connectReconcileTask?.cancel()
        connectReconcileTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, !Task.isCancelled, awaitingInitialNEConnectingSince != nil else { return }
            awaitingInitialNEConnectingSince = nil
            let status = tunnelClient.currentStatus
            if status == .disconnected || status == .invalid {
                handleNEStatusChange(status)
            }
        }
    }

    func setOnDemandEnabled(_ enabled: Bool) async {
        config.settings.mobileNetwork.onDemandEnabled = enabled
        saveConfig(requiresReconnect: false)
        if enabled {
            stateCoordinator.consumeCleanStopMarker()
        }
        do {
            try await tunnelClient.syncOnDemandPreference(enabled)
            recordAppLog(
                level: "info",
                event: "on_demand_updated",
                message: enabled ? "已开启按需自动连接并同步至系统 VPN 配置" : "已关闭按需自动连接并同步至系统 VPN 配置",
                context: ["enabled": "\(enabled)"]
            )
        } catch {
            recordAppLog(
                level: "warn",
                event: "on_demand_sync_failed",
                message: "同步系统按需连接配置失败：\(error.localizedDescription)",
                context: ["enabled": "\(enabled)"]
            )
            if isTunnelActive {
                hasPendingConfigChanges = true
            }
        }
    }

    func reconcileSystemOnDemandIfNeeded() async {
        guard !isConfiguringVPNPreferences,
              !isAppInitiatedConnect,
              !isAppInitiatedDisconnect,
              !isReconnectingToApplyChanges
        else {
            return
        }
        let systemOnDemand = await tunnelClient.refreshSystemOnDemandState()
        let input = TunnelOnDemandEvaluationInput(
            userPreferenceEnabled: config.settings.mobileNetwork.onDemandEnabled,
            systemOnDemandEnabled: systemOnDemand,
            sentinel: stateCoordinator.readExtensionSentinel(),
            crashHistory: crashHistory,
            isAppInitiatedConnect: isAppInitiatedConnect,
            isAppInitiatedDisconnect: isAppInitiatedDisconnect,
            isAppReconnecting: isReconnectingToApplyChanges
        )
        guard let reason = TunnelOnDemandCoordinator.disarmReason(for: input) else {
            return
        }
        let shouldStopReconnecting = reason != .preferenceDisabledMismatch
        await tunnelClient.disarmOnDemandAndStopIfNeeded(stopIfReconnecting: shouldStopReconnecting)
        if reason == .externalUserInitiatedStop {
            stateCoordinator.consumeCleanStopMarker()
        }
        let reasonLabel = switch reason {
        case .crashLoopCircuitTripped: "crash_loop_circuit_tripped"
        case .externalUserInitiatedStop: "external_user_initiated_stop"
        case .preferenceDisabledMismatch: "preference_disabled_mismatch"
        }
        recordAppLog(
            level: "info",
            event: "on_demand_disarmed",
            message: "已自动解除系统按需连接规则，防止异常或手动断开后反复重连",
            context: ["reason": reasonLabel]
        )
    }

    func emitHapticIfNeeded(lifecycleState: ConnectionLifecycleState, didFail: Bool) {
        if let outcome = outcomeTracker.resolve(lifecycleState: lifecycleState, didFail: didFail) {
            lastHapticEvent = TunnelHapticEvent(outcome: outcome)
        }
    }

    func startPollingIfNeeded() {
        guard isForeground, isTunnelActive, pollingTask == nil else { return }
        pollingGeneration &+= 1
        let activeGeneration = pollingGeneration
        pollingTask = Task { [weak self] in
            defer {
                if let self, pollingGeneration == activeGeneration {
                    pollingTask = nil
                }
            }
            while let self, !Task.isCancelled, isForeground, isTunnelActive {
                await pollStatusOnce()
                guard !Task.isCancelled else { break }
                if selectedTab == .observability {
                    switch observabilitySegment {
                    case .connections:
                        await refreshConnections()
                    case .dns:
                        await refreshDNSDecisions()
                    case .logs:
                        await refreshLogsIncremental()
                    }
                }
                guard !Task.isCancelled else { break }
                let intervalMS = TelemetryPollingCadence.intervalMilliseconds(
                    isLiveTelemetryVisible: selectedTab == .home || selectedTab == .observability,
                    isLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled
                )
                try? await Task.sleep(for: .milliseconds(intervalMS))
            }
        }
    }

    func restartPollingImmediately() {
        stopPolling()
        startPollingIfNeeded()
    }

    func stopPolling() {
        pollingGeneration &+= 1
        pollingTask?.cancel()
        pollingTask = nil
    }

    func pollStatusOnce() async {
        guard isTunnelActive else { return }
        do {
            let reply = try await tunnelClient.sendMessage(.status)
            guard !Task.isCancelled, let json = reply.payloadJSON, let data = json.data(using: .utf8) else { return }
            let snapshot = try decoder.decode(CoreStatusSnapshot.self, from: data)
            telemetry.applyStatusSnapshot(snapshot)
            let nextState: ConnectionLifecycleState =
                (!isDirectPath && telemetry.linkHealth.isDegraded) ? .degraded : .connected
            if lifecycleState != nextState {
                lifecycleState = nextState
            }
            syncWidgetSnapshot()
        } catch is CancellationError {
            return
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
            guard !Task.isCancelled, let json = reply.payloadJSON, let data = json.data(using: .utf8) else { return }
            let envelope = try decoder.decode(GroupsSnapshotEnvelope.self, from: data)
            if let defNow = telemetry.applyGroups(envelope.groups), selectedDefaultMember != defNow {
                selectedDefaultMember = defNow
            }
            syncWidgetSnapshot()
        } catch is CancellationError {
            return
        } catch {
            recordAppLog(level: "warn", event: "refresh_groups_failed", message: error.localizedDescription)
        }
    }

    func refreshConnections() async {
        guard isTunnelActive else { return }
        do {
            let reply = try await tunnelClient.sendMessage(.connections(limit: 200))
            guard !Task.isCancelled, let json = reply.payloadJSON, let data = json.data(using: .utf8) else { return }
            let parsed = try decoder.decode(ConnectionsSnapshotEnvelope.self, from: data)
            telemetry.applyConnections(parsed)
        } catch is CancellationError {
            return
        } catch {
            recordAppLog(level: "warn", event: "refresh_connections_failed", message: error.localizedDescription)
        }
    }

    func refreshLogsIncremental() async {
        guard isTunnelActive else { return }
        do {
            let reply = try await tunnelClient.sendMessage(.logs(sinceSeq: telemetry.lastLogSeq, limit: 150))
            guard !Task.isCancelled else { return }
            if let incoming = reply.logs {
                telemetry.appendLiveLogs(incoming)
            }
        } catch is CancellationError {
            return
        } catch {
            recordAppLog(level: "warn", event: "refresh_logs_failed", message: error.localizedDescription)
        }
    }

    func refreshDNSDecisions(limit: Int32 = 64) async {
        guard isTunnelActive else { return }
        do {
            let reply = try await tunnelClient.sendMessage(.dnsDecisions(limit: limit))
            guard !Task.isCancelled, let json = reply.payloadJSON, let data = json.data(using: .utf8) else { return }
            let parsed = try decoder.decode(DNSDecisionsSnapshot.self, from: data)
            telemetry.applyDNSDecisions(parsed)
        } catch is CancellationError {
            return
        } catch {
            recordAppLog(level: "warn", event: "refresh_dns_decisions_failed", message: error.localizedDescription)
        }
    }

    func tryRule(
        domain: String,
        ip: String = "",
        network: String = "tcp",
        port: Int32 = 443
    ) async throws -> RuleTryResult {
        guard isTunnelActive else {
            throw NSError(
                domain: "io.github.shiyang1026.tsubasax",
                code: 3010,
                userInfo: [NSLocalizedDescriptionKey: "请先开启隧道再执行实时规则试算"]
            )
        }
        let reply = try await tunnelClient.sendMessage(
            .tryRule(domain: domain, ip: ip, network: network, port: port)
        )
        guard let json = reply.payloadJSON, let data = json.data(using: .utf8) else {
            throw NSError(
                domain: "io.github.shiyang1026.tsubasax",
                code: 3011,
                userInfo: [NSLocalizedDescriptionKey: "核心未返回规则试算结果"]
            )
        }
        return try decoder.decode(RuleTryResult.self, from: data)
    }

    @discardableResult
    func closeConnectionsMatching(kind: RuleMatcherKind, pattern: String) async -> Int {
        guard isTunnelActive else { return 0 }
        let matcher = ConnectionRuleMatcher.from(kind: kind, pattern: pattern)
        guard let encoded = try? JSONEncoder().encode(matcher),
              let matcherJSON = String(data: encoded, encoding: .utf8)
        else {
            return 0
        }
        do {
            let reply = try await tunnelClient.sendMessage(.closeConnectionsByRule(matcherJSON: matcherJSON))
            guard let json = reply.payloadJSON, let data = json.data(using: .utf8) else {
                await refreshConnections()
                return 0
            }
            let result = try decoder.decode(CloseConnectionsByRuleResponse.self, from: data)
            if result.closed > 0 {
                recordAppLog(
                    level: "info",
                    event: "connections_closed_by_rule",
                    message: "新建/修改规则后已断开匹配存量连接",
                    context: ["kind": kind.rawValue, "closed": "\(result.closed)"]
                )
            }
            await refreshConnections()
            return result.closed
        } catch {
            recordAppLog(
                level: "warn",
                event: "close_connections_by_rule_failed",
                message: error.localizedDescription
            )
            return 0
        }
    }
}
