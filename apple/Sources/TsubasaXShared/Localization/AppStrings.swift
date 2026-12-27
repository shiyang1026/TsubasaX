import Foundation

public enum AppStringKey: String, CaseIterable, Sendable {
    case navOverview = "nav.overview"
    case navNodes = "nav.nodes"
    case navMachines = "nav.machines"
    case navConnections = "nav.connections"
    case navSettings = "nav.settings"
    case statusConnected = "status.connected"
    case statusDisconnected = "status.disconnected"
    case statusConnecting = "status.connecting"
    case modeRule = "mode.rule"
    case modeGlobal = "mode.global"
    case modeDirect = "mode.direct"
    case meshTitle = "mesh.title"
    case meshRemoteSection = "mesh.remote.section"
    case meshRemoteDisabled = "mesh.remote.disabled"
    case meshRemoteAllowToggle = "mesh.remote.allow_toggle"
    case meshRemoteRefresh = "mesh.remote.refresh"
    case connectionsDetail = "connections.detail"
    case connectionsByApp = "connections.by_app"
    case connectionsHoverPaused = "connections.hover_paused"
    case connectionsUnknownProcess = "connections.unknown_process"
    case lanKeysTitle = "lan.keys.title"
    case lanKeysAdd = "lan.keys.add"
    case lanKeysRevoke = "lan.keys.revoke"
    case settingsLanguage = "settings.language"
    case settingsLanguageSystem = "settings.language.system"
    case settingsMetricsEndpoint = "settings.metrics.endpoint"
}

public enum AppStrings {
    public static func text(_ key: AppStringKey, language: AppLanguage) -> String {
        switch language.resolvedCode {
        case "en":
            return enTable[key] ?? zhTable[key] ?? key.rawValue
        case "ja":
            return jaTable[key] ?? enTable[key] ?? zhTable[key] ?? key.rawValue
        default:
            return zhTable[key] ?? key.rawValue
        }
    }

    private static let zhTable: [AppStringKey: String] = [
        .navOverview: "概览",
        .navNodes: "策略",
        .navMachines: "设备",
        .navConnections: "连接",
        .navSettings: "设置",
        .statusConnected: "已连接",
        .statusDisconnected: "未连接",
        .statusConnecting: "正在连接",
        .modeRule: "规则模式",
        .modeGlobal: "全局模式",
        .modeDirect: "直连模式",
        .meshTitle: "私有设备组网",
        .meshRemoteSection: "远程查看",
        .meshRemoteDisabled: "对方未开启远程管理",
        .meshRemoteAllowToggle: "允许网内管理设备远程控制本机",
        .meshRemoteRefresh: "刷新远端状态",
        .connectionsDetail: "明细",
        .connectionsByApp: "按应用",
        .connectionsHoverPaused: "已暂停排序",
        .connectionsUnknownProcess: "系统/其他",
        .lanKeysTitle: "受控局域网设备密钥",
        .lanKeysAdd: "添加设备密钥",
        .lanKeysRevoke: "吊销",
        .settingsLanguage: "语言",
        .settingsLanguageSystem: "跟随系统",
        .settingsMetricsEndpoint: "本地指标端点（Prometheus）",
    ]

    private static let enTable: [AppStringKey: String] = [
        .navOverview: "Overview",
        .navNodes: "Proxies",
        .navMachines: "Machines",
        .navConnections: "Connections",
        .navSettings: "Settings",
        .statusConnected: "Connected",
        .statusDisconnected: "Disconnected",
        .statusConnecting: "Connecting",
        .modeRule: "Rule",
        .modeGlobal: "Global",
        .modeDirect: "Direct",
        .meshTitle: "Private Mesh",
        .meshRemoteSection: "Remote View",
        .meshRemoteDisabled: "Remote management is disabled on this peer",
        .meshRemoteAllowToggle: "Allow authorized mesh admins to manage this device",
        .meshRemoteRefresh: "Refresh Remote Status",
        .connectionsDetail: "Detail",
        .connectionsByApp: "By App",
        .connectionsHoverPaused: "Sorting Paused",
        .connectionsUnknownProcess: "System / Other",
        .lanKeysTitle: "LAN Device Keys",
        .lanKeysAdd: "Add Device Key",
        .lanKeysRevoke: "Revoke",
        .settingsLanguage: "Language",
        .settingsLanguageSystem: "System Default",
        .settingsMetricsEndpoint: "Local Metrics Endpoint (Prometheus)",
    ]

    private static let jaTable: [AppStringKey: String] = [
        .navOverview: "概要",
        .navNodes: "プロキシ",
        .navMachines: "デバイス",
        .navConnections: "接続",
        .navSettings: "設定",
        .statusConnected: "接続済み",
        .statusDisconnected: "未接続",
        .statusConnecting: "接続中",
        .modeRule: "ルール",
        .modeGlobal: "グローバル",
        .modeDirect: "ダイレクト",
        .meshTitle: "プライベートメッシュ",
        .meshRemoteSection: "リモート表示",
        .meshRemoteDisabled: "相手側でリモート管理が無効です",
        .meshRemoteAllowToggle: "ネットワーク内の管理デバイスからの遠隔操作を許可",
        .meshRemoteRefresh: "リモート状態を更新",
        .connectionsDetail: "詳細",
        .connectionsByApp: "アプリ別",
        .connectionsHoverPaused: "並び替え一時停止中",
        .connectionsUnknownProcess: "システム/その他",
        .lanKeysTitle: "LAN デバイスキー",
        .lanKeysAdd: "デバイスキーを追加",
        .lanKeysRevoke: "失効",
        .settingsLanguage: "言語",
        .settingsLanguageSystem: "システムに従う",
        .settingsMetricsEndpoint: "ローカルメトリクス (Prometheus)",
    ]
}
