import Foundation
import TsubasaXDesktopCore

enum HelperRunMode: Equatable {
    case userMode
    case privilegedDaemon

    var displayLabel: String {
        switch self {
        case .userMode:
            return "用户态 Helper（免提权）"
        case .privilegedDaemon:
            return "系统特权服务（支持 TUN）"
        }
    }
}

enum HelperDaemonState: Equatable {
    case notRegistered
    case enabled
    case requiresApproval
    case notFound

    var displayLabel: String {
        switch self {
        case .notRegistered:
            return "未安装（按需启用）"
        case .enabled:
            return "已启用"
        case .requiresApproval:
            return "等待系统设置批准"
        case .notFound:
            return "未找到服务配置"
        }
    }
}

enum HelperLifecycleError: LocalizedError {
    case bundledBinaryMissing(String)
    case userHelperLaunchFailed(String)
    case daemonApprovalRequired
    case daemonRegistrationFailed(String)
    case daemonTimeout(String? = nil)

    var errorDescription: String? {
        switch self {
        case let .bundledBinaryMissing(name):
            return "应用包内缺少组件 \(name)，请重新安装 TsubasaX"
        case let .userHelperLaunchFailed(reason):
            return "无法启动本地代理辅助进程：\(reason)"
        case .daemonApprovalRequired:
            return "请在「系统设置 → 通用 → 登录项与扩展」中允许 TsubasaX 后台特权服务"
        case let .daemonRegistrationFailed(reason):
            return "注册系统特权服务失败：\(reason)"
        case let .daemonTimeout(detail):
            if let detail, !detail.isEmpty {
                return "连接后台服务超时（\(detail)），请重试或检查系统设置"
            }
            return "连接后台服务超时，请重试或检查系统设置"
        }
    }
}

struct HelperConnection {
    let client: TsubasaXIPCClient
    let mode: HelperRunMode
    let handshake: HandshakeAck
}
