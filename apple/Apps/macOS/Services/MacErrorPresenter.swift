import Foundation
import OroDesignSystem
import OroDesktopCore
import OroShared

enum MacErrorDisposition {
    case toast(OroToastStyle, String)
    case floatingAction(MacActionBanner)
}

// Centralized macOS error classifier: routes all transient/operational errors to non-layout-shifting
// L2 floating toasts and reserves L3 floating action overlays strictly for actionable system blockers.
enum MacErrorPresenter {
    static func classify(
        _ error: Error,
        context: String? = nil,
        requestedMode: DesktopInboundMode? = nil
    ) -> MacErrorDisposition {
        if let ipcErr = error as? OroIPCClientError, ipcErr.isAdminPrivilegeRequired {
            return .floatingAction(
                MacActionBanner(
                    kind: .adminPrivilegeRequired,
                    style: .warning,
                    title: "系统代理修改需要管理员权限",
                    detail: "当前 macOS 安全策略限制了免提权修改系统代理，可启用后台特权服务或切换至仅本地端口。",
                    actionTitle: "启用特权服务"
                )
            )
        }
        if let helperErr = error as? HelperLifecycleError, case .daemonApprovalRequired = helperErr {
            let modeLabel = requestedMode == .tun ? "TUN" : "特权"
            return .floatingAction(
                MacActionBanner(
                    kind: .daemonApprovalRequired,
                    style: .info,
                    title: "需在系统设置中允许后台服务",
                    detail: "请在「系统设置 → 通用 → 登录项与扩展」中开启 Oro Proxy 以启用 \(modeLabel) 模式。",
                    actionTitle: "打开系统设置"
                )
            )
        }

        let detail = friendlyMessage(for: error)
        if let context, !context.isEmpty {
            return .toast(.error, "\(context)：\(detail)")
        }
        return .toast(.error, detail)
    }

    private static func friendlyMessage(for error: Error) -> String {
        if let localized = error as? any LocalizedError,
           let description = localized.errorDescription?.trimmingCharacters(in: .whitespacesAndNewlines),
           !description.isEmpty
        {
            return description
        }
        return error.localizedDescription
    }
}
