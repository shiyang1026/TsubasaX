use std::collections::BTreeMap;
use std::io::{Read as _, Write as _};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use thiserror::Error;
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};

use crate::control_api::{RulesetSyncPayload, RulesetSyncResponse, RulesetsSnapshot};
use crate::model::{
    AppConfig, CustomGroupConfig, CustomGroupType, CustomRuleSetConfig, CustomRuleSetFormat,
    DirectDnsProtocol, ProtocolTuning, RemoteDnsProtocol, RuleMatcherKind, RulesetCadence,
    SubscriptionCadence, SubscriptionSource, TsubasaNode, UiInboundMode, UiOutboundMode, UserRule,
};
use crate::profile_gen::{
    ProfileRenderPaths, generate_core_profile_json, generate_delay_probe_profile_json,
};
use crate::runtime::discover_sibling_binary;
use crate::tsubasa_uri::{format_tsubasa_uri, parse_subscription_body, parse_tsubasa_uri};

const DEFAULT_SSOT_TIMEOUT: Duration = Duration::from_secs(10);
const MAX_CLI_STDOUT_BYTES: u64 = 16 << 20;
const MAX_CLI_STDERR_BYTES: u64 = 256 << 10;
const SYNC_POLL_INTERVAL: Duration = Duration::from_millis(10);
#[cfg(windows)]
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

pub const ENV_CORE_BINARY: &str = "TSUBASAX_CORE_BIN";
pub const PLATFORM_WINDOWS: &str = "windows";

#[derive(Debug, Error)]
pub enum CoreSsotError {
    #[error("未找到 tsubasax-core 可执行文件")]
    BinaryNotFound,
    #[error("tsubasax-core 不支持子命令 {command}: {stderr}")]
    UnsupportedCommand {
        command: &'static str,
        stderr: String,
    },
    #[error("启动 tsubasax-core 失败: {0}")]
    Spawn(String),
    #[error("与 tsubasax-core 通信失败: {0}")]
    Io(String),
    #[error("tsubasax-core {command} 执行超时 ({timeout_ms}ms)")]
    Timeout {
        command: &'static str,
        timeout_ms: u64,
    },
    #[error("tsubasax-core {command} 执行失败 (exit={code:?}): {stderr}")]
    CommandFailed {
        command: &'static str,
        code: Option<i32>,
        stderr: String,
    },
    #[error("解析 tsubasax-core {command} 响应失败: {detail}")]
    Decode {
        command: &'static str,
        detail: String,
    },
    #[error("序列化 SSOT 请求失败: {0}")]
    Serialize(#[from] serde_json::Error),
}

impl CoreSsotError {
    #[must_use]
    pub const fn should_fallback_to_local(&self) -> bool {
        matches!(self, Self::BinaryNotFound | Self::UnsupportedCommand { .. })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SsotNode {
    pub name: String,
    pub server: String,
    pub password: String,
    #[serde(default)]
    pub transport: String,
    #[serde(default)]
    pub obfs: bool,
    #[serde(default)]
    pub obfs_prefix: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub sni: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub pin: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub look: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub hello: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub ip: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub via: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub also: String,
}

impl SsotNode {
    #[must_use]
    pub fn from_model(node: &TsubasaNode) -> Self {
        Self {
            name: node.name.clone(),
            server: node.server.clone(),
            password: node.password.clone(),
            transport: node.transport.clone(),
            obfs: node.obfs,
            obfs_prefix: node.obfs_prefix.clone(),
            sni: node.sni.clone(),
            pin: node.pin.clone(),
            look: node.look.clone(),
            hello: node.hello.clone(),
            ip: node.ip.clone(),
            via: node.via.clone(),
            also: node.also.join(","),
        }
    }

    #[must_use]
    pub fn into_model(self) -> TsubasaNode {
        let mut node = TsubasaNode::new(self.name, self.server, self.password);
        node.transport = self.transport;
        node.obfs = self.obfs;
        node.obfs_prefix = self.obfs_prefix;
        node.sni = self.sni;
        node.pin = self.pin;
        node.look = self.look;
        node.hello = self.hello;
        node.ip = self.ip;
        node.via = self.via;
        node.also = split_also_list(&self.also);
        node
    }
}

#[derive(Debug, Clone, Deserialize)]
struct SubscriptionNodesResponse {
    #[serde(default)]
    nodes: Vec<SsotNode>,
}

#[derive(Debug, Clone, Deserialize)]
struct FormatUriResponse {
    uri: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Default)]
pub struct AppProtocolOptions {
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

impl AppProtocolOptions {
    #[must_use]
    pub fn from_tuning(t: &ProtocolTuning) -> Option<Self> {
        if t.is_empty() {
            return None;
        }
        Some(Self {
            paths: t.paths.filter(|v| *v > 0),
            hop: t.hop.trim().to_string(),
            fec: t.fec,
            fec_min_redundancy: t.fec_min_redundancy.filter(|v| *v > 0),
            fec_residual_target: t.fec_residual_target.filter(|v| v.is_finite() && *v > 0.0),
            harq: t.harq,
            no_tail_repair: t.no_tail_repair,
            autotune: t.autotune.trim().to_string(),
            udp_over_stream: t.udp_over_stream,
            max_rate: t.max_rate.trim().to_string(),
            conn_window: t.conn_window.filter(|v| *v > 0),
            mtu: t.mtu.filter(|v| *v > 0),
            http3_downgrade: t.http3_downgrade,
            rests: t.rests,
            fallback_timeout: t.fallback_timeout.trim().to_string(),
        })
    }

    #[must_use]
    pub fn into_tuning(self) -> ProtocolTuning {
        ProtocolTuning {
            paths: self.paths,
            hop: self.hop,
            fec: self.fec,
            fec_min_redundancy: self.fec_min_redundancy,
            fec_residual_target: self.fec_residual_target,
            harq: self.harq,
            no_tail_repair: self.no_tail_repair,
            autotune: self.autotune,
            udp_over_stream: self.udp_over_stream,
            max_rate: self.max_rate,
            conn_window: self.conn_window,
            mtu: self.mtu,
            http3_downgrade: self.http3_downgrade,
            rests: self.rests,
            fallback_timeout: self.fallback_timeout,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppCustomRuleSet {
    pub tag: String,
    pub url: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub format: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub outbound: String,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub reject: bool,
    #[serde(default = "default_true_bool")]
    pub enabled: bool,
}

const fn default_true_bool() -> bool {
    true
}

impl AppCustomRuleSet {
    #[must_use]
    pub fn from_model(rs: &CustomRuleSetConfig) -> Self {
        Self {
            tag: rs.tag.trim().to_string(),
            url: rs.url.trim().to_string(),
            format: rs.format.as_core_str().to_string(),
            outbound: if rs.reject {
                String::new()
            } else {
                rs.outbound.trim().to_string()
            },
            reject: rs.reject,
            enabled: rs.enabled,
        }
    }

    #[must_use]
    pub fn into_model(self) -> CustomRuleSetConfig {
        let mut rs = CustomRuleSetConfig::new(
            self.tag,
            self.url,
            CustomRuleSetFormat::parse_loose(&self.format),
            self.outbound,
            self.reject,
        );
        rs.enabled = self.enabled;
        rs
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AppNodeInput {
    pub name: String,
    pub server: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tcp_server: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub password: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub psk: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub via_password: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub via_psk: Option<String>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub transport: String,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub obfs: bool,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub obfs_prefix: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub sni: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub pin: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub look: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub hello: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub ip: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub also: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub protocol: Option<AppProtocolOptions>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
}

impl AppNodeInput {
    #[must_use]
    pub fn from_model(node: &TsubasaNode) -> Self {
        Self {
            name: node.name.clone(),
            server: node.server.clone(),
            tcp_server: None,
            password: non_empty_opt(&node.password),
            psk: None,
            via_password: non_empty_opt(&node.via),
            via_psk: None,
            transport: node.transport.clone(),
            obfs: node.obfs,
            obfs_prefix: node.obfs_prefix.clone(),
            sni: node.sni.clone(),
            pin: node.pin.clone(),
            look: node.look.clone(),
            hello: node.hello.clone(),
            ip: node.ip.clone(),
            also: node.also.clone(),
            protocol: AppProtocolOptions::from_tuning(&node.protocol),
            enabled: Some(node.enabled),
        }
    }

    #[must_use]
    pub fn into_model(self) -> TsubasaNode {
        let mut node = TsubasaNode::new(self.name, self.server, self.password.unwrap_or_default());
        if !self.transport.is_empty() {
            node.transport = self.transport;
        }
        node.obfs = self.obfs;
        node.obfs_prefix = self.obfs_prefix;
        node.sni = self.sni;
        node.pin = self.pin;
        node.look = self.look;
        node.hello = self.hello;
        node.ip = self.ip;
        node.via = self.via_password.unwrap_or_default();
        node.also = self.also;
        node.protocol = self
            .protocol
            .map_or_else(ProtocolTuning::default, AppProtocolOptions::into_tuning);
        node.enabled = self.enabled.unwrap_or(true);
        node
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppCustomGroup {
    pub tag: String,
    #[serde(rename = "type")]
    pub group_type: String,
    pub outbounds: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub interval: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tolerance: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub idle_timeout: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub strategy: Option<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub interrupt_exist_connections: bool,
}

impl AppCustomGroup {
    #[must_use]
    pub fn from_model(group: &CustomGroupConfig) -> Self {
        Self {
            tag: group.tag.clone(),
            group_type: group.group_type.as_core_type().to_string(),
            outbounds: group.outbounds.clone(),
            default: group.default_member.clone(),
            url: group.url.clone(),
            interval: group.interval.clone(),
            tolerance: group.tolerance_ms,
            idle_timeout: None,
            strategy: group.strategy.clone(),
            interrupt_exist_connections: group.interrupt_exist_connections,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppUserRule {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pattern: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub outbound: Option<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub reject: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
}

impl AppUserRule {
    #[must_use]
    pub fn from_model(rule: &UserRule) -> Self {
        Self {
            kind: Some(rule.kind.label().to_string()),
            pattern: Some(rule.pattern.clone()),
            outbound: non_empty_opt(&rule.outbound),
            reject: rule.reject,
            enabled: Some(rule.enabled),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppDnsInput {
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub disable_fakeip: bool,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub fakeip_v4_range: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub fakeip_v6_range: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub remote_protocol: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub remote_server: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub direct_protocol: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub direct_server: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub bootstrap_server: String,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub enable_ipv6: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppTunInput {
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub interface_name: String,
    #[serde(default, skip_serializing_if = "is_zero_u32")]
    pub mtu: u32,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub stack: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auto_route: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub strict_route: Option<bool>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub ipv4_address: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub ipv6_address: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppControlApiInput {
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub listen: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub secret: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub external_ui: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub allowed_origins: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppMeshExitInput {
    pub tag: String,
    pub exit_node: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub via_node: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[allow(clippy::struct_excessive_bools)]
pub struct AppMeshInput {
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub enabled: bool,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub state_dir: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub transport: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enable_dht: Option<bool>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub expose_local_ports: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub allow_remote_manage: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub allow_mesh_only: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub exits: Vec<AppMeshExitInput>,
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppLanDeviceKey {
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub id: String,
    pub name: String,
    pub key: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
}

impl std::fmt::Debug for AppLanDeviceKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("AppLanDeviceKey")
            .field("id", &self.id)
            .field("name", &self.name)
            .field("key", &"[REDACTED]")
            .field("enabled", &self.enabled)
            .finish()
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AppProfileRequest {
    pub platform: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub inbound_mode: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub outbound_mode: String,
    pub nodes: Vec<AppNodeInput>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mesh: Option<AppMeshInput>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub selected_members: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub custom_groups: Vec<AppCustomGroup>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub custom_rule_sets: Vec<AppCustomRuleSet>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub user_rules: Vec<AppUserRule>,
    pub dns: AppDnsInput,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub protocol_defaults: Option<AppProtocolOptions>,
    #[serde(default, skip_serializing_if = "is_zero_u16")]
    pub mixed_port: u16,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub allow_lan: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub lan_devices: Vec<AppLanDeviceKey>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub lan_allow_cidrs: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub lan_no_key_cidrs: Vec<String>,
    pub tun: AppTunInput,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub url_test_url: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub log_level: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_file_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ruleset_dir: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub control_api: Option<AppControlApiInput>,
}

impl AppProfileRequest {
    #[must_use]
    pub fn from_app_config(cfg: &AppConfig, paths: &ProfileRenderPaths) -> Self {
        let inbound_mode = match cfg.settings.inbound_mode {
            UiInboundMode::SystemProxy => "system_proxy",
            UiInboundMode::Tun => "tun",
        };
        let remote_protocol = match cfg.settings.dns.remote_protocol {
            RemoteDnsProtocol::Doh => "doh",
            RemoteDnsProtocol::Dot => "dot",
            RemoteDnsProtocol::Doq => "doq",
        };
        let direct_protocol = match cfg.settings.dns.direct_protocol {
            DirectDnsProtocol::Doh => "doh",
            DirectDnsProtocol::Dot => "dot",
            DirectDnsProtocol::Udp => "udp",
            DirectDnsProtocol::Local => "local",
        };

        let mesh = cfg.mesh.enabled.then(|| AppMeshInput {
            enabled: true,
            state_dir: paths
                .mesh_state_dir
                .as_deref()
                .and_then(non_empty_trimmed)
                .unwrap_or_default(),
            transport: cfg.mesh.transport.trim().to_string(),
            enable_dht: Some(cfg.mesh.enable_dht),
            expose_local_ports: cfg.mesh.expose_local_ports,
            allow_remote_manage: cfg.mesh.allow_remote_manage,
            allow_mesh_only: true,
            exits: cfg
                .mesh
                .exits
                .iter()
                .map(|e| AppMeshExitInput {
                    tag: e.tag.clone(),
                    exit_node: e.exit_node.clone(),
                    via_node: e.via_node.clone(),
                    enabled: Some(e.enabled),
                })
                .collect(),
        });

        Self {
            platform: PLATFORM_WINDOWS.to_string(),
            inbound_mode: inbound_mode.to_string(),
            outbound_mode: cfg.settings.outbound_mode.as_clash_mode().to_string(),
            nodes: cfg.nodes.iter().map(AppNodeInput::from_model).collect(),
            mesh,
            selected_members: cfg.selected_members.clone(),
            custom_groups: cfg
                .custom_groups
                .iter()
                .map(AppCustomGroup::from_model)
                .collect(),
            custom_rule_sets: cfg
                .custom_rule_sets
                .iter()
                .map(AppCustomRuleSet::from_model)
                .collect(),
            user_rules: cfg.user_rules.iter().map(AppUserRule::from_model).collect(),
            dns: AppDnsInput {
                disable_fakeip: cfg.settings.dns.disable_fakeip,
                fakeip_v4_range: cfg.settings.dns.fakeip_v4_range.clone(),
                fakeip_v6_range: cfg.settings.dns.fakeip_v6_range.clone(),
                remote_protocol: remote_protocol.to_string(),
                remote_server: cfg.settings.dns.remote_server.clone(),
                direct_protocol: direct_protocol.to_string(),
                direct_server: cfg.settings.dns.direct_server.clone(),
                bootstrap_server: cfg.settings.dns.bootstrap_server.clone(),
                enable_ipv6: cfg.settings.dns.enable_ipv6,
            },
            protocol_defaults: AppProtocolOptions::from_tuning(&cfg.settings.protocol_defaults),
            mixed_port: cfg.settings.mixed_port,
            allow_lan: cfg.settings.allow_lan,
            lan_devices: cfg
                .settings
                .lan_devices
                .iter()
                .map(|d| AppLanDeviceKey {
                    id: d.id.to_string(),
                    name: d.name.clone(),
                    key: d.key.clone(),
                    enabled: Some(d.enabled),
                })
                .collect(),
            lan_allow_cidrs: cfg.settings.lan_allow_cidrs.clone(),
            lan_no_key_cidrs: cfg.settings.lan_no_key_cidrs.clone(),
            tun: AppTunInput {
                interface_name: cfg.settings.tun.interface_name.clone(),
                mtu: cfg.settings.tun.mtu,
                stack: cfg.settings.tun.stack.clone(),
                auto_route: Some(cfg.settings.tun.auto_route),
                strict_route: Some(cfg.settings.tun.strict_route),
                ipv4_address: cfg.settings.tun.ipv4_address.clone(),
                ipv6_address: cfg.settings.tun.ipv6_address.clone(),
            },
            url_test_url: cfg.settings.url_test_url.clone(),
            log_level: cfg.settings.log_level.clone(),
            cache_file_path: paths.cache_file_path.as_deref().and_then(non_empty_trimmed),
            ruleset_dir: paths.ruleset_dir.as_deref().and_then(non_empty_trimmed),
            control_api: None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DelayProbeProfileRequest {
    pub platform: String,
    pub nodes: Vec<AppNodeInput>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub target_nodes: Vec<String>,
    pub control_addr: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub bearer_token: String,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub enable_ipv6: bool,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub url_test_url: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub protocol_defaults: Option<AppProtocolOptions>,
}

impl DelayProbeProfileRequest {
    #[must_use]
    pub fn from_app_config(
        cfg: &AppConfig,
        target_nodes: &[String],
        control_addr: &str,
        bearer_token: &str,
    ) -> Self {
        Self {
            platform: PLATFORM_WINDOWS.to_string(),
            nodes: cfg.nodes.iter().map(AppNodeInput::from_model).collect(),
            target_nodes: target_nodes.to_vec(),
            control_addr: control_addr.to_string(),
            bearer_token: bearer_token.to_string(),
            enable_ipv6: cfg.settings.dns.enable_ipv6,
            url_test_url: cfg.settings.url_test_url.clone(),
            protocol_defaults: AppProtocolOptions::from_tuning(&cfg.settings.protocol_defaults),
        }
    }
}

pub const CURRENT_BACKUP_SCHEMA_VERSION: u32 = 1;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BackupExportMode {
    Redacted,
    WithCredentials,
}

impl BackupExportMode {
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Redacted => "redacted",
            Self::WithCredentials => "with_credentials",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BackupImportMode {
    Merge,
    Overwrite,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BackupSubscription {
    pub name: String,
    pub url: String,
    #[serde(default)]
    pub cadence: String,
    #[serde(default = "default_true_bool")]
    pub enabled: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BackupUserRule {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pattern: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub outbound: Option<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub reject: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub note: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Default)]
pub struct BackupCoreSettings {
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub outbound_mode: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub ruleset_cadence: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub url_test_url: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub log_level: String,
    #[serde(default, skip_serializing_if = "is_zero_u16")]
    pub mixed_port: u16,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub allow_lan: bool,
    #[serde(default)]
    pub dns: Option<AppDnsInput>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub protocol_defaults: Option<AppProtocolOptions>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ConfigBackup {
    pub schema_version: u32,
    #[serde(default)]
    pub exported_at: String,
    #[serde(default)]
    pub source_platform: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub app_version: String,
    #[serde(default)]
    pub redacted: bool,
    #[serde(default)]
    pub manual_nodes: Vec<AppNodeInput>,
    #[serde(default)]
    pub subscriptions: Vec<BackupSubscription>,
    #[serde(default)]
    pub user_rules: Vec<BackupUserRule>,
    #[serde(default)]
    pub custom_groups: Vec<AppCustomGroup>,
    #[serde(default)]
    pub custom_rule_sets: Vec<AppCustomRuleSet>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub selected_members: BTreeMap<String, String>,
    #[serde(default)]
    pub settings: BackupCoreSettings,
}

#[derive(Debug, Clone, Serialize)]
pub struct ExportBackupRequest {
    pub mode: String,
    pub backup: ConfigBackup,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct BackupSummary {
    #[serde(default)]
    pub manual_node_count: usize,
    #[serde(default)]
    pub nodes_missing_credentials: usize,
    #[serde(default)]
    pub subscription_count: usize,
    #[serde(default)]
    pub subscriptions_redacted: usize,
    #[serde(default)]
    pub user_rule_count: usize,
    #[serde(default)]
    pub custom_group_count: usize,
    #[serde(default)]
    pub custom_rule_set_count: usize,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ValidateBackupResponse {
    pub valid: bool,
    pub schema_version: u32,
    #[serde(default)]
    pub original_schema_version: u32,
    #[serde(default)]
    pub migrated: bool,
    #[serde(default)]
    pub redacted: bool,
    #[serde(default)]
    pub summary: BackupSummary,
    #[serde(default)]
    pub warnings: Vec<String>,
    pub backup: ConfigBackup,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct AppProfileResponse {
    pub config_json: String,
    #[serde(default)]
    pub server_hosts: Vec<String>,
}

#[derive(Debug, Clone)]
pub struct CoreSsotClient {
    binary_path: PathBuf,
    timeout: Duration,
}

impl CoreSsotClient {
    #[must_use]
    pub fn new(binary_path: PathBuf) -> Self {
        Self {
            binary_path,
            timeout: DEFAULT_SSOT_TIMEOUT,
        }
    }

    #[must_use]
    pub const fn with_timeout(mut self, timeout: Duration) -> Self {
        self.timeout = timeout;
        self
    }

    #[must_use]
    pub fn discover() -> Option<Self> {
        discover_core_binary().map(Self::new)
    }

    #[must_use]
    pub fn binary_path(&self) -> &Path {
        &self.binary_path
    }

    pub fn build_profile(
        &self,
        req: &AppProfileRequest,
    ) -> Result<AppProfileResponse, CoreSsotError> {
        let payload = serde_json::to_vec(req)?;
        let out = self.invoke_sync("build-profile", &payload)?;
        decode_json("build-profile", &out)
    }

    pub async fn build_profile_async(
        &self,
        req: &AppProfileRequest,
    ) -> Result<AppProfileResponse, CoreSsotError> {
        let payload = serde_json::to_vec(req)?;
        let out = self.invoke_async("build-profile", &payload).await?;
        decode_json("build-profile", &out)
    }

    pub fn build_delay_probe(
        &self,
        req: &DelayProbeProfileRequest,
    ) -> Result<AppProfileResponse, CoreSsotError> {
        let payload = serde_json::to_vec(req)?;
        let out = self.invoke_sync("build-delay-probe", &payload)?;
        decode_json("build-delay-probe", &out)
    }

    pub async fn build_delay_probe_async(
        &self,
        req: &DelayProbeProfileRequest,
    ) -> Result<AppProfileResponse, CoreSsotError> {
        let payload = serde_json::to_vec(req)?;
        let out = self.invoke_async("build-delay-probe", &payload).await?;
        decode_json("build-delay-probe", &out)
    }

    pub fn parse_uri(&self, raw: &str) -> Result<TsubasaNode, CoreSsotError> {
        let out = self.invoke_sync("parse-uri", raw.as_bytes())?;
        let node: SsotNode = decode_json("parse-uri", &out)?;
        Ok(node.into_model())
    }

    pub async fn parse_uri_async(&self, raw: &str) -> Result<TsubasaNode, CoreSsotError> {
        let out = self.invoke_async("parse-uri", raw.as_bytes()).await?;
        let node: SsotNode = decode_json("parse-uri", &out)?;
        Ok(node.into_model())
    }

    pub fn parse_subscription(&self, body: &[u8]) -> Result<Vec<TsubasaNode>, CoreSsotError> {
        let out = self.invoke_sync("parse-subscription", body)?;
        let resp: SubscriptionNodesResponse = decode_json("parse-subscription", &out)?;
        Ok(resp.nodes.into_iter().map(SsotNode::into_model).collect())
    }

    pub async fn parse_subscription_async(
        &self,
        body: &[u8],
    ) -> Result<Vec<TsubasaNode>, CoreSsotError> {
        let out = self.invoke_async("parse-subscription", body).await?;
        let resp: SubscriptionNodesResponse = decode_json("parse-subscription", &out)?;
        Ok(resp.nodes.into_iter().map(SsotNode::into_model).collect())
    }

    pub fn validate_node(&self, node: &TsubasaNode) -> Result<TsubasaNode, CoreSsotError> {
        let payload = serde_json::to_vec(&SsotNode::from_model(node))?;
        let out = self.invoke_sync("validate-node", &payload)?;
        let normalized: SsotNode = decode_json("validate-node", &out)?;
        Ok(merge_validated_node(node, normalized))
    }

    pub async fn validate_node_async(
        &self,
        node: &TsubasaNode,
    ) -> Result<TsubasaNode, CoreSsotError> {
        let payload = serde_json::to_vec(&SsotNode::from_model(node))?;
        let out = self.invoke_async("validate-node", &payload).await?;
        let normalized: SsotNode = decode_json("validate-node", &out)?;
        Ok(merge_validated_node(node, normalized))
    }

    pub fn format_uri(&self, node: &TsubasaNode) -> Result<String, CoreSsotError> {
        let payload = serde_json::to_vec(&SsotNode::from_model(node))?;
        let out = self.invoke_sync("format-uri", &payload)?;
        let resp: FormatUriResponse = decode_json("format-uri", &out)?;
        Ok(resp.uri)
    }

    pub async fn format_uri_async(&self, node: &TsubasaNode) -> Result<String, CoreSsotError> {
        let payload = serde_json::to_vec(&SsotNode::from_model(node))?;
        let out = self.invoke_async("format-uri", &payload).await?;
        let resp: FormatUriResponse = decode_json("format-uri", &out)?;
        Ok(resp.uri)
    }

    pub async fn ruleset_sync_async(
        &self,
        req: &RulesetSyncPayload,
    ) -> Result<RulesetSyncResponse, CoreSsotError> {
        let payload = serde_json::to_vec(req)?;
        let out = self
            .clone()
            .with_timeout(Duration::from_secs(90))
            .invoke_async("ruleset-sync", &payload)
            .await?;
        decode_json("ruleset-sync", &out)
    }

    pub async fn ruleset_status_async(
        &self,
        req: &RulesetSyncPayload,
    ) -> Result<RulesetsSnapshot, CoreSsotError> {
        let payload = serde_json::to_vec(req)?;
        let out = self.invoke_async("ruleset-status", &payload).await?;
        decode_json("ruleset-status", &out)
    }

    pub async fn ruleset_delete_async(&self, dir: &Path, tag: &str) -> Result<(), CoreSsotError> {
        let payload = serde_json::to_vec(&serde_json::json!({
            "dir": dir.to_string_lossy(),
            "tag": tag.trim(),
        }))?;
        let _ = self.invoke_async("ruleset-delete", &payload).await?;
        Ok(())
    }

    pub fn export_backup(&self, req: &ExportBackupRequest) -> Result<ConfigBackup, CoreSsotError> {
        let payload = serde_json::to_vec(req)?;
        let out = self.invoke_sync("export-backup", &payload)?;
        decode_json("export-backup", &out)
    }

    pub fn validate_backup(
        &self,
        raw_json: &[u8],
    ) -> Result<ValidateBackupResponse, CoreSsotError> {
        let out = self.invoke_sync("validate-backup", raw_json)?;
        decode_json("validate-backup", &out)
    }

    fn invoke_sync(
        &self,
        subcommand: &'static str,
        stdin_payload: &[u8],
    ) -> Result<Vec<u8>, CoreSsotError> {
        if !self.binary_path.is_file() {
            return Err(CoreSsotError::BinaryNotFound);
        }

        let mut cmd = Command::new(&self.binary_path);
        cmd.arg(subcommand)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt as _;
            cmd.creation_flags(CREATE_NO_WINDOW);
        }

        let mut child = cmd.spawn().map_err(|err| {
            if err.kind() == std::io::ErrorKind::NotFound {
                CoreSsotError::BinaryNotFound
            } else {
                CoreSsotError::Spawn(err.to_string())
            }
        })?;

        let stdout_pipe = child
            .stdout
            .take()
            .ok_or_else(|| CoreSsotError::Io("missing stdout pipe".to_string()))?;
        let stderr_pipe = child
            .stderr
            .take()
            .ok_or_else(|| CoreSsotError::Io("missing stderr pipe".to_string()))?;

        // Drain stdout/stderr on background threads so large outputs never deadlock while writing stdin.
        let stdout_reader = std::thread::spawn(move || {
            let mut buf = Vec::new();
            let _ = stdout_pipe.take(MAX_CLI_STDOUT_BYTES).read_to_end(&mut buf);
            buf
        });
        let stderr_reader = std::thread::spawn(move || {
            let mut buf = Vec::new();
            let _ = stderr_pipe.take(MAX_CLI_STDERR_BYTES).read_to_end(&mut buf);
            buf
        });

        if let Some(mut stdin) = child.stdin.take() {
            let _ = stdin.write_all(stdin_payload);
            let _ = stdin.flush();
        }

        let deadline = Instant::now() + self.timeout;
        let status = loop {
            match child.try_wait() {
                Ok(Some(status)) => break status,
                Ok(None) => {
                    if Instant::now() >= deadline {
                        let _ = child.kill();
                        let _ = child.wait();
                        let _ = stdout_reader.join();
                        let _ = stderr_reader.join();
                        return Err(CoreSsotError::Timeout {
                            command: subcommand,
                            timeout_ms: u64::try_from(self.timeout.as_millis()).unwrap_or(u64::MAX),
                        });
                    }
                    std::thread::sleep(SYNC_POLL_INTERVAL);
                }
                Err(err) => {
                    let _ = child.kill();
                    let _ = child.wait();
                    let _ = stdout_reader.join();
                    let _ = stderr_reader.join();
                    return Err(CoreSsotError::Io(err.to_string()));
                }
            }
        };

        let stdout = stdout_reader.join().unwrap_or_default();
        let stderr = stderr_reader.join().unwrap_or_default();
        interpret_exit(subcommand, status.code(), status.success(), stdout, &stderr)
    }

    async fn invoke_async(
        &self,
        subcommand: &'static str,
        stdin_payload: &[u8],
    ) -> Result<Vec<u8>, CoreSsotError> {
        if !self.binary_path.is_file() {
            return Err(CoreSsotError::BinaryNotFound);
        }

        let mut cmd = tokio::process::Command::new(&self.binary_path);
        cmd.arg(subcommand)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        #[cfg(windows)]
        {
            cmd.creation_flags(CREATE_NO_WINDOW);
        }

        let mut child = cmd.spawn().map_err(|err| {
            if err.kind() == std::io::ErrorKind::NotFound {
                CoreSsotError::BinaryNotFound
            } else {
                CoreSsotError::Spawn(err.to_string())
            }
        })?;

        let mut stdin = child
            .stdin
            .take()
            .ok_or_else(|| CoreSsotError::Io("missing stdin pipe".to_string()))?;
        let stdout_pipe = child
            .stdout
            .take()
            .ok_or_else(|| CoreSsotError::Io("missing stdout pipe".to_string()))?;
        let stderr_pipe = child
            .stderr
            .take()
            .ok_or_else(|| CoreSsotError::Io("missing stderr pipe".to_string()))?;

        let write_fut = async move {
            let _ = stdin.write_all(stdin_payload).await;
            let _ = stdin.shutdown().await;
            drop(stdin);
        };
        let stdout_fut = async move {
            let mut buf = Vec::new();
            let _ = stdout_pipe
                .take(MAX_CLI_STDOUT_BYTES)
                .read_to_end(&mut buf)
                .await;
            buf
        };
        let stderr_fut = async move {
            let mut buf = Vec::new();
            let _ = stderr_pipe
                .take(MAX_CLI_STDERR_BYTES)
                .read_to_end(&mut buf)
                .await;
            buf
        };

        let run_fut = async {
            let ((), stdout, stderr) = tokio::join!(write_fut, stdout_fut, stderr_fut);
            let status = child
                .wait()
                .await
                .map_err(|err| CoreSsotError::Io(err.to_string()))?;
            interpret_exit(subcommand, status.code(), status.success(), stdout, &stderr)
        };

        if let Ok(result) = tokio::time::timeout(self.timeout, run_fut).await {
            result
        } else {
            let _ = child.start_kill();
            let _ = tokio::time::timeout(Duration::from_secs(1), child.wait()).await;
            Err(CoreSsotError::Timeout {
                command: subcommand,
                timeout_ms: u64::try_from(self.timeout.as_millis()).unwrap_or(u64::MAX),
            })
        }
    }
}

#[must_use]
pub fn discover_core_binary() -> Option<PathBuf> {
    if let Some(raw) = std::env::var_os(ENV_CORE_BINARY) {
        let candidate = PathBuf::from(raw);
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    discover_sibling_binary("tsubasax-core")
}

pub fn build_profile_json_prefer_ssot(
    cfg: &AppConfig,
    paths: &ProfileRenderPaths,
) -> Result<String, String> {
    if let Some(client) = CoreSsotClient::discover() {
        let req = AppProfileRequest::from_app_config(cfg, paths);
        match client.build_profile(&req) {
            Ok(resp) => return Ok(resp.config_json),
            Err(err) if err.should_fallback_to_local() => {
                tracing::debug!(
                    event = "core_ssot_fallback_local",
                    command = "build-profile",
                    reason = %err,
                    "falling back to local profile generator"
                );
            }
            Err(err) => return Err(err.to_string()),
        }
    }
    generate_core_profile_json(cfg, paths).map_err(|err| err.to_string())
}

pub async fn build_delay_probe_json_prefer_ssot_async(
    cfg: &AppConfig,
    target_nodes: &[String],
    control_addr: &str,
    bearer_token: &str,
    core_bin_hint: Option<&Path>,
) -> Result<String, String> {
    let client = core_bin_hint
        .map(|p| CoreSsotClient::new(p.to_path_buf()))
        .or_else(CoreSsotClient::discover);
    if let Some(client) = client {
        let req = DelayProbeProfileRequest::from_app_config(
            cfg,
            target_nodes,
            control_addr,
            bearer_token,
        );
        match client.build_delay_probe_async(&req).await {
            Ok(resp) => return Ok(resp.config_json),
            Err(err) if err.should_fallback_to_local() => {
                tracing::debug!(
                    event = "core_ssot_fallback_local",
                    command = "build-delay-probe",
                    reason = %err,
                    "falling back to local delay probe generator"
                );
            }
            Err(err) => return Err(err.to_string()),
        }
    }
    generate_delay_probe_profile_json(cfg, target_nodes, control_addr, bearer_token)
        .map_err(|err| err.to_string())
}

pub fn parse_uri_prefer_ssot(raw: &str) -> Result<TsubasaNode, String> {
    if let Some(client) = CoreSsotClient::discover() {
        match client.parse_uri(raw) {
            Ok(node) => {
                if !node.ip.is_empty() {
                    tracing::info!(
                        component = "core_ssot",
                        event = "uri_parsed_with_ip",
                        node = %node.name,
                        has_ip = true,
                        "parsed tsubasa URI with static tunnel ip via core SSOT"
                    );
                }
                return Ok(node);
            }
            Err(err) if err.should_fallback_to_local() => {}
            Err(err) => {
                let safe = crate::diagnostics::redact_text(&err.to_string());
                tracing::warn!(
                    component = "core_ssot",
                    event = "uri_parse_failed",
                    err = %safe,
                    "core SSOT parse-uri failed"
                );
                return Err(safe);
            }
        }
    }
    parse_tsubasa_uri(raw).map_err(|err| {
        let safe = crate::diagnostics::redact_text(&err.to_string());
        tracing::warn!(
            component = "core_ssot",
            event = "uri_parse_local_failed",
            err = %safe,
            "local tsubasa URI parse failed"
        );
        safe
    })
}

pub fn parse_subscription_prefer_ssot(body: &[u8]) -> Result<Vec<TsubasaNode>, String> {
    if let Some(client) = CoreSsotClient::discover() {
        match client.parse_subscription(body) {
            Ok(nodes) => {
                tracing::info!(
                    component = "core_ssot",
                    event = "subscription_parsed",
                    node_count = nodes.len(),
                    "parsed subscription via core SSOT"
                );
                return Ok(nodes);
            }
            Err(err) if err.should_fallback_to_local() => {}
            Err(err) => {
                let safe = crate::diagnostics::redact_text(&err.to_string());
                tracing::warn!(
                    component = "core_ssot",
                    event = "subscription_parse_failed",
                    err = %safe,
                    "core SSOT parse-subscription failed"
                );
                return Err(safe);
            }
        }
    }
    parse_subscription_body(body).map_err(|err| {
        let safe = crate::diagnostics::redact_text(&err.to_string());
        tracing::warn!(
            component = "core_ssot",
            event = "subscription_parse_local_failed",
            err = %safe,
            "local subscription parse failed"
        );
        safe
    })
}

pub async fn parse_subscription_prefer_ssot_async(body: &[u8]) -> Result<Vec<TsubasaNode>, String> {
    if let Some(client) = CoreSsotClient::discover() {
        match client.parse_subscription_async(body).await {
            Ok(nodes) => return Ok(nodes),
            Err(err) if err.should_fallback_to_local() => {}
            Err(err) => {
                let safe = crate::diagnostics::redact_text(&err.to_string());
                tracing::warn!(
                    component = "core_ssot",
                    event = "subscription_parse_async_failed",
                    err = %safe,
                    "core SSOT async parse-subscription failed"
                );
                return Err(safe);
            }
        }
    }
    parse_subscription_body(body).map_err(|err| crate::diagnostics::redact_text(&err.to_string()))
}

pub fn validate_node_prefer_ssot(node: &TsubasaNode) -> Result<TsubasaNode, String> {
    if let Some(client) = CoreSsotClient::discover() {
        match client.validate_node(node) {
            Ok(validated) => return Ok(validated),
            Err(err) if err.should_fallback_to_local() => {}
            Err(err) => {
                let safe = crate::diagnostics::redact_text(&err.to_string());
                tracing::warn!(
                    component = "core_ssot",
                    event = "node_validate_failed",
                    node = %node.name,
                    err = %safe,
                    "core SSOT validate-node failed"
                );
                return Err(safe);
            }
        }
    }
    Ok(node.clone())
}

#[must_use]
pub fn format_uri_prefer_ssot(node: &TsubasaNode) -> String {
    if let Some(client) = CoreSsotClient::discover()
        && let Ok(uri) = client.format_uri(node)
    {
        return uri;
    }
    format_tsubasa_uri(node)
}

#[must_use]
#[allow(clippy::too_many_lines)]
pub fn build_config_backup_from_app_config(
    cfg: &AppConfig,
    mode: BackupExportMode,
) -> ConfigBackup {
    let exported_at = time::OffsetDateTime::now_utc()
        .format(&time::format_description::well_known::Rfc3339)
        .unwrap_or_default();
    let redacted = mode == BackupExportMode::Redacted;
    let manual_nodes = cfg
        .nodes
        .iter()
        .filter(|n| n.subscription_id.is_none())
        .map(|n| {
            let mut input = AppNodeInput::from_model(n);
            if redacted {
                input.password = None;
                input.psk = None;
                input.via_password = None;
                input.via_psk = None;
            }
            input
        })
        .collect();
    let subscriptions = cfg
        .subscriptions
        .iter()
        .map(|s| BackupSubscription {
            name: s.name.clone(),
            url: if redacted {
                redact_subscription_url_for_backup(&s.url)
            } else {
                s.url.clone()
            },
            cadence: match s.cadence {
                SubscriptionCadence::Manual => "manual",
                SubscriptionCadence::Every6Hours => "every_6_hours",
                SubscriptionCadence::Daily => "daily",
                SubscriptionCadence::Weekly => "weekly",
            }
            .to_string(),
            enabled: s.enabled,
        })
        .collect();
    let user_rules = cfg
        .user_rules
        .iter()
        .map(|r| BackupUserRule {
            kind: Some(r.kind.label().to_string()),
            pattern: Some(r.pattern.clone()),
            outbound: non_empty_opt(&r.outbound),
            reject: r.reject,
            enabled: Some(r.enabled),
            note: r.note.clone(),
        })
        .collect();
    let remote_protocol = match cfg.settings.dns.remote_protocol {
        RemoteDnsProtocol::Doh => "doh",
        RemoteDnsProtocol::Dot => "dot",
        RemoteDnsProtocol::Doq => "doq",
    };
    let direct_protocol = match cfg.settings.dns.direct_protocol {
        DirectDnsProtocol::Doh => "doh",
        DirectDnsProtocol::Dot => "dot",
        DirectDnsProtocol::Udp => "udp",
        DirectDnsProtocol::Local => "local",
    };

    ConfigBackup {
        schema_version: CURRENT_BACKUP_SCHEMA_VERSION,
        exported_at,
        source_platform: PLATFORM_WINDOWS.to_string(),
        app_version: crate::setup_engine::APP_VERSION.to_string(),
        redacted,
        manual_nodes,
        subscriptions,
        user_rules,
        custom_groups: cfg
            .custom_groups
            .iter()
            .map(AppCustomGroup::from_model)
            .collect(),
        custom_rule_sets: cfg
            .custom_rule_sets
            .iter()
            .map(AppCustomRuleSet::from_model)
            .collect(),
        selected_members: cfg.selected_members.clone(),
        settings: BackupCoreSettings {
            outbound_mode: cfg.settings.outbound_mode.as_clash_mode().to_string(),
            ruleset_cadence: cfg.settings.ruleset_cadence.as_str().to_string(),
            url_test_url: cfg.settings.url_test_url.clone(),
            log_level: cfg.settings.log_level.clone(),
            mixed_port: cfg.settings.mixed_port,
            allow_lan: cfg.settings.allow_lan,
            dns: Some(AppDnsInput {
                disable_fakeip: cfg.settings.dns.disable_fakeip,
                fakeip_v4_range: cfg.settings.dns.fakeip_v4_range.clone(),
                fakeip_v6_range: cfg.settings.dns.fakeip_v6_range.clone(),
                remote_protocol: remote_protocol.to_string(),
                remote_server: cfg.settings.dns.remote_server.clone(),
                direct_protocol: direct_protocol.to_string(),
                direct_server: cfg.settings.dns.direct_server.clone(),
                bootstrap_server: cfg.settings.dns.bootstrap_server.clone(),
                enable_ipv6: cfg.settings.dns.enable_ipv6,
            }),
            protocol_defaults: AppProtocolOptions::from_tuning(&cfg.settings.protocol_defaults),
        },
    }
}

pub fn export_backup_prefer_ssot(
    cfg: &AppConfig,
    mode: BackupExportMode,
) -> Result<ConfigBackup, String> {
    let raw_backup = build_config_backup_from_app_config(cfg, BackupExportMode::WithCredentials);
    if let Some(client) = CoreSsotClient::discover() {
        let req = ExportBackupRequest {
            mode: mode.as_str().to_string(),
            backup: raw_backup,
        };
        match client.export_backup(&req) {
            Ok(exported) => return Ok(exported),
            Err(err) if err.should_fallback_to_local() => {}
            Err(err) => return Err(err.to_string()),
        }
    }
    Ok(build_config_backup_from_app_config(cfg, mode))
}

pub fn validate_backup_prefer_ssot(raw_json: &[u8]) -> Result<ValidateBackupResponse, String> {
    if let Some(client) = CoreSsotClient::discover() {
        match client.validate_backup(raw_json) {
            Ok(resp) => return Ok(resp),
            Err(err) if err.should_fallback_to_local() => {}
            Err(err) => return Err(err.to_string()),
        }
    }
    validate_backup_local(raw_json)
}

pub fn validate_backup_local(raw_json: &[u8]) -> Result<ValidateBackupResponse, String> {
    let backup: ConfigBackup =
        serde_json::from_slice(raw_json).map_err(|err| format!("配置备份 JSON 解析失败: {err}"))?;
    if backup.schema_version == 0 || backup.schema_version > CURRENT_BACKUP_SCHEMA_VERSION {
        return Err(format!(
            "不支持的配置备份版本 schema_version={}（当前支持 {}）",
            backup.schema_version, CURRENT_BACKUP_SCHEMA_VERSION
        ));
    }
    let nodes_missing_credentials = backup
        .manual_nodes
        .iter()
        .filter(|n| {
            n.password.as_deref().unwrap_or_default().trim().is_empty()
                && n.psk.as_deref().unwrap_or_default().trim().is_empty()
        })
        .count();
    let subscriptions_redacted = backup
        .subscriptions
        .iter()
        .filter(|s| s.url.contains("REDACTED"))
        .count();
    let mut warnings = Vec::new();
    if backup.redacted || nodes_missing_credentials > 0 || subscriptions_redacted > 0 {
        warnings.push("该备份为脱敏导出，导入后需手动补填节点密码或订阅令牌。".to_string());
    }
    let summary = BackupSummary {
        manual_node_count: backup.manual_nodes.len(),
        nodes_missing_credentials,
        subscription_count: backup.subscriptions.len(),
        subscriptions_redacted,
        user_rule_count: backup.user_rules.len(),
        custom_group_count: backup.custom_groups.len(),
        custom_rule_set_count: backup.custom_rule_sets.len(),
    };
    Ok(ValidateBackupResponse {
        valid: true,
        schema_version: backup.schema_version,
        original_schema_version: backup.schema_version,
        migrated: false,
        redacted: backup.redacted,
        summary,
        warnings,
        backup,
    })
}

#[allow(clippy::too_many_lines)]
pub fn apply_backup_to_app_config(
    cfg: &mut AppConfig,
    backup: &ConfigBackup,
    mode: BackupImportMode,
) {
    if mode == BackupImportMode::Overwrite {
        cfg.nodes.clear();
        cfg.subscriptions.clear();
        cfg.custom_groups.clear();
        cfg.custom_rule_sets.clear();
        cfg.user_rules.clear();
        cfg.selected_members.clear();
    }

    for node_in in &backup.manual_nodes {
        let has_imported_psk = node_in.psk.as_deref().is_some_and(|s| !s.trim().is_empty());
        let mut imported = node_in.clone().into_model();
        if mode == BackupImportMode::Merge
            && let Some(existing) = cfg
                .nodes
                .iter_mut()
                .find(|n| n.subscription_id.is_none() && n.name == imported.name)
        {
            let keep_pwd = existing.password.clone();
            let keep_via = existing.via.clone();
            let keep_id = existing.id;
            *existing = imported;
            existing.id = keep_id;
            if existing.password.trim().is_empty() {
                existing.password = keep_pwd;
            }
            if existing.via.trim().is_empty() {
                existing.via = keep_via;
            }
            if existing.password.trim().is_empty() && !has_imported_psk {
                existing.enabled = false;
            }
        } else {
            if imported.password.trim().is_empty() && !has_imported_psk {
                imported.enabled = false;
            }
            cfg.nodes.push(imported);
        }
    }

    for sub_in in &backup.subscriptions {
        let cadence = match sub_in.cadence.trim().to_ascii_lowercase().as_str() {
            "manual" => SubscriptionCadence::Manual,
            "every_6_hours" => SubscriptionCadence::Every6Hours,
            "weekly" => SubscriptionCadence::Weekly,
            _ => SubscriptionCadence::Daily,
        };
        if mode == BackupImportMode::Merge
            && let Some(existing) = cfg
                .subscriptions
                .iter_mut()
                .find(|s| s.name == sub_in.name || s.url == sub_in.url)
        {
            existing.name.clone_from(&sub_in.name);
            if !sub_in.url.contains("REDACTED") {
                existing.url.clone_from(&sub_in.url);
            }
            existing.cadence = cadence;
            existing.enabled = sub_in.enabled;
        } else {
            let mut sub = SubscriptionSource::new(sub_in.name.clone(), sub_in.url.clone());
            sub.cadence = cadence;
            sub.enabled = sub_in.enabled;
            cfg.subscriptions.push(sub);
        }
    }

    for group_in in &backup.custom_groups {
        let gtype = match group_in.group_type.trim().to_ascii_lowercase().as_str() {
            "urltest" => CustomGroupType::Urltest,
            "fallback" => CustomGroupType::Fallback,
            "loadbalance" => CustomGroupType::Loadbalance,
            _ => CustomGroupType::Selector,
        };
        let converted = CustomGroupConfig {
            id: uuid::Uuid::new_v4(),
            tag: group_in.tag.clone(),
            group_type: gtype,
            outbounds: group_in.outbounds.clone(),
            default_member: group_in.default.clone(),
            url: group_in.url.clone(),
            interval: group_in.interval.clone(),
            tolerance_ms: group_in.tolerance,
            strategy: group_in.strategy.clone(),
            interrupt_exist_connections: group_in.interrupt_exist_connections,
        };
        if mode == BackupImportMode::Merge
            && let Some(existing) = cfg
                .custom_groups
                .iter_mut()
                .find(|g| g.tag == converted.tag)
        {
            let keep_id = existing.id;
            *existing = converted;
            existing.id = keep_id;
        } else {
            cfg.custom_groups.push(converted);
        }
    }

    for rs_in in &backup.custom_rule_sets {
        let converted = rs_in.clone().into_model();
        if mode == BackupImportMode::Merge
            && let Some(existing) = cfg
                .custom_rule_sets
                .iter_mut()
                .find(|r| r.tag == converted.tag)
        {
            let keep_id = existing.id;
            *existing = converted;
            existing.id = keep_id;
        } else {
            cfg.custom_rule_sets.push(converted);
        }
    }

    for rule_in in &backup.user_rules {
        let kind = match rule_in
            .kind
            .as_deref()
            .unwrap_or_default()
            .trim()
            .to_ascii_uppercase()
            .as_str()
        {
            "DOMAIN" => RuleMatcherKind::Domain,
            "DOMAIN-KEYWORD" => RuleMatcherKind::DomainKeyword,
            "DOMAIN-REGEX" => RuleMatcherKind::DomainRegex,
            "IP-CIDR" => RuleMatcherKind::IpCidr,
            "PROCESS-NAME" => RuleMatcherKind::ProcessName,
            _ => RuleMatcherKind::DomainSuffix,
        };
        let pattern = rule_in.pattern.clone().unwrap_or_default();
        if pattern.trim().is_empty() {
            continue;
        }
        let outbound = rule_in.outbound.clone().unwrap_or_default();
        let mut rule = UserRule::new(kind, pattern, outbound, rule_in.reject);
        rule.enabled = rule_in.enabled.unwrap_or(true);
        rule.note.clone_from(&rule_in.note);
        if mode == BackupImportMode::Merge
            && cfg
                .user_rules
                .iter()
                .any(|r| r.kind == rule.kind && r.pattern.eq_ignore_ascii_case(&rule.pattern))
        {
            continue;
        }
        cfg.user_rules.push(rule);
    }

    for (k, v) in &backup.selected_members {
        cfg.selected_members.insert(k.clone(), v.clone());
    }

    let s = &backup.settings;
    match s.outbound_mode.trim().to_ascii_lowercase().as_str() {
        "global" => cfg.settings.outbound_mode = UiOutboundMode::Global,
        "direct" => cfg.settings.outbound_mode = UiOutboundMode::Direct,
        "rule" => cfg.settings.outbound_mode = UiOutboundMode::Rule,
        _ => {}
    }
    match s.ruleset_cadence.trim().to_ascii_lowercase().as_str() {
        "manual" => cfg.settings.ruleset_cadence = RulesetCadence::Manual,
        "daily" => cfg.settings.ruleset_cadence = RulesetCadence::Daily,
        "weekly" => cfg.settings.ruleset_cadence = RulesetCadence::Weekly,
        _ => {}
    }
    if !s.url_test_url.trim().is_empty() {
        cfg.settings.url_test_url.clone_from(&s.url_test_url);
    }
    if !s.log_level.trim().is_empty() {
        cfg.settings.log_level.clone_from(&s.log_level);
    }
    if s.mixed_port >= 1024 {
        cfg.settings.mixed_port = s.mixed_port;
    }
    cfg.settings.allow_lan = s.allow_lan;
    if let Some(dns) = &s.dns {
        cfg.settings.dns.disable_fakeip = dns.disable_fakeip;
        if !dns.fakeip_v4_range.trim().is_empty() {
            cfg.settings
                .dns
                .fakeip_v4_range
                .clone_from(&dns.fakeip_v4_range);
        }
        if !dns.fakeip_v6_range.trim().is_empty() {
            cfg.settings
                .dns
                .fakeip_v6_range
                .clone_from(&dns.fakeip_v6_range);
        }
        match dns.remote_protocol.trim().to_ascii_lowercase().as_str() {
            "dot" => cfg.settings.dns.remote_protocol = RemoteDnsProtocol::Dot,
            "doq" => cfg.settings.dns.remote_protocol = RemoteDnsProtocol::Doq,
            "doh" => cfg.settings.dns.remote_protocol = RemoteDnsProtocol::Doh,
            _ => {}
        }
        if !dns.remote_server.trim().is_empty() {
            cfg.settings
                .dns
                .remote_server
                .clone_from(&dns.remote_server);
        }
        match dns.direct_protocol.trim().to_ascii_lowercase().as_str() {
            "dot" => cfg.settings.dns.direct_protocol = DirectDnsProtocol::Dot,
            "udp" => cfg.settings.dns.direct_protocol = DirectDnsProtocol::Udp,
            "local" => cfg.settings.dns.direct_protocol = DirectDnsProtocol::Local,
            "doh" => cfg.settings.dns.direct_protocol = DirectDnsProtocol::Doh,
            _ => {}
        }
        if !dns.direct_server.trim().is_empty() {
            cfg.settings
                .dns
                .direct_server
                .clone_from(&dns.direct_server);
        }
        cfg.settings
            .dns
            .bootstrap_server
            .clone_from(&dns.bootstrap_server);
        cfg.settings.dns.enable_ipv6 = dns.enable_ipv6;
    }
    if let Some(proto) = &s.protocol_defaults {
        cfg.settings.protocol_defaults = proto.clone().into_tuning();
    } else if mode == BackupImportMode::Overwrite {
        cfg.settings.protocol_defaults = ProtocolTuning::default();
    }

    cfg.deduplicate_node_names();
    let _ = cfg.disable_orphaned_user_rules();
}

fn redact_subscription_url_for_backup(raw: &str) -> String {
    let Ok(mut parsed) = url::Url::parse(raw.trim()) else {
        return raw.to_string();
    };
    if !parsed.username().is_empty() {
        let _ = parsed.set_username("REDACTED");
    }
    if parsed.password().is_some() {
        let _ = parsed.set_password(Some("REDACTED"));
    }
    let path_segments: Vec<String> = parsed
        .path_segments()
        .map(|segs| segs.map(ToString::to_string).collect())
        .unwrap_or_default();
    if path_segments.len() >= 2 && path_segments.iter().any(|s| s.eq_ignore_ascii_case("sub")) {
        let mut rewritten = Vec::with_capacity(path_segments.len());
        let mut redact_next = false;
        for seg in path_segments {
            if redact_next {
                rewritten.push("REDACTED".to_string());
                redact_next = false;
            } else {
                if seg.eq_ignore_ascii_case("sub") {
                    redact_next = true;
                }
                rewritten.push(seg);
            }
        }
        parsed.set_path(&format!("/{}", rewritten.join("/")));
    }
    let sensitive_keys = [
        "token",
        "key",
        "secret",
        "auth",
        "password",
        "pass",
        "sig",
        "signature",
        "access_token",
        "api_key",
        "apikey",
    ];
    let query_pairs: Vec<(String, String)> = parsed
        .query_pairs()
        .map(|(k, v)| {
            let k_owned = k.into_owned();
            if sensitive_keys
                .iter()
                .any(|s| s.eq_ignore_ascii_case(&k_owned))
            {
                (k_owned, "REDACTED".to_string())
            } else {
                (k_owned, v.into_owned())
            }
        })
        .collect();
    if !query_pairs.is_empty() {
        parsed.query_pairs_mut().clear().extend_pairs(query_pairs);
    }
    parsed.to_string()
}

#[must_use]
pub fn split_also_list(raw: &str) -> Vec<String> {
    raw.split([',', '\n', '\r', ' '])
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string)
        .collect()
}

fn interpret_exit(
    command: &'static str,
    code: Option<i32>,
    success: bool,
    stdout: Vec<u8>,
    stderr: &[u8],
) -> Result<Vec<u8>, CoreSsotError> {
    if success {
        return Ok(stdout);
    }
    let stderr_text = String::from_utf8_lossy(stderr).trim().to_string();
    if code == Some(2) && stderr_text.contains("unknown command") {
        return Err(CoreSsotError::UnsupportedCommand {
            command,
            stderr: stderr_text,
        });
    }
    Err(CoreSsotError::CommandFailed {
        command,
        code,
        stderr: stderr_text,
    })
}

fn decode_json<T: serde::de::DeserializeOwned>(
    command: &'static str,
    bytes: &[u8],
) -> Result<T, CoreSsotError> {
    serde_json::from_slice(bytes).map_err(|err| CoreSsotError::Decode {
        command,
        detail: err.to_string(),
    })
}

fn merge_validated_node(original: &TsubasaNode, normalized: SsotNode) -> TsubasaNode {
    let mut updated = original.clone();
    updated.name = normalized.name;
    updated.server = normalized.server;
    updated.password = normalized.password;
    updated.transport = normalized.transport;
    updated.obfs = normalized.obfs;
    updated.obfs_prefix = normalized.obfs_prefix;
    updated.sni = normalized.sni;
    updated.pin = normalized.pin;
    updated.look = normalized.look;
    updated.hello = normalized.hello;
    updated.ip = normalized.ip;
    updated.via = normalized.via;
    updated.also = split_also_list(&normalized.also);
    updated
}

fn non_empty_opt(raw: &str) -> Option<String> {
    (!raw.is_empty()).then(|| raw.to_string())
}

fn non_empty_trimmed(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    (!trimmed.is_empty()).then(|| trimmed.to_string())
}

#[allow(clippy::trivially_copy_pass_by_ref)]
const fn is_zero_u16(val: &u16) -> bool {
    *val == 0
}

#[allow(clippy::trivially_copy_pass_by_ref)]
const fn is_zero_u32(val: &u32) -> bool {
    *val == 0
}
