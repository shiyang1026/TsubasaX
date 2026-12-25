use crate::model::{Language, LatencyTier, classify_latency};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TextKey {
    AppTitle,
    NavOverview,
    NavPolicies,
    NavRules,
    NavConnections,
    NavLogs,
    NavSettings,
    StatusConnected,
    StatusConnecting,
    StatusDisconnected,
    StatusError,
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
    ActionExportDiagnostics,
    ActionRepairNetwork,
    ActionInstallHelper,
    ActionUninstallHelper,
    OnboardingTitle,
    OnboardingSubtitle,
}

#[must_use]
#[allow(clippy::match_same_arms)]
pub const fn t(lang: Language, key: TextKey) -> &'static str {
    match (lang, key) {
        (_, TextKey::AppTitle) => "TsubasaX",
        (Language::ZhCn, TextKey::NavOverview) => "概览",
        (Language::En, TextKey::NavOverview) => "Overview",
        (Language::ZhCn, TextKey::NavPolicies) => "策略",
        (Language::En, TextKey::NavPolicies) => "Policies",
        (Language::ZhCn, TextKey::NavRules) => "规则",
        (Language::En, TextKey::NavRules) => "Rules",
        (Language::ZhCn, TextKey::NavConnections) => "连接",
        (Language::En, TextKey::NavConnections) => "Connections",
        (Language::ZhCn, TextKey::NavLogs) => "日志",
        (Language::En, TextKey::NavLogs) => "Logs",
        (Language::ZhCn, TextKey::NavSettings) => "设置",
        (Language::En, TextKey::NavSettings) => "Settings",
        (Language::ZhCn, TextKey::StatusConnected) => "已连接",
        (Language::En, TextKey::StatusConnected) => "Connected",
        (Language::ZhCn, TextKey::StatusConnecting) => "连接中",
        (Language::En, TextKey::StatusConnecting) => "Connecting",
        (Language::ZhCn, TextKey::StatusDisconnected) => "未连接",
        (Language::En, TextKey::StatusDisconnected) => "Disconnected",
        (Language::ZhCn, TextKey::StatusError) => "异常",
        (Language::En, TextKey::StatusError) => "Error",
        (Language::ZhCn, TextKey::InboundSystemProxy) => "系统代理",
        (Language::En, TextKey::InboundSystemProxy) => "System Proxy",
        (_, TextKey::InboundTun) => "TUN",
        (Language::ZhCn, TextKey::OutboundRule) => "规则",
        (Language::En, TextKey::OutboundRule) => "Rule",
        (Language::ZhCn, TextKey::OutboundGlobal) => "全局",
        (Language::En, TextKey::OutboundGlobal) => "Global",
        (Language::ZhCn, TextKey::OutboundDirect) => "直连",
        (Language::En, TextKey::OutboundDirect) => "Direct",
        (Language::ZhCn, TextKey::ActionStart) => "开启代理",
        (Language::En, TextKey::ActionStart) => "Start Proxy",
        (Language::ZhCn, TextKey::ActionStop) => "停止代理",
        (Language::En, TextKey::ActionStop) => "Stop Proxy",
        (Language::ZhCn, TextKey::ActionRefresh) => "刷新",
        (Language::En, TextKey::ActionRefresh) => "Refresh",
        (Language::ZhCn, TextKey::ActionTestAll) => "并发测速",
        (Language::En, TextKey::ActionTestAll) => "Test Delays",
        (Language::ZhCn, TextKey::ActionImportUri) => "导入 tsubasa://",
        (Language::En, TextKey::ActionImportUri) => "Import tsubasa://",
        (Language::ZhCn, TextKey::ActionAddSubscription) => "添加订阅",
        (Language::En, TextKey::ActionAddSubscription) => "Add Subscription",
        (Language::ZhCn, TextKey::ActionAddManualNode) => "手动添加节点",
        (Language::En, TextKey::ActionAddManualNode) => "Add Manual Node",
        (Language::ZhCn, TextKey::ActionAddRule) => "添加规则",
        (Language::En, TextKey::ActionAddRule) => "Add Rule",
        (Language::ZhCn, TextKey::ActionDisconnectAll) => "断开全部",
        (Language::En, TextKey::ActionDisconnectAll) => "Disconnect All",
        (Language::ZhCn, TextKey::ActionExportDiagnostics) => "导出脱敏诊断包",
        (Language::En, TextKey::ActionExportDiagnostics) => "Export Redacted Diagnostics",
        (Language::ZhCn, TextKey::ActionRepairNetwork) => "一键修复网络",
        (Language::En, TextKey::ActionRepairNetwork) => "Repair Network",
        (Language::ZhCn, TextKey::ActionInstallHelper) => "注册特权服务",
        (Language::En, TextKey::ActionInstallHelper) => "Install Helper Service",
        (Language::ZhCn, TextKey::ActionUninstallHelper) => "卸载特权服务",
        (Language::En, TextKey::ActionUninstallHelper) => "Uninstall Helper Service",
        (Language::ZhCn, TextKey::OnboardingTitle) => "首次配置 TsubasaX",
        (Language::En, TextKey::OnboardingTitle) => "Set Up TsubasaX",
        (Language::ZhCn, TextKey::OnboardingSubtitle) => {
            "导入订阅链接、粘贴 tsubasa:// 节点或手动填写节点，即可启用系统代理（默认无需管理员权限）。"
        }
        (Language::En, TextKey::OnboardingSubtitle) => {
            "Import a subscription URL, paste a tsubasa:// URI, or add a node manually to start in System Proxy mode without elevation."
        }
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
