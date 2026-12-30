use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use tsubasax_ipc::OutboundMode;
use uuid::Uuid;

pub const GROUP_DEFAULT: &str = "默认出口";
pub const GROUP_AI: &str = "AI 专线";
pub const GROUP_DIRECT_CN: &str = "国内直连";
pub const GROUP_AUTO: &str = "自动选择";
pub const GROUP_FALLBACK: &str = "故障转移";
pub const OUTBOUND_DIRECT: &str = "direct";
pub const OUTBOUND_BLOCK: &str = "block";

pub const DEFAULT_MIXED_PORT: u16 = 7890;
pub const DEFAULT_UI_FONT_SIZE: u8 = 14;
pub const MIN_UI_FONT_SIZE: u8 = 12;
pub const MAX_UI_FONT_SIZE: u8 = 20;
pub const CURRENT_SCHEMA_VERSION: u32 = 2;
const LEGACY_DEFAULT_UI_FONT_SIZE: u8 = 16;
pub const DEFAULT_URL_TEST: &str = "http://www.gstatic.com/generate_204";
pub const DEFAULT_FAKEIP_V4: &str = "198.18.0.0/15";
pub const DEFAULT_FAKEIP_V6: &str = "fc00::/18";
pub const DEFAULT_TUN_IPV4: &str = "172.19.0.1/30";
pub const DEFAULT_TUN_IPV6: &str = "fdfe:dcba:9876::1/126";

pub const DEFAULT_LOG_RETENTION_BYTES: u64 = 50 * 1024 * 1024;
pub const DEFAULT_LOG_RETENTION_DAYS: u64 = 7;
pub const DEFAULT_RULESET_CACHE_BUDGET_BYTES: u64 = 32 * 1024 * 1024;
pub const MAX_DIAGNOSTIC_BUNDLE_BYTES: usize = 20 * 1024 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum ThemePreference {
    #[default]
    System,
    Light,
    Dark,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "kebab-case")]
pub enum Language {
    #[default]
    ZhCn,
    En,
    Ja,
}

impl Language {
    #[must_use]
    pub const fn label(self) -> &'static str {
        match self {
            Self::ZhCn => "简体中文",
            Self::En => "English",
            Self::Ja => "日本語",
        }
    }

    #[must_use]
    pub const fn code(self) -> &'static str {
        match self {
            Self::ZhCn => "zh-CN",
            Self::En => "en",
            Self::Ja => "ja",
        }
    }

    #[must_use]
    pub const fn all() -> [Self; 3] {
        [Self::ZhCn, Self::En, Self::Ja]
    }
}

pub const LAN_DEVICE_KEY_PREFIX: &str = "txlan_";
pub const MIN_LAN_DEVICE_KEY_LEN: usize = 16;

#[must_use]
pub fn generate_lan_device_key() -> String {
    let mut bytes = [0u8; 32];
    bytes[..16].copy_from_slice(Uuid::new_v4().as_bytes());
    bytes[16..].copy_from_slice(Uuid::new_v4().as_bytes());
    format!("{LAN_DEVICE_KEY_PREFIX}{}", hex::encode(bytes))
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LanDeviceKey {
    #[serde(default = "Uuid::new_v4")]
    pub id: Uuid,
    pub name: String,
    pub key: String,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub created_at_rfc3339: String,
}

impl std::fmt::Debug for LanDeviceKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("LanDeviceKey")
            .field("id", &self.id)
            .field("name", &self.name)
            .field("key", &"[REDACTED]")
            .field("enabled", &self.enabled)
            .field("created_at_rfc3339", &self.created_at_rfc3339)
            .finish()
    }
}

impl LanDeviceKey {
    #[must_use]
    pub fn new(name: &str, created_at_rfc3339: String) -> Self {
        Self {
            id: Uuid::new_v4(),
            name: name.trim().to_string(),
            key: generate_lan_device_key(),
            enabled: true,
            created_at_rfc3339,
        }
    }

    #[must_use]
    pub fn http_proxy_uri(&self, host: &str, port: u16) -> String {
        format_lan_proxy_uri("http", host, port, &self.name, &self.key)
    }

    #[must_use]
    pub fn socks5_proxy_uri(&self, host: &str, port: u16) -> String {
        format_lan_proxy_uri("socks5", host, port, &self.name, &self.key)
    }
}

fn format_lan_proxy_uri(scheme: &str, host: &str, port: u16, name: &str, key: &str) -> String {
    let encoded_name = percent_encode_userinfo(name.trim());
    let encoded_key = percent_encode_userinfo(key.trim());
    let host_part = if host.contains(':') && !host.starts_with('[') {
        format!("[{host}]")
    } else {
        host.to_string()
    };
    format!("{scheme}://{encoded_name}:{encoded_key}@{host_part}:{port}")
}

fn percent_encode_userinfo(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for byte in input.as_bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'~') {
            out.push(*byte as char);
        } else {
            use std::fmt::Write as _;
            let _ = write!(out, "%{byte:02X}");
        }
    }
    out
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum ShellExportFormat {
    #[default]
    PowerShell,
    Cmd,
    Bash,
}

impl ShellExportFormat {
    #[must_use]
    pub const fn label(self) -> &'static str {
        match self {
            Self::PowerShell => "PowerShell",
            Self::Cmd => "CMD",
            Self::Bash => "Git Bash",
        }
    }

    #[must_use]
    pub const fn all() -> [Self; 3] {
        [Self::PowerShell, Self::Cmd, Self::Bash]
    }
}

/// Builds the proxy environment-variable command for the local mixed inbound.
#[must_use]
pub fn shell_proxy_command(format: ShellExportFormat, listen_addr: &str) -> String {
    let http = format!("http://{listen_addr}");
    let socks = format!("socks5://{listen_addr}");
    match format {
        ShellExportFormat::PowerShell => format!(
            "$env:HTTP_PROXY=\"{http}\"; $env:HTTPS_PROXY=\"{http}\"; $env:ALL_PROXY=\"{socks}\""
        ),
        ShellExportFormat::Cmd => {
            format!("set HTTP_PROXY={http} & set HTTPS_PROXY={http} & set ALL_PROXY={socks}")
        }
        ShellExportFormat::Bash => {
            format!("export https_proxy={http} http_proxy={http} all_proxy={socks}")
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum UiInboundMode {
    #[default]
    SystemProxy,
    Tun,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum UiOutboundMode {
    #[default]
    Rule,
    Global,
    Direct,
}

impl From<UiOutboundMode> for OutboundMode {
    fn from(value: UiOutboundMode) -> Self {
        match value {
            UiOutboundMode::Rule => Self::Rule,
            UiOutboundMode::Global => Self::Global,
            UiOutboundMode::Direct => Self::Direct,
        }
    }
}

impl From<OutboundMode> for UiOutboundMode {
    fn from(value: OutboundMode) -> Self {
        match value {
            OutboundMode::Rule => Self::Rule,
            OutboundMode::Global => Self::Global,
            OutboundMode::Direct => Self::Direct,
        }
    }
}

impl UiOutboundMode {
    #[must_use]
    pub const fn as_clash_mode(self) -> &'static str {
        match self {
            Self::Rule => "Rule",
            Self::Global => "Global",
            Self::Direct => "Direct",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum SubscriptionCadence {
    Manual,
    Every6Hours,
    #[default]
    Daily,
    Weekly,
}

impl SubscriptionCadence {
    #[must_use]
    pub const fn interval_secs(self) -> Option<u64> {
        match self {
            Self::Manual => None,
            Self::Every6Hours => Some(6 * 3600),
            Self::Daily => Some(24 * 3600),
            Self::Weekly => Some(7 * 24 * 3600),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum RulesetCadence {
    Manual,
    Daily,
    #[default]
    Weekly,
}

impl RulesetCadence {
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Manual => "manual",
            Self::Daily => "daily",
            Self::Weekly => "weekly",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum RemoteDnsProtocol {
    #[default]
    Doh,
    Dot,
    Doq,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum DirectDnsProtocol {
    #[default]
    Doh,
    Dot,
    Udp,
    Local,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Default)]
pub struct ProtocolTuning {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub paths: Option<i32>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub hop: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fec: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fec_min_redundancy: Option<i32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fec_residual_target: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub harq: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub no_tail_repair: Option<bool>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub autotune: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub udp_over_stream: Option<bool>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub max_rate: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub conn_window: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mtu: Option<i32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub http3_downgrade: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rests: Option<bool>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub fallback_timeout: String,
}

impl ProtocolTuning {
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.paths.is_none()
            && self.hop.trim().is_empty()
            && self.fec.is_none()
            && self.fec_min_redundancy.is_none()
            && self.fec_residual_target.is_none()
            && self.harq.is_none()
            && self.no_tail_repair.is_none()
            && self.autotune.trim().is_empty()
            && self.udp_over_stream.is_none()
            && self.max_rate.trim().is_empty()
            && self.conn_window.is_none()
            && self.mtu.is_none()
            && self.http3_downgrade.is_none()
            && self.rests.is_none()
            && self.fallback_timeout.trim().is_empty()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum CustomRuleSetFormat {
    #[default]
    Auto,
    Binary,
    Source,
}

impl CustomRuleSetFormat {
    #[must_use]
    pub const fn as_core_str(self) -> &'static str {
        match self {
            Self::Auto => "",
            Self::Binary => "binary",
            Self::Source => "source",
        }
    }

    #[must_use]
    pub fn parse_loose(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "binary" | "srs" => Self::Binary,
            "source" | "json" => Self::Source,
            _ => Self::Auto,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CustomRuleSetConfig {
    #[serde(default = "Uuid::new_v4")]
    pub id: Uuid,
    pub tag: String,
    pub url: String,
    #[serde(default)]
    pub format: CustomRuleSetFormat,
    #[serde(default)]
    pub outbound: String,
    #[serde(default)]
    pub reject: bool,
    #[serde(default = "default_true")]
    pub enabled: bool,
}

impl CustomRuleSetConfig {
    #[must_use]
    pub fn new(
        tag: String,
        url: String,
        format: CustomRuleSetFormat,
        outbound: String,
        reject: bool,
    ) -> Self {
        Self {
            id: Uuid::new_v4(),
            tag,
            url,
            format,
            outbound,
            reject,
            enabled: true,
        }
    }
}

#[must_use]
pub fn is_valid_custom_ruleset_tag(tag: &str) -> bool {
    let trimmed = tag.trim();
    if trimmed.is_empty()
        || trimmed.starts_with('.')
        || trimmed.contains("..")
        || matches!(trimmed, "geosite-cn" | "geoip-cn" | "geosite-ai")
    {
        return false;
    }
    trimmed
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TsubasaNode {
    pub id: Uuid,
    pub name: String,
    pub server: String,
    pub password: String,
    #[serde(default = "default_transport")]
    pub transport: String,
    #[serde(default)]
    pub obfs: bool,
    #[serde(default)]
    pub obfs_prefix: String,
    #[serde(default)]
    pub sni: String,
    #[serde(default)]
    pub pin: String,
    #[serde(default)]
    pub look: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub hello: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub ip: String,
    #[serde(default)]
    pub via: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub also: Vec<String>,
    #[serde(default, skip_serializing_if = "ProtocolTuning::is_empty")]
    pub protocol: ProtocolTuning,
    #[serde(default)]
    pub subscription_id: Option<Uuid>,
    #[serde(default)]
    pub enabled: bool,
}

fn default_transport() -> String {
    "udp".to_string()
}

impl TsubasaNode {
    #[must_use]
    pub fn new(name: String, server: String, password: String) -> Self {
        Self {
            id: Uuid::new_v4(),
            name,
            server,
            password,
            transport: default_transport(),
            obfs: false,
            obfs_prefix: String::new(),
            sni: String::new(),
            pin: String::new(),
            look: String::new(),
            hello: String::new(),
            ip: String::new(),
            via: String::new(),
            also: Vec::new(),
            protocol: ProtocolTuning::default(),
            subscription_id: None,
            enabled: true,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct SubscriptionUserInfo {
    #[serde(default)]
    pub upload: u64,
    #[serde(default)]
    pub download: u64,
    #[serde(default)]
    pub total: u64,
    #[serde(default)]
    pub expire: Option<i64>,
}

impl SubscriptionUserInfo {
    #[must_use]
    pub const fn used(&self) -> u64 {
        self.upload.saturating_add(self.download)
    }

    #[must_use]
    #[allow(clippy::cast_precision_loss)]
    pub fn usage_ratio(&self) -> Option<f64> {
        if self.total == 0 {
            return None;
        }
        Some((self.used() as f64 / self.total as f64).clamp(0.0, 1.0))
    }

    /// Parses a standard `Subscription-Userinfo` HTTP response header:
    /// `upload=123; download=456; total=1073741824; expire=1800000000`.
    /// Keys are ASCII case-insensitive; numeric values tolerate integers and floating/scientific
    /// notation; `expire=0` or missing is treated as no expiration (`None`).
    #[must_use]
    pub fn parse(header: &str) -> Option<Self> {
        let mut info = Self::default();
        let mut saw_known = false;
        for part in header.split(';') {
            let trimmed = part.trim();
            let Some((raw_k, raw_v)) = trimmed.split_once('=') else {
                continue;
            };
            let key = raw_k.trim().to_ascii_lowercase();
            let val = raw_v.trim();
            match key.as_str() {
                "upload" => {
                    if let Some(n) = parse_non_negative_u64(val) {
                        info.upload = n;
                        saw_known = true;
                    }
                }
                "download" => {
                    if let Some(n) = parse_non_negative_u64(val) {
                        info.download = n;
                        saw_known = true;
                    }
                }
                "total" => {
                    if let Some(n) = parse_non_negative_u64(val) {
                        info.total = n;
                        saw_known = true;
                    }
                }
                "expire" => {
                    if let Some(n) = parse_non_negative_i64(val) {
                        info.expire = (n > 0).then_some(n);
                        saw_known = true;
                    }
                }
                _ => {}
            }
        }
        saw_known.then_some(info)
    }
}

#[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
fn parse_non_negative_u64(raw: &str) -> Option<u64> {
    if let Ok(n) = raw.parse::<u64>() {
        return Some(n);
    }
    let f = raw.parse::<f64>().ok()?;
    if !f.is_finite() || f < 0.0 {
        return None;
    }
    Some(f.round() as u64)
}

#[allow(clippy::cast_possible_truncation)]
fn parse_non_negative_i64(raw: &str) -> Option<i64> {
    if let Ok(n) = raw.parse::<i64>() {
        return (n >= 0).then_some(n);
    }
    let f = raw.parse::<f64>().ok()?;
    if !f.is_finite() || f < 0.0 {
        return None;
    }
    Some(f.round() as i64)
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SubscriptionSource {
    pub id: Uuid,
    pub name: String,
    pub url: String,
    #[serde(default)]
    pub cadence: SubscriptionCadence,
    #[serde(default)]
    pub etag: Option<String>,
    #[serde(default)]
    pub last_updated_rfc3339: Option<String>,
    #[serde(default)]
    pub last_error: Option<String>,
    #[serde(default)]
    pub node_count: usize,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub user_info: Option<SubscriptionUserInfo>,
}

impl SubscriptionSource {
    #[must_use]
    pub fn new(name: String, url: String) -> Self {
        Self {
            id: Uuid::new_v4(),
            name,
            url,
            cadence: SubscriptionCadence::Daily,
            etag: None,
            last_updated_rfc3339: None,
            last_error: None,
            node_count: 0,
            enabled: true,
            user_info: None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum CustomGroupType {
    #[default]
    Selector,
    Urltest,
    Fallback,
    Loadbalance,
}

impl CustomGroupType {
    #[must_use]
    pub const fn as_core_type(self) -> &'static str {
        match self {
            Self::Selector => "selector",
            Self::Urltest => "urltest",
            Self::Fallback => "fallback",
            Self::Loadbalance => "loadbalance",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CustomGroupConfig {
    pub id: Uuid,
    pub tag: String,
    pub group_type: CustomGroupType,
    pub outbounds: Vec<String>,
    #[serde(default)]
    pub default_member: Option<String>,
    #[serde(default)]
    pub url: Option<String>,
    #[serde(default)]
    pub interval: Option<String>,
    #[serde(default)]
    pub tolerance_ms: Option<u16>,
    #[serde(default)]
    pub strategy: Option<String>,
    #[serde(default)]
    pub interrupt_exist_connections: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "SCREAMING-KEBAB-CASE")]
pub enum RuleMatcherKind {
    #[default]
    DomainSuffix,
    Domain,
    DomainKeyword,
    DomainRegex,
    IpCidr,
    ProcessName,
}

impl RuleMatcherKind {
    #[must_use]
    pub const fn label(self) -> &'static str {
        match self {
            Self::DomainSuffix => "DOMAIN-SUFFIX",
            Self::Domain => "DOMAIN",
            Self::DomainKeyword => "DOMAIN-KEYWORD",
            Self::DomainRegex => "DOMAIN-REGEX",
            Self::IpCidr => "IP-CIDR",
            Self::ProcessName => "PROCESS-NAME",
        }
    }

    #[must_use]
    pub const fn all() -> [Self; 6] {
        [
            Self::DomainSuffix,
            Self::Domain,
            Self::DomainKeyword,
            Self::DomainRegex,
            Self::IpCidr,
            Self::ProcessName,
        ]
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UserRule {
    pub id: Uuid,
    pub kind: RuleMatcherKind,
    pub pattern: String,
    pub outbound: String,
    #[serde(default)]
    pub reject: bool,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub note: String,
}

impl UserRule {
    #[must_use]
    pub fn new(kind: RuleMatcherKind, pattern: String, outbound: String, reject: bool) -> Self {
        Self {
            id: Uuid::new_v4(),
            kind,
            pattern,
            outbound,
            reject,
            enabled: true,
            note: String::new(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DnsSettings {
    #[serde(default)]
    pub disable_fakeip: bool,
    #[serde(default = "default_fakeip_v4")]
    pub fakeip_v4_range: String,
    #[serde(default = "default_fakeip_v6")]
    pub fakeip_v6_range: String,
    #[serde(default)]
    pub remote_protocol: RemoteDnsProtocol,
    #[serde(default = "default_remote_dns_server")]
    pub remote_server: String,
    #[serde(default)]
    pub direct_protocol: DirectDnsProtocol,
    #[serde(default = "default_direct_dns_server")]
    pub direct_server: String,
    #[serde(default)]
    pub bootstrap_server: String,
    #[serde(default)]
    pub enable_ipv6: bool,
}

fn default_fakeip_v4() -> String {
    DEFAULT_FAKEIP_V4.to_string()
}

fn default_fakeip_v6() -> String {
    DEFAULT_FAKEIP_V6.to_string()
}

fn default_remote_dns_server() -> String {
    "1.1.1.1".to_string()
}

fn default_direct_dns_server() -> String {
    "223.5.5.5".to_string()
}

impl Default for DnsSettings {
    fn default() -> Self {
        Self {
            disable_fakeip: false,
            fakeip_v4_range: default_fakeip_v4(),
            fakeip_v6_range: default_fakeip_v6(),
            remote_protocol: RemoteDnsProtocol::Doh,
            remote_server: default_remote_dns_server(),
            direct_protocol: DirectDnsProtocol::Doh,
            direct_server: default_direct_dns_server(),
            bootstrap_server: String::new(),
            enable_ipv6: false,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TunSettings {
    #[serde(default = "default_tun_interface")]
    pub interface_name: String,
    #[serde(default = "default_tun_mtu")]
    pub mtu: u32,
    #[serde(default = "default_tun_stack")]
    pub stack: String,
    #[serde(default = "default_true")]
    pub auto_route: bool,
    #[serde(default = "default_true")]
    pub strict_route: bool,
    #[serde(default = "default_tun_ipv4")]
    pub ipv4_address: String,
    #[serde(default = "default_tun_ipv6")]
    pub ipv6_address: String,
}

fn default_tun_interface() -> String {
    "TsubasaX".to_string()
}

const fn default_tun_mtu() -> u32 {
    1500
}

fn default_tun_stack() -> String {
    "mixed".to_string()
}

fn default_tun_ipv4() -> String {
    DEFAULT_TUN_IPV4.to_string()
}

fn default_tun_ipv6() -> String {
    DEFAULT_TUN_IPV6.to_string()
}

impl Default for TunSettings {
    fn default() -> Self {
        Self {
            interface_name: default_tun_interface(),
            mtu: default_tun_mtu(),
            stack: default_tun_stack(),
            auto_route: true,
            strict_route: true,
            ipv4_address: default_tun_ipv4(),
            ipv6_address: default_tun_ipv6(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[allow(clippy::struct_excessive_bools)]
pub struct AppSettings {
    #[serde(default)]
    pub theme: ThemePreference,
    #[serde(default)]
    pub language: Language,
    #[serde(default = "default_ui_font_size")]
    pub ui_font_size: u8,
    #[serde(default)]
    pub inbound_mode: UiInboundMode,
    #[serde(default)]
    pub outbound_mode: UiOutboundMode,
    #[serde(default = "default_mixed_port")]
    pub mixed_port: u16,
    #[serde(default)]
    pub allow_lan: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub lan_devices: Vec<LanDeviceKey>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub lan_allow_cidrs: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub lan_no_key_cidrs: Vec<String>,
    #[serde(default = "default_true")]
    pub close_to_tray: bool,
    #[serde(default)]
    pub launch_at_startup: bool,
    #[serde(default)]
    pub silent_start: bool,
    #[serde(default = "default_true")]
    pub auto_check_updates: bool,
    #[serde(default)]
    pub ruleset_cadence: RulesetCadence,
    #[serde(default = "default_url_test")]
    pub url_test_url: String,
    #[serde(default = "default_log_level")]
    pub log_level: String,
    #[serde(default)]
    pub dns: DnsSettings,
    #[serde(default)]
    pub tun: TunSettings,
    #[serde(default = "default_bypass_list")]
    pub system_proxy_bypass: Vec<String>,
    #[serde(default)]
    pub shell_export_format: ShellExportFormat,
    #[serde(default)]
    pub sidebar_collapsed: bool,
    #[serde(default, skip_serializing_if = "ProtocolTuning::is_empty")]
    pub protocol_defaults: ProtocolTuning,
}

const fn default_mixed_port() -> u16 {
    DEFAULT_MIXED_PORT
}

const fn default_ui_font_size() -> u8 {
    DEFAULT_UI_FONT_SIZE
}

#[must_use]
pub const fn clamp_ui_font_size(size: u8) -> u8 {
    if size < MIN_UI_FONT_SIZE {
        MIN_UI_FONT_SIZE
    } else if size > MAX_UI_FONT_SIZE {
        MAX_UI_FONT_SIZE
    } else {
        size
    }
}

fn default_url_test() -> String {
    DEFAULT_URL_TEST.to_string()
}

fn default_log_level() -> String {
    "info".to_string()
}

fn default_bypass_list() -> Vec<String> {
    vec![
        "localhost".to_string(),
        "127.*".to_string(),
        "[::1]".to_string(),
        "10.*".to_string(),
        "169.254.*".to_string(),
        "172.16.*".to_string(),
        "172.17.*".to_string(),
        "172.18.*".to_string(),
        "172.19.*".to_string(),
        "172.20.*".to_string(),
        "172.21.*".to_string(),
        "172.22.*".to_string(),
        "172.23.*".to_string(),
        "172.24.*".to_string(),
        "172.25.*".to_string(),
        "172.26.*".to_string(),
        "172.27.*".to_string(),
        "172.28.*".to_string(),
        "172.29.*".to_string(),
        "172.30.*".to_string(),
        "172.31.*".to_string(),
        "192.168.*".to_string(),
        "*.local".to_string(),
        "<local>".to_string(),
    ]
}

const fn default_true() -> bool {
    true
}

impl Default for AppSettings {
    fn default() -> Self {
        Self {
            theme: ThemePreference::System,
            language: Language::ZhCn,
            ui_font_size: DEFAULT_UI_FONT_SIZE,
            inbound_mode: UiInboundMode::SystemProxy,
            outbound_mode: UiOutboundMode::Rule,
            mixed_port: DEFAULT_MIXED_PORT,
            allow_lan: false,
            lan_devices: Vec::new(),
            lan_allow_cidrs: Vec::new(),
            lan_no_key_cidrs: Vec::new(),
            close_to_tray: true,
            launch_at_startup: false,
            silent_start: false,
            auto_check_updates: true,
            ruleset_cadence: RulesetCadence::Weekly,
            url_test_url: default_url_test(),
            log_level: default_log_level(),
            dns: DnsSettings::default(),
            tun: TunSettings::default(),
            system_proxy_bypass: default_bypass_list(),
            shell_export_format: ShellExportFormat::PowerShell,
            sidebar_collapsed: false,
            protocol_defaults: ProtocolTuning::default(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MeshExitConfig {
    pub tag: String,
    pub exit_node: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub via_node: String,
    #[serde(default = "default_true")]
    pub enabled: bool,
}

fn default_mesh_transport() -> String {
    "udp".to_string()
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[allow(clippy::struct_excessive_bools)]
pub struct MeshConfig {
    #[serde(default)]
    pub enabled: bool,
    #[serde(default = "default_mesh_transport")]
    pub transport: String,
    #[serde(default = "default_true")]
    pub enable_dht: bool,
    #[serde(default)]
    pub expose_local_ports: bool,
    #[serde(default)]
    pub allow_remote_manage: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub exits: Vec<MeshExitConfig>,
}

impl Default for MeshConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            transport: default_mesh_transport(),
            enable_dht: true,
            expose_local_ports: false,
            allow_remote_manage: false,
            exits: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AppConfig {
    #[serde(default = "legacy_schema_version")]
    pub schema_version: u32,
    #[serde(default)]
    pub nodes: Vec<TsubasaNode>,
    #[serde(default)]
    pub mesh: MeshConfig,
    #[serde(default)]
    pub subscriptions: Vec<SubscriptionSource>,
    #[serde(default)]
    pub custom_groups: Vec<CustomGroupConfig>,
    #[serde(default)]
    pub custom_rule_sets: Vec<CustomRuleSetConfig>,
    #[serde(default)]
    pub user_rules: Vec<UserRule>,
    #[serde(default)]
    pub selected_members: BTreeMap<String, String>,
    #[serde(default)]
    pub settings: AppSettings,
}

const fn legacy_schema_version() -> u32 {
    1
}

impl Default for AppConfig {
    fn default() -> Self {
        Self {
            schema_version: CURRENT_SCHEMA_VERSION,
            nodes: Vec::new(),
            mesh: MeshConfig::default(),
            subscriptions: Vec::new(),
            custom_groups: Vec::new(),
            custom_rule_sets: Vec::new(),
            user_rules: Vec::new(),
            selected_members: BTreeMap::new(),
            settings: AppSettings::default(),
        }
    }
}

impl AppConfig {
    /// Upgrades configs written by older clients in place; returns whether anything changed.
    pub fn migrate(&mut self) -> bool {
        if self.schema_version >= CURRENT_SCHEMA_VERSION {
            return false;
        }
        // Schema 2 adopts the Windows 14 px body size; only the untouched legacy default is
        // remapped so an explicit user preference survives the upgrade.
        if self.settings.ui_font_size == LEGACY_DEFAULT_UI_FONT_SIZE {
            self.settings.ui_font_size = DEFAULT_UI_FONT_SIZE;
        }
        self.settings.ui_font_size = clamp_ui_font_size(self.settings.ui_font_size);
        self.schema_version = CURRENT_SCHEMA_VERSION;
        true
    }

    #[must_use]
    pub fn has_nodes(&self) -> bool {
        self.nodes.iter().any(|n| n.enabled)
    }

    #[must_use]
    pub fn can_start_core(&self) -> bool {
        self.has_nodes() || self.mesh.enabled
    }

    #[must_use]
    pub fn is_mesh_only_mode(&self) -> bool {
        !self.has_nodes() && self.mesh.enabled
    }

    #[must_use]
    pub fn active_nodes(&self) -> Vec<&TsubasaNode> {
        self.nodes.iter().filter(|n| n.enabled).collect()
    }

    /// Replaces all nodes belonging to `subscription_id` while preserving manual nodes
    /// and nodes from other subscriptions.
    pub fn replace_subscription_nodes(
        &mut self,
        subscription_id: Uuid,
        mut imported: Vec<TsubasaNode>,
    ) {
        self.nodes
            .retain(|node| node.subscription_id != Some(subscription_id));
        for node in &mut imported {
            node.subscription_id = Some(subscription_id);
            node.enabled = true;
        }
        let count = imported.len();
        self.nodes.extend(imported);
        if let Some(sub) = self
            .subscriptions
            .iter_mut()
            .find(|s| s.id == subscription_id)
        {
            sub.node_count = count;
        }
        self.deduplicate_node_names();
    }

    /// Ensures every enabled node has a unique non-reserved tag so `tsubasax-core` config
    /// generation never fails on duplicate tags from multi-subscription imports.
    pub fn deduplicate_node_names(&mut self) {
        let mut counts: BTreeMap<String, usize> = BTreeMap::new();
        for node in &mut self.nodes {
            let trimmed = node.name.trim();
            let base = if trimmed.is_empty() || is_reserved_tag(trimmed) {
                format!("node-{}", node.server)
            } else {
                trimmed.to_string()
            };
            let entry = counts.entry(base.clone()).or_insert(0);
            *entry += 1;
            if *entry == 1 {
                node.name = base;
            } else {
                node.name = format!("{base} ({})", *entry);
            }
        }
    }

    #[must_use]
    pub fn is_valid_rule_outbound(&self, outbound: &str) -> bool {
        is_reserved_tag(outbound)
            || self.active_nodes().iter().any(|node| node.name == outbound)
            || (self.mesh.enabled
                && self
                    .mesh
                    .exits
                    .iter()
                    .any(|exit| exit.enabled && exit.tag == outbound))
            || self.custom_groups.iter().any(|group| group.tag == outbound)
    }

    pub fn disable_orphaned_user_rules(&mut self) -> usize {
        let mut active_names: std::collections::BTreeSet<String> = self
            .active_nodes()
            .into_iter()
            .map(|n| n.name.clone())
            .collect();
        if self.mesh.enabled {
            for exit in &self.mesh.exits {
                if exit.enabled {
                    active_names.insert(exit.tag.clone());
                }
            }
        }
        for group in &self.custom_groups {
            active_names.insert(group.tag.clone());
        }
        let mut disabled = 0usize;
        for rule in &mut self.user_rules {
            if rule.enabled
                && !rule.reject
                && !is_reserved_tag(&rule.outbound)
                && !active_names.contains(&rule.outbound)
            {
                rule.enabled = false;
                disabled += 1;
            }
        }
        disabled
    }
}

#[must_use]
pub fn is_valid_ip_cidr(raw: &str) -> bool {
    let Some((addr_str, prefix_str)) = raw.trim().split_once('/') else {
        return false;
    };
    let Ok(addr) = addr_str.parse::<std::net::IpAddr>() else {
        return false;
    };
    let Ok(prefix) = prefix_str.parse::<u8>() else {
        return false;
    };
    match addr {
        std::net::IpAddr::V4(_) => prefix <= 32,
        std::net::IpAddr::V6(_) => prefix <= 128,
    }
}

#[must_use]
pub fn is_reserved_tag(tag: &str) -> bool {
    matches!(
        tag,
        OUTBOUND_DIRECT
            | OUTBOUND_BLOCK
            | GROUP_DEFAULT
            | GROUP_AI
            | GROUP_DIRECT_CN
            | GROUP_AUTO
            | GROUP_FALLBACK
    )
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LatencyTier {
    Good,
    Fair,
    Poor,
    Timeout,
}

/// Classifies URL-Test round-trip latency into user-facing health tiers.
#[must_use]
pub const fn classify_latency(delay_ms: Option<u16>) -> LatencyTier {
    match delay_ms {
        None | Some(0) => LatencyTier::Timeout,
        Some(ms) if ms < 250 => LatencyTier::Good,
        Some(ms) if ms < 500 => LatencyTier::Fair,
        Some(_) => LatencyTier::Poor,
    }
}
