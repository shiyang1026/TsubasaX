use crate::model::{Language, LatencyTier, classify_latency};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TextKey {
    AppTitle,
    NavOverview,
    NavPolicies,
    NavMachines,
    NavRules,
    NavConnections,
    NavLogs,
    NavSettings,
    StatusConnected,
    StatusConnecting,
    StatusDisconnected,
    StatusError,
    StatusReady,
    StatusUnconfigured,
    StatusMeshOnly,
    InboundSystemProxy,
    InboundTun,
    OutboundRule,
    OutboundGlobal,
    OutboundDirect,
    ActionStart,
    ActionStop,
    ActionRefresh,
    ActionTestAll,
    ActionImportUri,
    ActionAddSubscription,
    ActionAddManualNode,
    ActionAddRule,
    ActionDisconnectAll,
    ActionDisconnect,
    ActionExportDiagnostics,
    ActionRepairNetwork,
    ActionInstallHelper,
    ActionUninstallHelper,
    ActionCopy,
    ActionClear,
    ActionPause,
    ActionResume,
    OnboardingTitle,
    OnboardingSubtitle,
    SettingsSectionGeneral,
    SettingsSectionProxyNetwork,
    SettingsSectionDnsRules,
    SettingsSectionHelperRepair,
    SettingsSectionAboutUpdate,
    SettingsAppearanceHeader,
    SettingsThemeTitle,
    SettingsThemeSystem,
    SettingsThemeLight,
    SettingsThemeDark,
    SettingsFontSizeTitle,
    SettingsStartupHeader,
    SettingsLanguageTitle,
    SettingsLanguageSubtitle,
    SettingsProxyListenHeader,
    SettingsAllowLanTitle,
    SettingsDiagnosticsHeader,
    ConnectionsScopeAll,
    ConnectionsScopeProxied,
    ConnectionsScopeDirect,
    ConnectionsViewDetail,
    ConnectionsViewByApp,
    ConnectionsSortPaused,
    ConnectionsSortPausedHint,
    ConnectionsColApp,
    ConnectionsColTarget,
    ConnectionsColOutbound,
    ConnectionsColDownload,
    ConnectionsColAction,
    ConnectionsColAppCount,
    ConnectionsColPrimaryOutbound,
    ConnectionsColTrafficRate,
    ConnectionsEmptyStoppedTitle,
    ConnectionsEmptyStoppedDesc,
    ConnectionsEmptyActiveTitle,
    ConnectionsEmptyActiveDesc,
    ConnectionsEmptyFilteredDesc,
    PoliciesTabGroups,
    PoliciesTabNodes,
    PoliciesTabSubscriptions,
    RulesTabCustom,
    RulesTabRuleSets,
    RulesTabTry,
    RulesTabDnsLog,
    LogsFilterAll,
    LogsFilterInfo,
    LogsFilterWarning,
    LogsFilterError,
    LogsEmptyTitle,
    LanDevicesTitle,
    LanDevicesSubtitle,
    LanDevicesAdd,
    LanDevicesEmpty,
    LanDevicesShowQr,
    LanDevicesRevoke,
    MeshAllowRemoteManage,
    MeshAllowRemoteManageHint,
    MeshRemoteSectionTitle,
    MeshRemoteDenied,
    MeshRemoteRefresh,
    MeshRemoteModeLabel,
    MeshRemoteDefaultExitLabel,
    MeshRemoteActiveConnsLabel,
    MeshRemoteVersionLabel,
    MeshRemoteServerUsersLabel,
    MeshRemoteServerFlowsLabel,
    MeshInboundDiscoveryHeader,
    MeshExitsHeader,
    WinDivertMissingTitle,
    WinDivertReady,
    MetricsEndpointTitle,
    NodeEditorSniPlaceholder,
    NodeEditorSniLookHint,
    NodeSummaryLookQuicAuto,
    NodeSummaryLookTlsAuto,
    NodeSummaryLookQuic,
    NodeSummaryLookTls,
    ProtocolUdpOverStreamLabel,
    ProtocolUdpOverStreamHint,
    TelemetryLookCutSitesLabel,
    MeshNodeNameRuleHint,
    MeshNodeNameInvalidEmpty,
    MeshNodeNameInvalidTooLong,
    MeshNodeNameInvalidChars,
    MeshNodeNameInvalidHyphen,
    MeshNodeNameApplySuggestion,
    MeshErrInvalidNodeName,
    MeshErrNameConflict,
    MeshErrAlreadyJoined,
    MeshErrNotJoined,
    MeshErrInvalidJoinLine,
    MeshErrNotConfigured,
    MeshErrOwnerKeyRequired,
    MeshErrInvalidRequest,
    MeshErrIo,
    MeshErrConnectionFailed,
    MeshCoreStoppedTitle,
    MeshCoreStoppedDesc,
    MeshCoreStoppedAction,
    MeshSystemProxyBannerTitle,
    MeshSystemProxyBannerDesc,
    MeshSystemProxyBannerSwitchTun,
    MeshAddDeviceButton,
    MeshAcceptShareButton,
    MeshOnboardingStep1,
    MeshOnboardingStep2,
    MeshOnboardingStep3,
    MeshCreatePrimaryButton,
    MeshJoinSecondaryButton,
    MeshOwnerKeySaveAndAddDevice,
    MeshInviteAdvancedToggle,
    MeshServerGuidanceTitle,
    MeshServerGuidanceCopy,
    MeshDiagNeedsDhtTitle,
    MeshDiagNeedsDhtDesc,
    MeshDiagNeedsDhtAction,
    MeshDiagSuggestAnchorTitle,
    MeshDiagSuggestAnchorDesc,
    MeshDiagSuggestAnchorAction,
    MeshPeerSyncingName,
    MeshPeerStateSelf,
    MeshPeerStateAwaitingHandshake,
    MeshPeerStateOffline,
    MeshPeerAwaitingInsideIp,
    MeshLocalServicesTitle,
    MeshLocalServicesDisabledHint,
    MeshLocalServicesLoopbackNote,
    MeshCopyInsideIpTooltip,
}

#[must_use]
#[allow(clippy::match_same_arms, clippy::too_many_lines)]
pub const fn t(lang: Language, key: TextKey) -> &'static str {
    match (lang, key) {
        (_, TextKey::AppTitle) => "TsubasaX",
        (Language::ZhCn, TextKey::NavOverview) => "概览",
        (Language::En, TextKey::NavOverview) => "Overview",
        (Language::Ja, TextKey::NavOverview) => "概要",
        (Language::ZhCn, TextKey::NavPolicies) => "策略",
        (Language::En, TextKey::NavPolicies) => "Policies",
        (Language::Ja, TextKey::NavPolicies) => "ポリシー",
        (Language::ZhCn, TextKey::NavMachines) => "设备",
        (Language::En, TextKey::NavMachines) => "Machines",
        (Language::Ja, TextKey::NavMachines) => "デバイス",
        (Language::ZhCn, TextKey::NavRules) => "规则",
        (Language::En, TextKey::NavRules) => "Rules",
        (Language::Ja, TextKey::NavRules) => "ルール",
        (Language::ZhCn, TextKey::NavConnections) => "连接",
        (Language::En, TextKey::NavConnections) => "Connections",
        (Language::Ja, TextKey::NavConnections) => "接続",
        (Language::ZhCn, TextKey::NavLogs) => "日志",
        (Language::En, TextKey::NavLogs) => "Logs",
        (Language::Ja, TextKey::NavLogs) => "ログ",
        (Language::ZhCn, TextKey::NavSettings) => "设置",
        (Language::En, TextKey::NavSettings) => "Settings",
        (Language::Ja, TextKey::NavSettings) => "設定",
        (Language::ZhCn, TextKey::StatusConnected) => "已连接",
        (Language::En, TextKey::StatusConnected) => "Connected",
        (Language::Ja, TextKey::StatusConnected) => "接続済み",
        (Language::ZhCn, TextKey::StatusConnecting) => "连接中",
        (Language::En, TextKey::StatusConnecting) => "Connecting",
        (Language::Ja, TextKey::StatusConnecting) => "接続中",
        (Language::ZhCn, TextKey::StatusDisconnected) => "未连接",
        (Language::En, TextKey::StatusDisconnected) => "Disconnected",
        (Language::Ja, TextKey::StatusDisconnected) => "未接続",
        (Language::ZhCn, TextKey::StatusError) => "异常",
        (Language::En, TextKey::StatusError) => "Error",
        (Language::Ja, TextKey::StatusError) => "エラー",
        (Language::ZhCn, TextKey::StatusReady) => "就绪",
        (Language::En, TextKey::StatusReady) => "Ready",
        (Language::Ja, TextKey::StatusReady) => "準備完了",
        (Language::ZhCn, TextKey::StatusUnconfigured) => "未配置",
        (Language::En, TextKey::StatusUnconfigured) => "Not Configured",
        (Language::Ja, TextKey::StatusUnconfigured) => "未設定",
        (Language::ZhCn, TextKey::StatusMeshOnly) => "仅组网（直连上网）",
        (Language::En, TextKey::StatusMeshOnly) => "Mesh Only (Direct Internet)",
        (Language::Ja, TextKey::StatusMeshOnly) => "メッシュのみ（直接接続）",
        (Language::ZhCn, TextKey::InboundSystemProxy) => "系统代理",
        (Language::En, TextKey::InboundSystemProxy) => "System Proxy",
        (Language::Ja, TextKey::InboundSystemProxy) => "システムプロキシ",
        (_, TextKey::InboundTun) => "TUN",
        (Language::ZhCn, TextKey::OutboundRule) => "规则",
        (Language::En, TextKey::OutboundRule) => "Rule",
        (Language::Ja, TextKey::OutboundRule) => "ルール",
        (Language::ZhCn, TextKey::OutboundGlobal) => "全局",
        (Language::En, TextKey::OutboundGlobal) => "Global",
        (Language::Ja, TextKey::OutboundGlobal) => "グローバル",
        (Language::ZhCn, TextKey::OutboundDirect) => "直连",
        (Language::En, TextKey::OutboundDirect) => "Direct",
        (Language::Ja, TextKey::OutboundDirect) => "ダイレクト",
        (Language::ZhCn, TextKey::ActionStart) => "开启代理",
        (Language::En, TextKey::ActionStart) => "Start Proxy",
        (Language::Ja, TextKey::ActionStart) => "プロキシ開始",
        (Language::ZhCn, TextKey::ActionStop) => "停止代理",
        (Language::En, TextKey::ActionStop) => "Stop Proxy",
        (Language::Ja, TextKey::ActionStop) => "プロキシ停止",
        (Language::ZhCn, TextKey::ActionRefresh) => "刷新",
        (Language::En, TextKey::ActionRefresh) => "Refresh",
        (Language::Ja, TextKey::ActionRefresh) => "更新",
        (Language::ZhCn, TextKey::ActionTestAll) => "并发测速",
        (Language::En, TextKey::ActionTestAll) => "Test Delays",
        (Language::Ja, TextKey::ActionTestAll) => "遅延テスト",
        (Language::ZhCn, TextKey::ActionImportUri) => "导入 tsubasa://",
        (Language::En, TextKey::ActionImportUri) => "Import tsubasa://",
        (Language::Ja, TextKey::ActionImportUri) => "tsubasa:// をインポート",
        (Language::ZhCn, TextKey::ActionAddSubscription) => "添加订阅",
        (Language::En, TextKey::ActionAddSubscription) => "Add Subscription",
        (Language::Ja, TextKey::ActionAddSubscription) => "サブスクリプション追加",
        (Language::ZhCn, TextKey::ActionAddManualNode) => "手动添加节点",
        (Language::En, TextKey::ActionAddManualNode) => "Add Manual Node",
        (Language::Ja, TextKey::ActionAddManualNode) => "ノードを手動追加",
        (Language::ZhCn, TextKey::ActionAddRule) => "添加规则",
        (Language::En, TextKey::ActionAddRule) => "Add Rule",
        (Language::Ja, TextKey::ActionAddRule) => "ルール追加",
        (Language::ZhCn, TextKey::ActionDisconnectAll) => "断开全部",
        (Language::En, TextKey::ActionDisconnectAll) => "Disconnect All",
        (Language::Ja, TextKey::ActionDisconnectAll) => "すべて切断",
        (Language::ZhCn, TextKey::ActionDisconnect) => "断开",
        (Language::En, TextKey::ActionDisconnect) => "Close",
        (Language::Ja, TextKey::ActionDisconnect) => "切断",
        (Language::ZhCn, TextKey::ActionExportDiagnostics) => "导出脱敏诊断包",
        (Language::En, TextKey::ActionExportDiagnostics) => "Export Redacted Diagnostics",
        (Language::Ja, TextKey::ActionExportDiagnostics) => "診断パッケージを出力",
        (Language::ZhCn, TextKey::ActionRepairNetwork) => "一键修复网络",
        (Language::En, TextKey::ActionRepairNetwork) => "Repair Network",
        (Language::Ja, TextKey::ActionRepairNetwork) => "ネットワーク修復",
        (Language::ZhCn, TextKey::ActionInstallHelper) => "注册特权服务",
        (Language::En, TextKey::ActionInstallHelper) => "Install Helper Service",
        (Language::Ja, TextKey::ActionInstallHelper) => "ヘルパーサービス登録",
        (Language::ZhCn, TextKey::ActionUninstallHelper) => "卸载特权服务",
        (Language::En, TextKey::ActionUninstallHelper) => "Uninstall Helper Service",
        (Language::Ja, TextKey::ActionUninstallHelper) => "ヘルパーサービス解除",
        (Language::ZhCn, TextKey::ActionCopy) => "复制",
        (Language::En, TextKey::ActionCopy) => "Copy",
        (Language::Ja, TextKey::ActionCopy) => "コピー",
        (Language::ZhCn, TextKey::ActionClear) => "清空",
        (Language::En, TextKey::ActionClear) => "Clear",
        (Language::Ja, TextKey::ActionClear) => "消去",
        (Language::ZhCn, TextKey::ActionPause) => "暂停",
        (Language::En, TextKey::ActionPause) => "Pause",
        (Language::Ja, TextKey::ActionPause) => "一時停止",
        (Language::ZhCn, TextKey::ActionResume) => "继续",
        (Language::En, TextKey::ActionResume) => "Resume",
        (Language::Ja, TextKey::ActionResume) => "再開",
        (Language::ZhCn, TextKey::OnboardingTitle) => "首次配置 TsubasaX",
        (Language::En, TextKey::OnboardingTitle) => "Set Up TsubasaX",
        (Language::Ja, TextKey::OnboardingTitle) => "TsubasaX 初期設定",
        (Language::ZhCn, TextKey::OnboardingSubtitle) => {
            "导入订阅链接、粘贴 tsubasa:// 节点或手动填写节点，即可启用系统代理（默认无需管理员权限）。"
        }
        (Language::En, TextKey::OnboardingSubtitle) => {
            "Import a subscription URL, paste a tsubasa:// URI, or add a node manually to start in System Proxy mode without elevation."
        }
        (Language::Ja, TextKey::OnboardingSubtitle) => {
            "サブスクリプション URL や tsubasa:// リンクを取り込むか手動でノードを追加すると、管理者権限なしでシステムプロキシを開始できます。"
        }
        (Language::ZhCn, TextKey::SettingsSectionGeneral) => "常规与外观",
        (Language::En, TextKey::SettingsSectionGeneral) => "General",
        (Language::Ja, TextKey::SettingsSectionGeneral) => "一般と外観",
        (Language::ZhCn, TextKey::SettingsSectionProxyNetwork) => "代理与网络",
        (Language::En, TextKey::SettingsSectionProxyNetwork) => "Proxy & Network",
        (Language::Ja, TextKey::SettingsSectionProxyNetwork) => "プロキシとネットワーク",
        (Language::ZhCn, TextKey::SettingsSectionDnsRules) => "DNS 与规则",
        (Language::En, TextKey::SettingsSectionDnsRules) => "DNS & Rules",
        (Language::Ja, TextKey::SettingsSectionDnsRules) => "DNS とルール",
        (Language::ZhCn, TextKey::SettingsSectionHelperRepair) => "特权服务与修复",
        (Language::En, TextKey::SettingsSectionHelperRepair) => "Helper & Repair",
        (Language::Ja, TextKey::SettingsSectionHelperRepair) => "サービスと修復",
        (Language::ZhCn, TextKey::SettingsSectionAboutUpdate) => "关于与更新",
        (Language::En, TextKey::SettingsSectionAboutUpdate) => "About & Updates",
        (Language::Ja, TextKey::SettingsSectionAboutUpdate) => "情報と更新",
        (Language::ZhCn, TextKey::SettingsAppearanceHeader) => "外观与显示",
        (Language::En, TextKey::SettingsAppearanceHeader) => "Appearance",
        (Language::Ja, TextKey::SettingsAppearanceHeader) => "外観と表示",
        (Language::ZhCn, TextKey::SettingsThemeTitle) => "外观主题",
        (Language::En, TextKey::SettingsThemeTitle) => "Theme",
        (Language::Ja, TextKey::SettingsThemeTitle) => "テーマ",
        (Language::ZhCn, TextKey::SettingsThemeSystem) => "跟随系统",
        (Language::En, TextKey::SettingsThemeSystem) => "System",
        (Language::Ja, TextKey::SettingsThemeSystem) => "システム",
        (Language::ZhCn, TextKey::SettingsThemeLight) => "浅色",
        (Language::En, TextKey::SettingsThemeLight) => "Light",
        (Language::Ja, TextKey::SettingsThemeLight) => "ライト",
        (Language::ZhCn, TextKey::SettingsThemeDark) => "深色",
        (Language::En, TextKey::SettingsThemeDark) => "Dark",
        (Language::Ja, TextKey::SettingsThemeDark) => "ダーク",
        (Language::ZhCn, TextKey::SettingsFontSizeTitle) => "字体大小",
        (Language::En, TextKey::SettingsFontSizeTitle) => "Font Size",
        (Language::Ja, TextKey::SettingsFontSizeTitle) => "文字サイズ",
        (Language::ZhCn, TextKey::SettingsStartupHeader) => "启动与窗口行为",
        (Language::En, TextKey::SettingsStartupHeader) => "Startup & Window",
        (Language::Ja, TextKey::SettingsStartupHeader) => "起動とウィンドウ動作",
        (Language::ZhCn, TextKey::SettingsLanguageTitle) => "界面语言",
        (Language::En, TextKey::SettingsLanguageTitle) => "Language",
        (Language::Ja, TextKey::SettingsLanguageTitle) => "表示言語",
        (Language::ZhCn, TextKey::SettingsLanguageSubtitle) => {
            "切换简体中文、English 或 日本語，立即生效"
        }
        (Language::En, TextKey::SettingsLanguageSubtitle) => {
            "Switch between Chinese, English, and Japanese immediately"
        }
        (Language::Ja, TextKey::SettingsLanguageSubtitle) => {
            "簡体字中国語・English・日本語を即時切り替え"
        }
        (Language::ZhCn, TextKey::SettingsProxyListenHeader) => "代理监听与入口",
        (Language::En, TextKey::SettingsProxyListenHeader) => "Proxy Listeners",
        (Language::Ja, TextKey::SettingsProxyListenHeader) => "プロキシ待受設定",
        (Language::ZhCn, TextKey::SettingsAllowLanTitle) => "允许局域网连接（Allow LAN）",
        (Language::En, TextKey::SettingsAllowLanTitle) => "Allow LAN Connections",
        (Language::Ja, TextKey::SettingsAllowLanTitle) => "LAN 接続を許可 (Allow LAN)",
        (Language::ZhCn, TextKey::SettingsDiagnosticsHeader) => "修复与诊断",
        (Language::En, TextKey::SettingsDiagnosticsHeader) => "Repair & Diagnostics",
        (Language::Ja, TextKey::SettingsDiagnosticsHeader) => "修復と診断",
        (Language::ZhCn, TextKey::ConnectionsScopeAll) => "全部",
        (Language::En, TextKey::ConnectionsScopeAll) => "All",
        (Language::Ja, TextKey::ConnectionsScopeAll) => "すべて",
        (Language::ZhCn, TextKey::ConnectionsScopeProxied) => "代理",
        (Language::En, TextKey::ConnectionsScopeProxied) => "Proxied",
        (Language::Ja, TextKey::ConnectionsScopeProxied) => "プロキシ",
        (Language::ZhCn, TextKey::ConnectionsScopeDirect) => "直连",
        (Language::En, TextKey::ConnectionsScopeDirect) => "Direct",
        (Language::Ja, TextKey::ConnectionsScopeDirect) => "直接",
        (Language::ZhCn, TextKey::ConnectionsViewDetail) => "明细",
        (Language::En, TextKey::ConnectionsViewDetail) => "Details",
        (Language::Ja, TextKey::ConnectionsViewDetail) => "明細",
        (Language::ZhCn, TextKey::ConnectionsViewByApp) => "按应用",
        (Language::En, TextKey::ConnectionsViewByApp) => "By App",
        (Language::Ja, TextKey::ConnectionsViewByApp) => "アプリ別",
        (Language::ZhCn, TextKey::ConnectionsSortPaused) => "已暂停排序",
        (Language::En, TextKey::ConnectionsSortPaused) => "Sorting Paused",
        (Language::Ja, TextKey::ConnectionsSortPaused) => "並び替え一時停止中",
        (Language::ZhCn, TextKey::ConnectionsSortPausedHint) => {
            "已暂停排序 · 移出列表区域自动恢复实时更新"
        }
        (Language::En, TextKey::ConnectionsSortPausedHint) => {
            "Sorting paused · Move pointer out to resume live ordering"
        }
        (Language::Ja, TextKey::ConnectionsSortPausedHint) => {
            "並び替え一時停止中 · ポインタを離すと自動再開します"
        }
        (Language::ZhCn, TextKey::ConnectionsColApp) => "应用",
        (Language::En, TextKey::ConnectionsColApp) => "App",
        (Language::Ja, TextKey::ConnectionsColApp) => "アプリ",
        (Language::ZhCn, TextKey::ConnectionsColTarget) => "目标",
        (Language::En, TextKey::ConnectionsColTarget) => "Target",
        (Language::Ja, TextKey::ConnectionsColTarget) => "宛先",
        (Language::ZhCn, TextKey::ConnectionsColOutbound) => "出口",
        (Language::En, TextKey::ConnectionsColOutbound) => "Outbound",
        (Language::Ja, TextKey::ConnectionsColOutbound) => "出口",
        (Language::ZhCn, TextKey::ConnectionsColDownload) => "下载",
        (Language::En, TextKey::ConnectionsColDownload) => "Download",
        (Language::Ja, TextKey::ConnectionsColDownload) => "受信",
        (Language::ZhCn, TextKey::ConnectionsColAction) => "操作",
        (Language::En, TextKey::ConnectionsColAction) => "Action",
        (Language::Ja, TextKey::ConnectionsColAction) => "操作",
        (Language::ZhCn, TextKey::ConnectionsColAppCount) => "应用 / 连接数",
        (Language::En, TextKey::ConnectionsColAppCount) => "App / Connections",
        (Language::Ja, TextKey::ConnectionsColAppCount) => "アプリ / 接続数",
        (Language::ZhCn, TextKey::ConnectionsColPrimaryOutbound) => "主出口 / 规则",
        (Language::En, TextKey::ConnectionsColPrimaryOutbound) => "Primary Outbound / Rule",
        (Language::Ja, TextKey::ConnectionsColPrimaryOutbound) => "主出口 / ルール",
        (Language::ZhCn, TextKey::ConnectionsColTrafficRate) => "流量 / 速率",
        (Language::En, TextKey::ConnectionsColTrafficRate) => "Traffic / Rate",
        (Language::Ja, TextKey::ConnectionsColTrafficRate) => "通信量 / 速度",
        (Language::ZhCn, TextKey::ConnectionsEmptyStoppedTitle) => "代理未运行",
        (Language::En, TextKey::ConnectionsEmptyStoppedTitle) => "Proxy Stopped",
        (Language::Ja, TextKey::ConnectionsEmptyStoppedTitle) => "プロキシ停止中",
        (Language::ZhCn, TextKey::ConnectionsEmptyStoppedDesc) => {
            "启动代理后可实时查看每个进程的活跃连接与路由决策路径"
        }
        (Language::En, TextKey::ConnectionsEmptyStoppedDesc) => {
            "Start the proxy to inspect live connections and routing decisions per process"
        }
        (Language::Ja, TextKey::ConnectionsEmptyStoppedDesc) => {
            "プロキシを開始するとプロセスごとのアクティブ接続と経路を確認できます"
        }
        (Language::ZhCn, TextKey::ConnectionsEmptyActiveTitle) => "暂无活跃连接",
        (Language::En, TextKey::ConnectionsEmptyActiveTitle) => "No Active Connections",
        (Language::Ja, TextKey::ConnectionsEmptyActiveTitle) => "アクティブな接続はありません",
        (Language::ZhCn, TextKey::ConnectionsEmptyActiveDesc) => "当前没有正在传输的网络会话",
        (Language::En, TextKey::ConnectionsEmptyActiveDesc) => {
            "There are currently no active network sessions"
        }
        (Language::Ja, TextKey::ConnectionsEmptyActiveDesc) => "現在通信中のセッションはありません",
        (Language::ZhCn, TextKey::ConnectionsEmptyFilteredDesc) => "没有匹配当前筛选条件的连接",
        (Language::En, TextKey::ConnectionsEmptyFilteredDesc) => {
            "No connections match the current filter"
        }
        (Language::Ja, TextKey::ConnectionsEmptyFilteredDesc) => "条件に一致する接続がありません",
        (Language::ZhCn, TextKey::PoliciesTabGroups) => "策略组",
        (Language::En, TextKey::PoliciesTabGroups) => "Groups",
        (Language::Ja, TextKey::PoliciesTabGroups) => "グループ",
        (Language::ZhCn, TextKey::PoliciesTabNodes) => "节点管理",
        (Language::En, TextKey::PoliciesTabNodes) => "Nodes",
        (Language::Ja, TextKey::PoliciesTabNodes) => "ノード",
        (Language::ZhCn, TextKey::PoliciesTabSubscriptions) => "订阅源",
        (Language::En, TextKey::PoliciesTabSubscriptions) => "Subscriptions",
        (Language::Ja, TextKey::PoliciesTabSubscriptions) => "サブスクリプション",
        (Language::ZhCn, TextKey::RulesTabCustom) => "自定义规则",
        (Language::En, TextKey::RulesTabCustom) => "Custom Rules",
        (Language::Ja, TextKey::RulesTabCustom) => "カスタムルール",
        (Language::ZhCn, TextKey::RulesTabRuleSets) => "规则集",
        (Language::En, TextKey::RulesTabRuleSets) => "Rule Sets",
        (Language::Ja, TextKey::RulesTabRuleSets) => "ルールセット",
        (Language::ZhCn, TextKey::RulesTabTry) => "规则试算",
        (Language::En, TextKey::RulesTabTry) => "Rule Test",
        (Language::Ja, TextKey::RulesTabTry) => "ルール試算",
        (Language::ZhCn, TextKey::RulesTabDnsLog) => "DNS 决策",
        (Language::En, TextKey::RulesTabDnsLog) => "DNS Log",
        (Language::Ja, TextKey::RulesTabDnsLog) => "DNS ログ",
        (Language::ZhCn, TextKey::LogsFilterAll) => "全部",
        (Language::En, TextKey::LogsFilterAll) => "All",
        (Language::Ja, TextKey::LogsFilterAll) => "すべて",
        (Language::ZhCn, TextKey::LogsFilterInfo) => "信息",
        (Language::En, TextKey::LogsFilterInfo) => "Info",
        (Language::Ja, TextKey::LogsFilterInfo) => "情報",
        (Language::ZhCn, TextKey::LogsFilterWarning) => "警告",
        (Language::En, TextKey::LogsFilterWarning) => "Warn",
        (Language::Ja, TextKey::LogsFilterWarning) => "警告",
        (Language::ZhCn, TextKey::LogsFilterError) => "错误",
        (Language::En, TextKey::LogsFilterError) => "Error",
        (Language::Ja, TextKey::LogsFilterError) => "エラー",
        (Language::ZhCn, TextKey::LogsEmptyTitle) => "暂无日志记录",
        (Language::En, TextKey::LogsEmptyTitle) => "No Logs Yet",
        (Language::Ja, TextKey::LogsEmptyTitle) => "ログはありません",
        (Language::ZhCn, TextKey::LanDevicesTitle) => "局域网设备密钥",
        (Language::En, TextKey::LanDevicesTitle) => "LAN Device Keys",
        (Language::Ja, TextKey::LanDevicesTitle) => "LAN デバイスキー",
        (Language::ZhCn, TextKey::LanDevicesSubtitle) => {
            "为电视、游戏机等局域网设备颁发独立 256-bit 访问密钥并限制仅私有网段接入"
        }
        (Language::En, TextKey::LanDevicesSubtitle) => {
            "Issue per-device 256-bit proxy keys restricted to private LAN subnets"
        }
        (Language::Ja, TextKey::LanDevicesSubtitle) => {
            "LAN 内の機器ごとに 256-bit 認証キーを発行しプライベート網のみ許可"
        }
        (Language::ZhCn, TextKey::LanDevicesAdd) => "添加设备",
        (Language::En, TextKey::LanDevicesAdd) => "Add Device",
        (Language::Ja, TextKey::LanDevicesAdd) => "デバイス追加",
        (Language::ZhCn, TextKey::LanDevicesEmpty) => {
            "尚未添加局域网设备密钥（当前允许私有局域网免密接入）"
        }
        (Language::En, TextKey::LanDevicesEmpty) => {
            "No LAN device keys yet (private LAN devices currently connect without credentials)"
        }
        (Language::Ja, TextKey::LanDevicesEmpty) => {
            "LAN デバイスキーは未登録です（現在はプライベート LAN から認証なしで接続可能）"
        }
        (Language::ZhCn, TextKey::LanDevicesShowQr) => "二维码",
        (Language::En, TextKey::LanDevicesShowQr) => "QR Code",
        (Language::Ja, TextKey::LanDevicesShowQr) => "QR コード",
        (Language::ZhCn, TextKey::LanDevicesRevoke) => "吊销",
        (Language::En, TextKey::LanDevicesRevoke) => "Revoke",
        (Language::Ja, TextKey::LanDevicesRevoke) => "失効",
        (Language::ZhCn, TextKey::MeshAllowRemoteManage) => "允许网内管理设备远程控制本机",
        (Language::En, TextKey::MeshAllowRemoteManage) => {
            "Allow remote management from mesh admins"
        }
        (Language::Ja, TextKey::MeshAllowRemoteManage) => "メッシュ管理者からのリモート管理を許可",
        (Language::ZhCn, TextKey::MeshAllowRemoteManageHint) => {
            "默认关闭；开启后仅授予已持管理证书的设备查询状态与安全切出口（含 60 秒失联自动回滚）"
        }
        (Language::En, TextKey::MeshAllowRemoteManageHint) => {
            "Disabled by default; grants authorized mesh admins status view and rollback-safe exit switching"
        }
        (Language::Ja, TextKey::MeshAllowRemoteManageHint) => {
            "既定オフ。許可された管理者のみ状態参照と 60 秒自動ロールバック付き出口切替が可能"
        }
        (Language::ZhCn, TextKey::MeshRemoteSectionTitle) => "远程查看",
        (Language::En, TextKey::MeshRemoteSectionTitle) => "Remote Management",
        (Language::Ja, TextKey::MeshRemoteSectionTitle) => "リモート管理",
        (Language::ZhCn, TextKey::MeshRemoteDenied) => "对方未开启远程管理",
        (Language::En, TextKey::MeshRemoteDenied) => "Remote management is disabled on peer",
        (Language::Ja, TextKey::MeshRemoteDenied) => "相手側でリモート管理が無効です",
        (Language::ZhCn, TextKey::MeshRemoteRefresh) => "刷新远端状态",
        (Language::En, TextKey::MeshRemoteRefresh) => "Refresh Remote Status",
        (Language::Ja, TextKey::MeshRemoteRefresh) => "リモート状態を更新",
        (Language::ZhCn, TextKey::MeshRemoteModeLabel) => "远端模式",
        (Language::En, TextKey::MeshRemoteModeLabel) => "Remote Mode",
        (Language::Ja, TextKey::MeshRemoteModeLabel) => "リモートモード",
        (Language::ZhCn, TextKey::MeshRemoteDefaultExitLabel) => "远端默认出口",
        (Language::En, TextKey::MeshRemoteDefaultExitLabel) => "Remote Default Exit",
        (Language::Ja, TextKey::MeshRemoteDefaultExitLabel) => "既定出口",
        (Language::ZhCn, TextKey::MeshRemoteActiveConnsLabel) => "远端活跃连接",
        (Language::En, TextKey::MeshRemoteActiveConnsLabel) => "Remote Active Connections",
        (Language::Ja, TextKey::MeshRemoteActiveConnsLabel) => "アクティブ接続数",
        (Language::ZhCn, TextKey::MeshRemoteVersionLabel) => "远端版本",
        (Language::En, TextKey::MeshRemoteVersionLabel) => "Remote Version",
        (Language::Ja, TextKey::MeshRemoteVersionLabel) => "バージョン",
        (Language::ZhCn, TextKey::MeshRemoteServerUsersLabel) => "服务端在线用户",
        (Language::En, TextKey::MeshRemoteServerUsersLabel) => "Server Users",
        (Language::Ja, TextKey::MeshRemoteServerUsersLabel) => "サーバー利用者",
        (Language::ZhCn, TextKey::MeshRemoteServerFlowsLabel) => "服务端活跃流",
        (Language::En, TextKey::MeshRemoteServerFlowsLabel) => "Server Active Flows",
        (Language::Ja, TextKey::MeshRemoteServerFlowsLabel) => "アクティブフロー",
        (Language::ZhCn, TextKey::MeshInboundDiscoveryHeader) => "本机入站与连接",
        (Language::En, TextKey::MeshInboundDiscoveryHeader) => "Local Inbound & Discovery",
        (Language::Ja, TextKey::MeshInboundDiscoveryHeader) => "ローカル受信と接続",
        (Language::ZhCn, TextKey::MeshExitsHeader) => "选择出口（出站）",
        (Language::En, TextKey::MeshExitsHeader) => "Mesh Exits (Outbound)",
        (Language::Ja, TextKey::MeshExitsHeader) => "メッシュ出口（送信）",
        (Language::ZhCn, TextKey::WinDivertMissingTitle) => "FakeTCP 驱动检测提示",
        (Language::En, TextKey::WinDivertMissingTitle) => "FakeTCP WinDivert Notice",
        (Language::Ja, TextKey::WinDivertMissingTitle) => "FakeTCP WinDivert 通知",
        (Language::ZhCn, TextKey::WinDivertReady) => "已就绪（驱动与特权服务正常）",
        (Language::En, TextKey::WinDivertReady) => "Ready (Driver & Helper active)",
        (Language::Ja, TextKey::WinDivertReady) => "準備完了（ドライバ・サービス正常）",
        (Language::ZhCn, TextKey::MetricsEndpointTitle) => "本地指标端点 (/metrics)",
        (Language::En, TextKey::MetricsEndpointTitle) => "Local Metrics Endpoint (/metrics)",
        (Language::Ja, TextKey::MetricsEndpointTitle) => "ローカル指標エンドポイント (/metrics)",
        (Language::ZhCn, TextKey::NodeEditorSniPlaceholder) => "可选",
        (Language::En, TextKey::NodeEditorSniPlaceholder) => "Optional",
        (Language::Ja, TextKey::NodeEditorSniPlaceholder) => "任意",
        (Language::ZhCn, TextKey::NodeEditorSniLookHint) => {
            "留空将自动从内置站点选择，检测到 SNI 拦截时自动更换站点。"
        }
        (Language::En, TextKey::NodeEditorSniLookHint) => {
            "Leave empty to select a built-in site automatically and switch if SNI blocking is detected."
        }
        (Language::Ja, TextKey::NodeEditorSniLookHint) => {
            "空欄時は内蔵サイトから自動選択し、SNI 遮断を検知すると自動で切り替えます。"
        }
        (Language::ZhCn, TextKey::NodeSummaryLookQuicAuto) => "QUIC 伪装（自动选站）",
        (Language::En, TextKey::NodeSummaryLookQuicAuto) => "QUIC Look (Auto Site)",
        (Language::Ja, TextKey::NodeSummaryLookQuicAuto) => "QUIC 偽装（自動選択）",
        (Language::ZhCn, TextKey::NodeSummaryLookTlsAuto) => "TLS 伪装（自动选站）",
        (Language::En, TextKey::NodeSummaryLookTlsAuto) => "TLS Look (Auto Site)",
        (Language::Ja, TextKey::NodeSummaryLookTlsAuto) => "TLS 偽装（自動選択）",
        (Language::ZhCn, TextKey::NodeSummaryLookQuic) => "QUIC 伪装",
        (Language::En, TextKey::NodeSummaryLookQuic) => "QUIC Look",
        (Language::Ja, TextKey::NodeSummaryLookQuic) => "QUIC 偽装",
        (Language::ZhCn, TextKey::NodeSummaryLookTls) => "TLS 伪装",
        (Language::En, TextKey::NodeSummaryLookTls) => "TLS Look",
        (Language::Ja, TextKey::NodeSummaryLookTls) => "TLS 偽装",
        (Language::ZhCn, TextKey::ProtocolUdpOverStreamLabel) => "UDP 经流传输（udp_over_stream）",
        (Language::En, TextKey::ProtocolUdpOverStreamLabel) => "UDP over Stream (udp_over_stream)",
        (Language::Ja, TextKey::ProtocolUdpOverStreamLabel) => {
            "ストリーム経由 UDP（udp_over_stream）"
        }
        (Language::ZhCn, TextKey::ProtocolUdpOverStreamHint) => {
            "仅在服务端无法转发 UDP 时启用（需 v313+ 服务端）；开启后游戏与语音通话直连可能受限。"
        }
        (Language::En, TextKey::ProtocolUdpOverStreamHint) => {
            "Enable only when the server cannot forward UDP (requires v313+ server); direct gaming and voice connections may be restricted."
        }
        (Language::Ja, TextKey::ProtocolUdpOverStreamHint) => {
            "サーバーが UDP を転送できない場合のみ有効化（v313+ サーバーが必要）。有効時はゲームや通話の直接接続が制限される場合があります。"
        }
        (Language::ZhCn, TextKey::TelemetryLookCutSitesLabel) => "已规避拦截站点",
        (Language::En, TextKey::TelemetryLookCutSitesLabel) => "Bypassed Blocked Sites",
        (Language::Ja, TextKey::TelemetryLookCutSitesLabel) => "回避済みの遮断サイト",
        (Language::ZhCn, TextKey::MeshNodeNameRuleHint) => {
            "仅支持小写英文字母、数字与连字符（1–63 字符，首尾不能为连字符），将作为 <名称>.internal 访问。"
        }
        (Language::En, TextKey::MeshNodeNameRuleHint) => {
            "Lowercase letters, digits, and hyphens only (1-63 chars, cannot start or end with a hyphen). Used as <name>.internal."
        }
        (Language::Ja, TextKey::MeshNodeNameRuleHint) => {
            "小文字英数字とハイフンのみ（1〜63 文字、先頭・末尾のハイフン不可）。<名前>.internal として使用されます。"
        }
        (Language::ZhCn, TextKey::MeshNodeNameInvalidEmpty) => "请输入设备名称",
        (Language::En, TextKey::MeshNodeNameInvalidEmpty) => "Please enter a device name",
        (Language::Ja, TextKey::MeshNodeNameInvalidEmpty) => "デバイス名を入力してください",
        (Language::ZhCn, TextKey::MeshNodeNameInvalidTooLong) => "设备名称不能超过 63 个字符",
        (Language::En, TextKey::MeshNodeNameInvalidTooLong) => {
            "Device name must be 63 characters or fewer"
        }
        (Language::Ja, TextKey::MeshNodeNameInvalidTooLong) => {
            "デバイス名は 63 文字以内にしてください"
        }
        (Language::ZhCn, TextKey::MeshNodeNameInvalidChars) => {
            "设备名称仅允许小写字母（a-z）、数字（0-9）与连字符（-）"
        }
        (Language::En, TextKey::MeshNodeNameInvalidChars) => {
            "Device name may only contain lowercase letters (a-z), digits (0-9), and hyphens (-)"
        }
        (Language::Ja, TextKey::MeshNodeNameInvalidChars) => {
            "デバイス名は小文字英字（a-z）、数字（0-9）、ハイフン（-）のみ使用できます"
        }
        (Language::ZhCn, TextKey::MeshNodeNameInvalidHyphen) => {
            "设备名称不能以连字符（-）开头或结尾"
        }
        (Language::En, TextKey::MeshNodeNameInvalidHyphen) => {
            "Device name cannot start or end with a hyphen (-)"
        }
        (Language::Ja, TextKey::MeshNodeNameInvalidHyphen) => {
            "デバイス名の先頭および末尾にハイフン（-）は使用できません"
        }
        (Language::ZhCn, TextKey::MeshNodeNameApplySuggestion) => "使用建议名称",
        (Language::En, TextKey::MeshNodeNameApplySuggestion) => "Use suggested name",
        (Language::Ja, TextKey::MeshNodeNameApplySuggestion) => "推奨名を適用",
        (Language::ZhCn, TextKey::MeshErrInvalidNodeName) => {
            "设备名称格式无效：仅支持小写字母、数字和连字符（1–63 字符，首尾不能为连字符）"
        }
        (Language::En, TextKey::MeshErrInvalidNodeName) => {
            "Invalid device name: use 1-63 lowercase letters, digits, and hyphens without leading or trailing hyphens"
        }
        (Language::Ja, TextKey::MeshErrInvalidNodeName) => {
            "デバイス名の形式が無効です：小文字英数字とハイフン（1〜63 文字、先頭・末尾のハイフン不可）を使用してください"
        }
        (Language::ZhCn, TextKey::MeshErrNameConflict) => {
            "设备名称已被网络中其他设备占用，请更换其他名称"
        }
        (Language::En, TextKey::MeshErrNameConflict) => {
            "This device name is already in use on the network; choose another name"
        }
        (Language::Ja, TextKey::MeshErrNameConflict) => {
            "このデバイス名はネットワーク内で既に使用されています。別の名前を指定してください"
        }
        (Language::ZhCn, TextKey::MeshErrAlreadyJoined) => {
            "本机已加入主设备网络，如需切换请先退出当前网络"
        }
        (Language::En, TextKey::MeshErrAlreadyJoined) => {
            "This device has already joined a primary network; leave it first before switching"
        }
        (Language::Ja, TextKey::MeshErrAlreadyJoined) => {
            "このデバイスは既にメインネットワークに参加しています。切り替えるには先に退出してください"
        }
        (Language::ZhCn, TextKey::MeshErrNotJoined) => "当前未加入目标设备网络或该网络不存在",
        (Language::En, TextKey::MeshErrNotJoined) => {
            "Not joined to the target network, or the network no longer exists"
        }
        (Language::Ja, TextKey::MeshErrNotJoined) => {
            "対象のデバイスネットワークに参加していないか、存在しません"
        }
        (Language::ZhCn, TextKey::MeshErrInvalidJoinLine) => {
            "邀请码或临时分享链接无效、已过期或格式不正确"
        }
        (Language::En, TextKey::MeshErrInvalidJoinLine) => {
            "Invitation or temporary share link is invalid, expired, or malformed"
        }
        (Language::Ja, TextKey::MeshErrInvalidJoinLine) => {
            "招待コードまたは一時共有リンクが無効、期限切れ、または形式が正しくありません"
        }
        (Language::ZhCn, TextKey::MeshErrNotConfigured) => {
            "设备组网模块尚未就绪，请重新开启连接后再试"
        }
        (Language::En, TextKey::MeshErrNotConfigured) => {
            "Mesh networking module is not ready; restart the connection and try again"
        }
        (Language::Ja, TextKey::MeshErrNotConfigured) => {
            "デバイスネットワーク機能が未準備です。接続を再起動してからお試しください"
        }
        (Language::ZhCn, TextKey::MeshErrOwnerKeyRequired) => {
            "本机当前无管理员权限，请填写所有者根密钥后重试"
        }
        (Language::En, TextKey::MeshErrOwnerKeyRequired) => {
            "This device lacks admin rights; provide the owner key and try again"
        }
        (Language::Ja, TextKey::MeshErrOwnerKeyRequired) => {
            "このデバイスには管理者権限がありません。所有者ルートキーを入力して再試行してください"
        }
        (Language::ZhCn, TextKey::MeshErrInvalidRequest) => "请求参数无效，请检查输入内容后重试",
        (Language::En, TextKey::MeshErrInvalidRequest) => {
            "Invalid request parameters; check your input and try again"
        }
        (Language::Ja, TextKey::MeshErrInvalidRequest) => {
            "リクエストパラメータが無効です。入力内容を確認して再試行してください"
        }
        (Language::ZhCn, TextKey::MeshErrIo) => "读写本地组网状态失败，请检查磁盘空间与目录权限",
        (Language::En, TextKey::MeshErrIo) => {
            "Failed to read or write local mesh state; check disk space and permissions"
        }
        (Language::Ja, TextKey::MeshErrIo) => {
            "ローカルのネットワーク状態の読み書きに失敗しました。空き容量と権限を確認してください"
        }
        (Language::ZhCn, TextKey::MeshErrConnectionFailed) => {
            "无法连接本地核心控制接口，请确认代理核心已启动"
        }
        (Language::En, TextKey::MeshErrConnectionFailed) => {
            "Unable to reach the local core control API; ensure the core is running"
        }
        (Language::Ja, TextKey::MeshErrConnectionFailed) => {
            "ローカルコア制御 API に接続できません。コアが起動しているか確認してください"
        }
        (Language::ZhCn, TextKey::MeshCoreStoppedTitle) => "核心未启动",
        (Language::En, TextKey::MeshCoreStoppedTitle) => "Core Not Running",
        (Language::Ja, TextKey::MeshCoreStoppedTitle) => "コア停止中",
        (Language::ZhCn, TextKey::MeshCoreStoppedDesc) => {
            "检测到本地已加入的设备网络，开启连接后将自动恢复设备组网与在线状态。"
        }
        (Language::En, TextKey::MeshCoreStoppedDesc) => {
            "A saved local mesh network was detected. Start the connection to restore mesh connectivity and peer status."
        }
        (Language::Ja, TextKey::MeshCoreStoppedDesc) => {
            "保存済みのデバイスネットワークが検出されました。接続を開始するとメッシュ通信とオンライン状態が復元されます。"
        }
        (Language::ZhCn, TextKey::MeshCoreStoppedAction) => "开启连接并恢复组网",
        (Language::En, TextKey::MeshCoreStoppedAction) => "Start Connection & Restore Mesh",
        (Language::Ja, TextKey::MeshCoreStoppedAction) => "接続を開始して復元",
        (Language::ZhCn, TextKey::MeshSystemProxyBannerTitle) => "当前为系统代理模式",
        (Language::En, TextKey::MeshSystemProxyBannerTitle) => "System Proxy Mode Active",
        (Language::Ja, TextKey::MeshSystemProxyBannerTitle) => "システムプロキシモードで動作中",
        (Language::ZhCn, TextKey::MeshSystemProxyBannerDesc) => {
            "仅遵守系统代理的 HTTP/SOCKS 应用可访问 *.internal；SSH、SMB、RDP 及 10.x.x.x 内网直连需切换至 TUN 模式。"
        }
        (Language::En, TextKey::MeshSystemProxyBannerDesc) => {
            "Only proxy-aware HTTP/SOCKS apps can reach *.internal. Switch to TUN mode for SSH, SMB, RDP, and direct 10.x.x.x mesh IP access."
        }
        (Language::Ja, TextKey::MeshSystemProxyBannerDesc) => {
            "プロキシ対応の HTTP/SOCKS アプリのみ *.internal に到達できます。SSH・SMB・RDP や 10.x.x.x 直結には TUN モードへの切替が必要です。"
        }
        (Language::ZhCn, TextKey::MeshSystemProxyBannerSwitchTun) => "切换至 TUN 模式",
        (Language::En, TextKey::MeshSystemProxyBannerSwitchTun) => "Switch to TUN Mode",
        (Language::Ja, TextKey::MeshSystemProxyBannerSwitchTun) => "TUN モードに切替",
        (Language::ZhCn, TextKey::MeshAddDeviceButton) => "添加设备",
        (Language::En, TextKey::MeshAddDeviceButton) => "Add Device",
        (Language::Ja, TextKey::MeshAddDeviceButton) => "デバイスを追加",
        (Language::ZhCn, TextKey::MeshAcceptShareButton) => "接收他人临时分享",
        (Language::En, TextKey::MeshAcceptShareButton) => "Accept Temporary Share",
        (Language::Ja, TextKey::MeshAcceptShareButton) => "一時共有を受け取る",
        (Language::ZhCn, TextKey::MeshOnboardingStep1) => "1. 在第 1 台设备创建私有网络",
        (Language::En, TextKey::MeshOnboardingStep1) => {
            "1. Create a private network on your first device"
        }
        (Language::Ja, TextKey::MeshOnboardingStep1) => {
            "1. 1 台目のデバイスでプライベートネットワークを作成"
        }
        (Language::ZhCn, TextKey::MeshOnboardingStep2) => "2. 在其他设备扫码或粘贴邀请码加入",
        (Language::En, TextKey::MeshOnboardingStep2) => {
            "2. Join from other devices via QR code or invite link"
        }
        (Language::Ja, TextKey::MeshOnboardingStep2) => {
            "2. 他のデバイスから QR コードまたは招待リンクで参加"
        }
        (Language::ZhCn, TextKey::MeshOnboardingStep3) => {
            "3. 通过 <设备名>.internal 互访服务或共用代理出口"
        }
        (Language::En, TextKey::MeshOnboardingStep3) => {
            "3. Reach services via <name>.internal or share exit nodes"
        }
        (Language::Ja, TextKey::MeshOnboardingStep3) => {
            "3. <デバイス名>.internal でサービスへアクセス・出口を共有"
        }
        (Language::ZhCn, TextKey::MeshCreatePrimaryButton) => "创建我的网络（第 1 台设备）",
        (Language::En, TextKey::MeshCreatePrimaryButton) => "Create My Network (1st Device)",
        (Language::Ja, TextKey::MeshCreatePrimaryButton) => "ネットワークを作成（1 台目）",
        (Language::ZhCn, TextKey::MeshJoinSecondaryButton) => "加入已有网络（其他设备）",
        (Language::En, TextKey::MeshJoinSecondaryButton) => "Join Existing Network (Other Device)",
        (Language::Ja, TextKey::MeshJoinSecondaryButton) => "既存ネットワークに参加（他の端末）",
        (Language::ZhCn, TextKey::MeshOwnerKeySaveAndAddDevice) => "保存并立即添加其他设备",
        (Language::En, TextKey::MeshOwnerKeySaveAndAddDevice) => "Saved, Add Another Device",
        (Language::Ja, TextKey::MeshOwnerKeySaveAndAddDevice) => "保存して他のデバイスを追加",
        (Language::ZhCn, TextKey::MeshInviteAdvancedToggle) => "高级选项（手动填写所有者密钥）",
        (Language::En, TextKey::MeshInviteAdvancedToggle) => "Advanced (Owner Key Override)",
        (Language::Ja, TextKey::MeshInviteAdvancedToggle) => "詳細設定（所有者ルートキー）",
        (Language::ZhCn, TextKey::MeshServerGuidanceTitle) => {
            "公网服务器接入指引（VPS / 中转锚点）"
        }
        (Language::En, TextKey::MeshServerGuidanceTitle) => "Public Server Onboarding (VPS Anchor)",
        (Language::Ja, TextKey::MeshServerGuidanceTitle) => "公開サーバー接続ガイド（VPS 中継）",
        (Language::ZhCn, TextKey::MeshServerGuidanceCopy) => "复制服务器接入指引",
        (Language::En, TextKey::MeshServerGuidanceCopy) => "Copy Server Setup Guide",
        (Language::Ja, TextKey::MeshServerGuidanceCopy) => "サーバー設定ガイドをコピー",
        (Language::ZhCn, TextKey::MeshDiagNeedsDhtTitle) => "需要开启无服务器穿透以发现设备",
        (Language::En, TextKey::MeshDiagNeedsDhtTitle) => {
            "Enable Serverless Discovery to Find Peers"
        }
        (Language::Ja, TextKey::MeshDiagNeedsDhtTitle) => {
            "デバイス検出にはサーバーレス透過が必要です"
        }
        (Language::ZhCn, TextKey::MeshDiagNeedsDhtDesc) => {
            "当前网络未配置公网服务器节点，开启无服务器穿透后才能发现并连接其他设备。"
        }
        (Language::En, TextKey::MeshDiagNeedsDhtDesc) => {
            "No public server anchor is configured in this network. Enable serverless discovery (DHT) to locate and connect peers."
        }
        (Language::Ja, TextKey::MeshDiagNeedsDhtDesc) => {
            "公開サーバーノードが未設定のため、他のデバイスを検出するにはサーバーレス透過を有効にしてください。"
        }
        (Language::ZhCn, TextKey::MeshDiagNeedsDhtAction) => "开启无服务器穿透",
        (Language::En, TextKey::MeshDiagNeedsDhtAction) => "Enable Discovery",
        (Language::Ja, TextKey::MeshDiagNeedsDhtAction) => "サーバーレス透過を有効化",
        (Language::ZhCn, TextKey::MeshDiagSuggestAnchorTitle) => {
            "建议添加一台公网服务器作为稳定锚点"
        }
        (Language::En, TextKey::MeshDiagSuggestAnchorTitle) => {
            "Consider Adding a Public Server Anchor"
        }
        (Language::Ja, TextKey::MeshDiagSuggestAnchorTitle) => {
            "安定した接続のため公開サーバーの追加を推奨"
        }
        (Language::ZhCn, TextKey::MeshDiagSuggestAnchorDesc) => {
            "无服务器穿透受路由器或宽带 NAT 限制时可能无法直连，添加一台公网 VPS 可提供稳定握手与中转。"
        }
        (Language::En, TextKey::MeshDiagSuggestAnchorDesc) => {
            "Serverless discovery may be blocked by strict router or ISP NAT. Add a public VPS node for reliable handshakes and relay."
        }
        (Language::Ja, TextKey::MeshDiagSuggestAnchorDesc) => {
            "ルーターや回線の NAT 制限により直結できない場合があります。公開 VPS を追加すると安定した中継が可能になります。"
        }
        (Language::ZhCn, TextKey::MeshDiagSuggestAnchorAction) => "添加服务器节点",
        (Language::En, TextKey::MeshDiagSuggestAnchorAction) => "Add Server Node",
        (Language::Ja, TextKey::MeshDiagSuggestAnchorAction) => "サーバーノードを追加",
        (Language::ZhCn, TextKey::MeshPeerSyncingName) => "等待同步设备名",
        (Language::En, TextKey::MeshPeerSyncingName) => "Syncing device name",
        (Language::Ja, TextKey::MeshPeerSyncingName) => "デバイス名同期中",
        (Language::ZhCn, TextKey::MeshPeerStateSelf) => "本机",
        (Language::En, TextKey::MeshPeerStateSelf) => "This Device",
        (Language::Ja, TextKey::MeshPeerStateSelf) => "この端末",
        (Language::ZhCn, TextKey::MeshPeerStateAwaitingHandshake) => "等待首次握手",
        (Language::En, TextKey::MeshPeerStateAwaitingHandshake) => "Awaiting First Handshake",
        (Language::Ja, TextKey::MeshPeerStateAwaitingHandshake) => "初回ハンドシェイク待ち",
        (Language::ZhCn, TextKey::MeshPeerStateOffline) => "离线",
        (Language::En, TextKey::MeshPeerStateOffline) => "Offline",
        (Language::Ja, TextKey::MeshPeerStateOffline) => "オフライン",
        (Language::ZhCn, TextKey::MeshPeerAwaitingInsideIp) => "等待握手分配内网 IP",
        (Language::En, TextKey::MeshPeerAwaitingInsideIp) => "Awaiting mesh IP assignment",
        (Language::Ja, TextKey::MeshPeerAwaitingInsideIp) => "内網 IP 割り当て待ち",
        (Language::ZhCn, TextKey::MeshLocalServicesTitle) => "本机对外暴露服务",
        (Language::En, TextKey::MeshLocalServicesTitle) => "Exposed Local Services",
        (Language::Ja, TextKey::MeshLocalServicesTitle) => "公開中のローカルサービス",
        (Language::ZhCn, TextKey::MeshLocalServicesDisabledHint) => {
            "开启「本机服务共享」后，此处将显示可供同网设备访问的非回环端口。"
        }
        (Language::En, TextKey::MeshLocalServicesDisabledHint) => {
            "Enable local service sharing to view non-loopback ports reachable by peers."
        }
        (Language::Ja, TextKey::MeshLocalServicesDisabledHint) => {
            "ローカルサービス共有を有効にすると、他端末からアクセス可能なポートが表示されます。"
        }
        (Language::ZhCn, TextKey::MeshLocalServicesLoopbackNote) => {
            "仅监听 127.0.0.1 / ::1 的本地端口不会对外暴露。"
        }
        (Language::En, TextKey::MeshLocalServicesLoopbackNote) => {
            "Ports bound only to 127.0.0.1 / ::1 are never exposed."
        }
        (Language::Ja, TextKey::MeshLocalServicesLoopbackNote) => {
            "127.0.0.1 / ::1 のみで待ち受けるポートは公開されません。"
        }
        (Language::ZhCn, TextKey::MeshCopyInsideIpTooltip) => "复制内网 IP",
        (Language::En, TextKey::MeshCopyInsideIpTooltip) => "Copy Mesh IP",
        (Language::Ja, TextKey::MeshCopyInsideIpTooltip) => "内網 IP をコピー",
    }
}

#[must_use]
#[allow(clippy::cast_precision_loss)]
pub fn format_bytes(bytes: u64) -> String {
    const KIB: f64 = 1024.0;
    const MIB: f64 = 1024.0 * 1024.0;
    const GIB: f64 = 1024.0 * 1024.0 * 1024.0;

    let value = bytes as f64;
    if value >= GIB {
        format!("{:.2} GiB", value / GIB)
    } else if value >= MIB {
        format!("{:.2} MiB", value / MIB)
    } else if value >= KIB {
        format!("{:.1} KiB", value / KIB)
    } else {
        format!("{bytes} B")
    }
}

#[must_use]
pub fn format_speed(bytes_per_sec: u64) -> String {
    format!("{}/s", format_bytes(bytes_per_sec))
}

#[must_use]
#[allow(clippy::cast_precision_loss)]
pub fn split_speed(bytes_per_sec: u64) -> (String, &'static str) {
    const KIB: f64 = 1024.0;
    const MIB: f64 = 1024.0 * 1024.0;
    const GIB: f64 = 1024.0 * 1024.0 * 1024.0;

    let value = bytes_per_sec as f64;
    if value >= GIB {
        (format!("{:.2}", value / GIB), "GiB/s")
    } else if value >= MIB {
        (format!("{:.1}", value / MIB), "MiB/s")
    } else if value >= KIB {
        (format!("{:.1}", value / KIB), "KiB/s")
    } else {
        (bytes_per_sec.to_string(), "B/s")
    }
}

#[must_use]
pub fn format_uptime(elapsed: std::time::Duration) -> String {
    let total_secs = elapsed.as_secs();
    let hours = total_secs / 3600;
    let mins = (total_secs % 3600) / 60;
    let secs = total_secs % 60;
    format!("{hours:02}:{mins:02}:{secs:02}")
}

#[must_use]
pub fn format_latency(delay_ms: Option<u16>, lang: Language) -> String {
    match classify_latency(delay_ms) {
        LatencyTier::Timeout => match lang {
            Language::ZhCn => "超时".to_string(),
            Language::En => "Timeout".to_string(),
            Language::Ja => "タイムアウト".to_string(),
        },
        LatencyTier::Good | LatencyTier::Fair | LatencyTier::Poor => {
            format!("{} ms", delay_ms.unwrap_or_default())
        }
    }
}

#[must_use]
pub fn format_percent(ratio: f64) -> String {
    format!("{:.1}%", (ratio * 100.0).clamp(0.0, 100.0))
}
