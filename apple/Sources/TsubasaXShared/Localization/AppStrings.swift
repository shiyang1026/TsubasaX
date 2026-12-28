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
    case meshDHTMemoryHint = "mesh.dht.memory_hint"
    case meshNameRuleHint = "mesh.name.rule_hint"
    case meshNameApplySuggestion = "mesh.name.apply_suggestion"
    case meshSystemProxyNotice = "mesh.system_proxy.notice"
    case meshSwitchToTUNAction = "mesh.system_proxy.switch_tun"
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
    case nodeLookSNIPrompt = "node.look.sni_prompt"
    case nodeLookSNIHint = "node.look.sni_hint"
    case nodeLookQuicAutoSite = "node.look.quic_auto_site"
    case nodeLookTLSAutoSite = "node.look.tls_auto_site"
    case nodeLookQuicPrefix = "node.look.quic_prefix"
    case nodeLookTLSPrefix = "node.look.tls_prefix"
    case protocolUDPOverStreamHint = "protocol.udp_over_stream_hint"
    case telemetryLookCutSitesTitle = "telemetry.look_cut_sites.title"
    case macDaemonStatusNotInstalled = "mac.daemon.status.not_installed"
    case macDaemonStatusInstalled = "mac.daemon.status.installed"
    case macDaemonStatusNeedsUpdate = "mac.daemon.status.needs_update"
    case macDaemonStatusUnavailable = "mac.daemon.status.unavailable"
    case macDaemonActionInstall = "mac.daemon.action.install"
    case macDaemonActionUpdate = "mac.daemon.action.update"
    case macDaemonActionRemove = "mac.daemon.action.remove"
    case macDaemonRemoveConfirmTitle = "mac.daemon.remove.confirm_title"
    case macDaemonRemoveConfirmAction = "mac.daemon.remove.confirm_action"
    case macDaemonRemoveConfirmMessage = "mac.daemon.remove.confirm_message"
    case macDaemonAuthCancelledKeptSystemProxy = "mac.daemon.auth.cancelled_kept_system_proxy"
    case macDaemonAuthCancelled = "mac.daemon.auth.cancelled"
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
        .meshDHTMemoryHint: "开启无服务器穿透（DHT）会增加扩展内存占用与电量消耗，仅在直连穿透受限时建议开启。",
        .meshNameRuleHint: "仅支持小写英文字母（a-z）、数字（0-9）与连字符（-），1–63 个字符，首尾不能为连字符。",
        .meshNameApplySuggestion: "使用建议名称",
        .meshSystemProxyNotice: "当前处于系统代理模式，仅浏览器等代理应用可访问 *.internal；SSH、SMB、Ping 与内网 IP 互访需切换至 TUN 增强模式。",
        .meshSwitchToTUNAction: "切换 TUN 模式",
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
        .nodeLookSNIPrompt: "留空自动选站（被拦截时自动更换）",
        .nodeLookSNIHint: "留空将自动选择伪装站点，被拦截时自动更换；指定 SNI 连续失败也会自动换站。",
        .nodeLookQuicAutoSite: "QUIC 伪装（自动选站）",
        .nodeLookTLSAutoSite: "TLS 伪装（自动选站）",
        .nodeLookQuicPrefix: "QUIC 伪装",
        .nodeLookTLSPrefix: "TLS 伪装",
        .protocolUDPOverStreamHint: "仅适用于服务端无法转发 UDP 的场景（需 v313+ 服务端）；开启后游戏与语音通话直连可能受限。",
        .telemetryLookCutSitesTitle: "已规避拦截站点",
        .macDaemonStatusNotInstalled: "未安装（按需启用）",
        .macDaemonStatusInstalled: "已安装",
        .macDaemonStatusNeedsUpdate: "需要更新（与当前版本不一致）",
        .macDaemonStatusUnavailable: "不可用（缺少内置组件）",
        .macDaemonActionInstall: "安装服务",
        .macDaemonActionUpdate: "更新服务",
        .macDaemonActionRemove: "移除服务",
        .macDaemonRemoveConfirmTitle: "确认移除系统特权服务？",
        .macDaemonRemoveConfirmAction: "停止代理并移除服务",
        .macDaemonRemoveConfirmMessage:
            "将停止代理核心、恢复系统网络设置，并经管理员授权彻底删除系统 LaunchDaemon、特权组件、Socket 与状态目录。移除后可直接将应用移入废纸篓卸载。",
        .macDaemonAuthCancelledKeptSystemProxy: "已取消管理员授权，当前保持系统代理模式",
        .macDaemonAuthCancelled: "已取消管理员授权",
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
        .meshDHTMemoryHint:
            "Enabling serverless discovery (DHT) increases Extension memory and battery usage; "
            + "enable only when direct traversal is restricted.",
        .meshNameRuleHint:
            "Use lowercase ASCII letters (a-z), digits (0-9), and hyphens (-), "
            + "1–63 characters, not starting or ending with a hyphen.",
        .meshNameApplySuggestion: "Use Suggested Name",
        .meshSystemProxyNotice:
            "System Proxy mode only routes *.internal for proxy-aware apps; "
            + "switch to TUN mode for SSH, SMB, ping, and direct 10.x mesh IP access.",
        .meshSwitchToTUNAction: "Switch to TUN",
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
        .nodeLookSNIPrompt: "Leave blank for auto site (rotates if blocked)",
        .nodeLookSNIHint:
            "Leave SNI blank to auto-select a mimic site and rotate if blocked; "
            + "an explicit SNI also falls back after repeated failures.",
        .nodeLookQuicAutoSite: "QUIC Mimic (Auto Site)",
        .nodeLookTLSAutoSite: "TLS Mimic (Auto Site)",
        .nodeLookQuicPrefix: "QUIC Mimic",
        .nodeLookTLSPrefix: "TLS Mimic",
        .protocolUDPOverStreamHint:
            "Use only when the server cannot forward UDP (requires v313+ server); "
            + "enabling may restrict direct gaming or voice/video calls.",
        .telemetryLookCutSitesTitle: "Avoided Blocked Sites",
        .macDaemonStatusNotInstalled: "Not installed (on demand)",
        .macDaemonStatusInstalled: "Installed",
        .macDaemonStatusNeedsUpdate: "Update required (mismatch with app version)",
        .macDaemonStatusUnavailable: "Unavailable (missing bundled binary)",
        .macDaemonActionInstall: "Install Service",
        .macDaemonActionUpdate: "Update Service",
        .macDaemonActionRemove: "Remove Service",
        .macDaemonRemoveConfirmTitle: "Remove System Privileged Service?",
        .macDaemonRemoveConfirmAction: "Stop Proxy and Remove Service",
        .macDaemonRemoveConfirmMessage:
            "This stops the proxy core, restores system network settings, and removes the LaunchDaemon, "
            + "privileged helper tools, socket, and state directory with administrator privileges. "
            + "Afterward, you can move the app to the Trash to uninstall.",
        .macDaemonAuthCancelledKeptSystemProxy:
            "Administrator authorization cancelled; staying in System Proxy mode",
        .macDaemonAuthCancelled: "Administrator authorization cancelled",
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
        .meshDHTMemoryHint: "サーバーレス探索（DHT）を有効にすると拡張機能のメモリとバッテリー消費が増加します。直接接続が制限される環境でのみ有効にしてください。",
        .meshNameRuleHint: "小文字の英字（a-z）、数字（0-9）、ハイフン（-）のみ 1〜63 文字。先頭と末尾にハイフンは使えません。",
        .meshNameApplySuggestion: "推奨名を使用",
        .meshSystemProxyNotice:
            "システムプロキシモードではプロキシ対応アプリからの *.internal のみ到達可能です。"
            + "SSH・SMB・Ping や内網 IP への直接アクセスには TUN モードへ切り替えてください。",
        .meshSwitchToTUNAction: "TUN モードに切替",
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
        .nodeLookSNIPrompt: "空欄で自動選択（遮断時に自動切替）",
        .nodeLookSNIHint: "SNI を空欄にすると偽装サイトを自動選択し、遮断時は自動で切り替えます。指定 SNI も連続失敗時に自動切替されます。",
        .nodeLookQuicAutoSite: "QUIC 偽装（自動選択）",
        .nodeLookTLSAutoSite: "TLS 偽装（自動選択）",
        .nodeLookQuicPrefix: "QUIC 偽装",
        .nodeLookTLSPrefix: "TLS 偽装",
        .protocolUDPOverStreamHint:
            "サーバーが UDP を転送できない環境向け（v313+ サーバーが必要）。有効にするとゲームや通話の直接接続が制限される場合があります。",
        .telemetryLookCutSitesTitle: "回避中の遮断サイト",
        .macDaemonStatusNotInstalled: "未インストール（必要時に有効化）",
        .macDaemonStatusInstalled: "インストール済み",
        .macDaemonStatusNeedsUpdate: "更新が必要（アプリバージョンと不一致）",
        .macDaemonStatusUnavailable: "利用不可（同梱バイナリ不足）",
        .macDaemonActionInstall: "サービスをインストール",
        .macDaemonActionUpdate: "サービスを更新",
        .macDaemonActionRemove: "サービスを削除",
        .macDaemonRemoveConfirmTitle: "システム特権サービスを削除しますか？",
        .macDaemonRemoveConfirmAction: "プロキシを停止してサービスを削除",
        .macDaemonRemoveConfirmMessage:
            "プロキシコアを停止してシステムネットワーク設定を復元し、管理者認証で LaunchDaemon・特権バイナリ・"
            + "ソケット・状態ディレクトリを完全に削除します。削除後はアプリをゴミ箱へ移動してアンインストールできます。",
        .macDaemonAuthCancelledKeptSystemProxy: "管理者認証がキャンセルされました。システムプロキシモードを維持します",
        .macDaemonAuthCancelled: "管理者認証がキャンセルされました",
    ]
}

public extension AppStrings {
    static func nodeLookSummary(look: String, sni: String, language: AppLanguage) -> String? {
        let normalizedLook = look.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedSNI = sni.trimmingCharacters(in: .whitespacesAndNewlines)
        switch normalizedLook {
        case "quic":
            if normalizedSNI.isEmpty {
                return text(.nodeLookQuicAutoSite, language: language)
            }
            return "\(text(.nodeLookQuicPrefix, language: language)) · \(normalizedSNI)"
        case "tls":
            if normalizedSNI.isEmpty {
                return text(.nodeLookTLSAutoSite, language: language)
            }
            return "\(text(.nodeLookTLSPrefix, language: language)) · \(normalizedSNI)"
        default:
            return nil
        }
    }
}
