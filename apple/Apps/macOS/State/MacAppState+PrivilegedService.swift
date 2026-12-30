import Foundation
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

extension MacAppState {
    func handleBannerAction() async {
        guard let banner = actionBanner else { return }
        switch banner.kind {
        case .adminPrivilegeRequired:
            await enablePrivilegedServiceAndRetry()
        case .moveToApplicationsRequired:
            actionBanner = nil
            MoveToApplicationsPrompt.promptAndMoveNow()
        case .daemonVersionMismatch:
            await updatePrivilegedDaemonVersion()
        case let .forceSwitchOutbound(groupTag, memberTag):
            actionBanner = nil
            recordAppLog(
                level: "info",
                message: "用户确认强制切换出口（group=\(groupTag)，target=\(memberTag)）",
                event: "selector_switch_force_requested"
            )
            await selectGroupMember(groupTag: groupTag, memberTag: memberTag, force: true)
        case .generalError:
            actionBanner = nil
        }
    }

    func enablePrivilegedServiceAndRetry() async {
        guard !isTransitioning else { return }
        cancelPostStartSync()
        isTransitioning = true
        let wasRunning = isActive
        do {
            let conn = try await helperManager.installOrUpdatePrivilegedDaemon(
                stopRunningDaemonCore: wasRunning
            )
            helperMode = conn.mode
            daemonState = helperManager.queryDaemonState()
            actionBanner = nil
            if wasRunning {
                stopAllLiveSubscriptions()
                cleanupRenderedCoreBaseConfig()
                controlClient = nil
                connectionsStore.clear()
                connectedSince = nil
                lifecycleState = .disconnected
            }
            showToast("已安装并启用系统特权服务", style: .success)
            isTransitioning = false
            if wasRunning || config.canStartCore {
                await startProxy()
            }
        } catch {
            isTransitioning = false
            handleLifecycleError(error, requestedMode: config.settings.desktopNetwork.inboundMode)
        }
    }

    func removePrivilegedService() async {
        cancelPostStartSync()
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
            showToast("已停止代理并彻底移除系统特权服务", style: .success)
            recordAppLog(level: "info", message: "用户已彻底移除系统特权服务并关闭开机启动")
        } catch let helperErr as HelperLifecycleError where helperErr.isAuthorizationCancelled {
            daemonState = helperManager.queryDaemonState()
            presentError(helperErr, context: nil, requestedMode: nil)
        } catch {
            daemonState = helperManager.queryDaemonState()
            presentError(error, context: "移除服务失败")
        }
    }

    func elevateAndSwitchToTUN(previousMode: DesktopInboundMode) async {
        cancelPostStartSync()
        isTransitioning = true
        do {
            let conn = try await helperManager.ensureClient(preferPrivileged: true)
            helperMode = conn.mode
            daemonState = helperManager.queryDaemonState()
            actionBanner = nil
            stopAllLiveSubscriptions()
            cleanupRenderedCoreBaseConfig()
            controlClient = nil
            connectionsStore.clear()
            connectedSince = nil
            lifecycleState = .disconnected
            isTransitioning = false
            await startProxy(inboundOverride: .tun)
        } catch {
            isTransitioning = false
            config.settings.desktopNetwork.inboundMode = previousMode
            persistConfig()
            handleLifecycleError(error, requestedMode: .tun)
        }
    }

    func updatePrivilegedDaemonVersion() async {
        guard !isTransitioning else { return }
        isTransitioning = true
        let wasRunning = isActive
        do {
            let conn = try await helperManager.installOrUpdatePrivilegedDaemon(
                stopRunningDaemonCore: wasRunning
            )
            helperMode = conn.mode
            daemonState = helperManager.queryDaemonState()
            actionBanner = nil
            if wasRunning {
                stopAllLiveSubscriptions()
                cleanupRenderedCoreBaseConfig()
                controlClient = nil
                connectionsStore.clear()
                connectedSince = nil
                lifecycleState = .disconnected
                isTransitioning = false
                await startProxy()
            } else {
                await syncFromHelperStatus(client: conn.client)
                isTransitioning = false
            }
            showToast("系统特权服务已更新", style: .success)
        } catch {
            isTransitioning = false
            handleLifecycleError(error, requestedMode: config.settings.desktopNetwork.inboundMode)
        }
    }

    func handleLifecycleError(_ error: Error, requestedMode: DesktopInboundMode) {
        daemonState = helperManager.queryDaemonState()
        presentError(error, requestedMode: requestedMode)
    }
}

private extension HelperLifecycleError {
    var isAuthorizationCancelled: Bool {
        if case .authorizationCancelled = self {
            return true
        }
        return false
    }
}
