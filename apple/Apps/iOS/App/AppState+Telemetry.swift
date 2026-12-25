import Foundation
import NetworkExtension
import TsubasaXShared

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
            emitHapticIfNeeded(lifecycleState: lifecycleState, didFail: false)
            if isForeground {
                startPollingIfNeeded()
                Task { await refreshGroups() }
            }
        case .connecting:
            if lifecycleState != .authorizing {
                lifecycleState = .connecting
            }
        case .reasserting:
            lifecycleState = .recovering
            telemetry.pauseDeltaSampling()
        case .disconnecting:
            telemetry.captureSessionSummaryIfNeeded(startedAt: connectedSince)
            lifecycleState = .disconnecting
            stopPolling()
        case .disconnected, .invalid:
            guard !isConfiguringVPNPreferences else { return }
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
        @unknown default:
            lifecycleState = .disconnected
            connectedSince = nil
            stopPolling()
        }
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
                    if observabilitySegment == .connections {
                        await refreshConnections()
                    } else if observabilitySegment == .logs {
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
}
