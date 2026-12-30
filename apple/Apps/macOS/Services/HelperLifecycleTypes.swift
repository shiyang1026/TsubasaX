import Foundation
import TsubasaXDesktopCore
import TsubasaXShared

enum HelperRunMode: Equatable {
    case userMode
    case privilegedDaemon

    var displayLabel: String {
        switch self {
        case .userMode:
            return "用户态 Helper（免提权）"
        case .privilegedDaemon:
            return "系统特权服务（支持 TUN / FakeTCP）"
        }
    }
}

enum HelperDaemonState: Equatable {
    case notInstalled
    case installed
    case needsUpdate
    case unavailable

    func displayLabel(language: AppLanguage = .system) -> String {
        switch self {
        case .notInstalled:
            return AppStrings.text(.macDaemonStatusNotInstalled, language: language)
        case .installed:
            return AppStrings.text(.macDaemonStatusInstalled, language: language)
        case .needsUpdate:
            return AppStrings.text(.macDaemonStatusNeedsUpdate, language: language)
        case .unavailable:
            return AppStrings.text(.macDaemonStatusUnavailable, language: language)
        }
    }
}

enum HelperLifecycleError: LocalizedError {
    case bundledBinaryMissing(String)
    case appMustBeInApplications(String)
    case authorizationCancelled
    case userHelperLaunchFailed(String)
    case daemonInstallFailed(String)
    case daemonUninstallFailed(String)
    case daemonTimeout(String? = nil)

    var errorDescription: String? {
        switch self {
        case let .bundledBinaryMissing(name):
            return "应用包内缺少组件 \(name)，请重新安装 TsubasaX"
        case .appMustBeInApplications:
            return "未签名版本需将 TsubasaX.app 移入「应用程序（/Applications）」文件夹后再启用系统特权服务"
        case .authorizationCancelled:
            return "已取消管理员授权"
        case let .userHelperLaunchFailed(reason):
            return "无法启动本地代理辅助进程：\(reason)"
        case let .daemonInstallFailed(reason):
            return "安装系统特权服务失败：\(reason)"
        case let .daemonUninstallFailed(reason):
            return "移除系统特权服务失败：\(reason)"
        case let .daemonTimeout(detail):
            if let detail, !detail.isEmpty {
                return "连接后台服务超时（\(detail)），请重试或检查系统服务状态"
            }
            return "连接后台服务超时，请重试或检查系统服务状态"
        }
    }
}

struct HelperConnection {
    let client: TsubasaXIPCClient
    let mode: HelperRunMode
    let handshake: HandshakeAck
}
