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
    case meshOnboardingStep1 = "mesh.onboarding.step1"
    case meshOnboardingStep2 = "mesh.onboarding.step2"
    case meshOnboardingStep3 = "mesh.onboarding.step3"
    case meshCreateFirstDevice = "mesh.onboarding.create_first"
    case meshJoinExistingNetwork = "mesh.onboarding.join_existing"
    case meshSaveAndAddDevice = "mesh.owner_key.save_and_add"
    case meshAddDevice = "mesh.action.add_device"
    case meshReceiveShare = "mesh.action.receive_share"
    case meshStatusSelf = "mesh.status.self"
    case meshStatusAwaitingHandshake = "mesh.status.awaiting_handshake"
    case meshStatusOffline = "mesh.status.offline"
    case meshPendingDeviceName = "mesh.node.pending_name"
    case meshAddressPendingHandshake = "mesh.node.address_pending"
    case meshAddressUnassigned = "mesh.node.address_unassigned"
    case meshDiagnosticNeedsDHT = "mesh.diagnostic.needs_dht"
    case meshDiagnosticEnableDHT = "mesh.diagnostic.enable_dht"
    case meshDiagnosticSuggestAnchor = "mesh.diagnostic.suggest_anchor"
    case meshDiagnosticAddServer = "mesh.diagnostic.add_server"
    case meshServerGuideTitle = "mesh.server_guide.title"
    case meshServerGuideHint = "mesh.server_guide.hint"
    case meshServerGuideCopy = "mesh.server_guide.copy"
    case meshLocalServicesTitle = "mesh.local_services.title"
    case meshLocalServicesLoopbackHint = "mesh.local_services.loopback_hint"
    case meshExitSwitchHint = "mesh.exit.switch_hint"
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
    case settingsOnDemandTitle = "settings.on_demand.title"
    case settingsOnDemandFooter = "settings.on_demand.footer"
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
        .meshOnboardingStep1: "在第 1 台设备创建私有网络",
        .meshOnboardingStep2: "在其他设备扫码或粘贴邀请码加入",
        .meshOnboardingStep3: "通过 <设备名>.internal 互访服务或共用出口",
        .meshCreateFirstDevice: "创建我的网络（第 1 台设备）",
        .meshJoinExistingNetwork: "加入已有网络（其他设备）",
        .meshSaveAndAddDevice: "保存并立即添加其他设备",
        .meshAddDevice: "添加设备",
        .meshReceiveShare: "接收他人临时分享",
        .meshStatusSelf: "本机",
        .meshStatusAwaitingHandshake: "等待首次握手",
        .meshStatusOffline: "离线",
        .meshPendingDeviceName: "等待同步设备名",
        .meshAddressPendingHandshake: "等待分配内网 IP",
        .meshAddressUnassigned: "未分配",
        .meshDiagnosticNeedsDHT: "当前网络没有公网服务器节点，开启无服务器穿透后才能发现其他设备。",
        .meshDiagnosticEnableDHT: "开启无服务器穿透",
        .meshDiagnosticSuggestAnchor: "无服务器穿透受路由器或宽带 NAT 限制时可能无法直连，建议添加一台公网 VPS 作为稳定中转锚点。",
        .meshDiagnosticAddServer: "添加服务器节点",
        .meshServerGuideTitle: "服务器公网接入指引",
        .meshServerGuideHint: "请在 VPS 上配置公网 -at <公网IP:端口> 并放行对应 UDP 端口，即可作为稳定中转锚点。",
        .meshServerGuideCopy: "复制接入指引",
        .meshLocalServicesTitle: "本机已共享服务",
        .meshLocalServicesLoopbackHint: "仅对外暴露非回环端口；只监听 127.0.0.1 的本地端口不会对外暴露。",
        .meshExitSwitchHint: "设为代理出口后，可在「策略」页选择该设备出站。",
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
        .settingsOnDemandTitle: "按需自动连接",
        .settingsOnDemandFooter:
            "默认关闭，可在控制中心或系统设置一键断开 VPN。开启后系统会在断网或异常退出后自动重连；"
            + "由于 iOS 系统机制，开启时从控制中心关闭会被系统自动拉起，需回到本应用内点击断开。",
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
}

private extension AppStrings {
    static let enTable: [AppStringKey: String] = [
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
        .meshOnboardingStep1: "Create a private network on your first device",
        .meshOnboardingStep2: "Join from other devices by scanning QR or pasting an invite",
        .meshOnboardingStep3: "Access services via <device>.internal or share exit nodes",
        .meshCreateFirstDevice: "Create My Network (1st Device)",
        .meshJoinExistingNetwork: "Join Existing Network (Other Device)",
        .meshSaveAndAddDevice: "Save and Add Other Devices",
        .meshAddDevice: "Add Device",
        .meshReceiveShare: "Receive Temporary Share",
        .meshStatusSelf: "This Device",
        .meshStatusAwaitingHandshake: "Awaiting Handshake",
        .meshStatusOffline: "Offline",
        .meshPendingDeviceName: "Syncing device name",
        .meshAddressPendingHandshake: "Awaiting Mesh IP",
        .meshAddressUnassigned: "Unassigned",
        .meshDiagnosticNeedsDHT:
            "No public server anchor is configured; enable serverless discovery (DHT) to find other devices.",
        .meshDiagnosticEnableDHT: "Enable Serverless Discovery",
        .meshDiagnosticSuggestAnchor:
            "Serverless discovery may fail behind strict NAT; add a public VPS server as a reliable relay anchor.",
        .meshDiagnosticAddServer: "Add Server Node",
        .meshServerGuideTitle: "VPS Public Anchor Guide",
        .meshServerGuideHint:
            "Configure -at <PUBLIC_IP:PORT> on your VPS and allow the UDP port in its firewall.",
        .meshServerGuideCopy: "Copy Setup Guide",
        .meshLocalServicesTitle: "Shared Local Services",
        .meshLocalServicesLoopbackHint:
            "Only non-loopback ports are exposed; services bound to 127.0.0.1 stay private.",
        .meshExitSwitchHint: "After adding an exit node, select it in the Proxies tab.",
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
        .settingsOnDemandTitle: "Connect On Demand",
        .settingsOnDemandFooter:
            "Off by default so Control Center and iOS Settings can disconnect VPN in one tap. "
            + "When enabled, iOS automatically reconnects after network drops or abnormal exits; "
            + "Control Center disconnects will be re-triggered by iOS, so disconnect inside the app instead.",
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
}

private extension AppStrings {
    static let jaTable: [AppStringKey: String] = [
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
        .meshOnboardingStep1: "1 台目のデバイスでプライベートネットワークを作成",
        .meshOnboardingStep2: "他のデバイスから QR スキャンまたは招待コード貼り付けで参加",
        .meshOnboardingStep3: "<デバイス名>.internal でサービスへアクセス・出口ノードを共有",
        .meshCreateFirstDevice: "ネットワークを作成（1 台目）",
        .meshJoinExistingNetwork: "既存ネットワークに参加（他のデバイス）",
        .meshSaveAndAddDevice: "保存して他のデバイスを追加",
        .meshAddDevice: "デバイスを追加",
        .meshReceiveShare: "一時共有を受け取る",
        .meshStatusSelf: "このデバイス",
        .meshStatusAwaitingHandshake: "初回ハンドシェイク待ち",
        .meshStatusOffline: "オフライン",
        .meshPendingDeviceName: "デバイス名同期待ち",
        .meshAddressPendingHandshake: "メッシュ IP 割当待ち",
        .meshAddressUnassigned: "未割当",
        .meshDiagnosticNeedsDHT: "公開サーバーアンカーがありません。他のデバイスを探索するにはサーバーレス探索（DHT）を有効にしてください。",
        .meshDiagnosticEnableDHT: "サーバーレス探索を有効化",
        .meshDiagnosticSuggestAnchor:
            "厳格な NAT 環境では直接接続できない場合があります。安定した中継アンカーとして公開 VPS サーバーの追加を推奨します。",
        .meshDiagnosticAddServer: "サーバーノードを追加",
        .meshServerGuideTitle: "VPS 公開アンカー接続ガイド",
        .meshServerGuideHint: "VPS で公開アドレス -at <公開IP:ポート> を指定し、対応する UDP ポートを開放してください。",
        .meshServerGuideCopy: "接続ガイドをコピー",
        .meshLocalServicesTitle: "共有中のローカルサービス",
        .meshLocalServicesLoopbackHint: "非ループバックポートのみ公開されます。127.0.0.1 のみにバインドされたポートは公開されません。",
        .meshExitSwitchHint: "プロキシ出口に追加後、「プロキシ」タブから切り替えて利用できます。",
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
        .settingsOnDemandTitle: "オンデマンド接続",
        .settingsOnDemandFooter:
            "既定ではオフになっており、コントロールセンターや設定アプリから一度で切断できます。"
            + "オンにすると通信断や異常終了後に自動再接続されますが、iOS の仕様上コントロールセンターからの切断は自動で再接続されるため、アプリ内から切断してください。",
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
