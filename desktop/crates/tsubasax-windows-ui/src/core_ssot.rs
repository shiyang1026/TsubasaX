use std::collections::BTreeMap;
use std::io::{Read as _, Write as _};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use thiserror::Error;
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};

use crate::model::{
    AppConfig, CustomGroupConfig, DirectDnsProtocol, RemoteDnsProtocol, TsubasaNode, UiInboundMode,
    UserRule,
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
    pub via: String,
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
            via: node.via.clone(),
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
        node.via = self.via;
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

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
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
            enabled: Some(node.enabled),
        }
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
pub struct AppProfileRequest {
    pub platform: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub inbound_mode: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub outbound_mode: String,
    pub nodes: Vec<AppNodeInput>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub selected_members: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub custom_groups: Vec<AppCustomGroup>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub user_rules: Vec<AppUserRule>,
    pub dns: AppDnsInput,
    #[serde(default, skip_serializing_if = "is_zero_u16")]
    pub mixed_port: u16,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub allow_lan: bool,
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

        Self {
            platform: PLATFORM_WINDOWS.to_string(),
            inbound_mode: inbound_mode.to_string(),
            outbound_mode: cfg.settings.outbound_mode.as_clash_mode().to_string(),
            nodes: cfg.nodes.iter().map(AppNodeInput::from_model).collect(),
            selected_members: cfg.selected_members.clone(),
            custom_groups: cfg
                .custom_groups
                .iter()
                .map(AppCustomGroup::from_model)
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
            mixed_port: cfg.settings.mixed_port,
            allow_lan: false,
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

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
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
        }
    }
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
            Ok(node) => return Ok(node),
            Err(err) if err.should_fallback_to_local() => {}
            Err(err) => return Err(err.to_string()),
        }
    }
    parse_tsubasa_uri(raw).map_err(|err| err.to_string())
}

pub fn parse_subscription_prefer_ssot(body: &[u8]) -> Result<Vec<TsubasaNode>, String> {
    if let Some(client) = CoreSsotClient::discover() {
        match client.parse_subscription(body) {
            Ok(nodes) => return Ok(nodes),
            Err(err) if err.should_fallback_to_local() => {}
            Err(err) => return Err(err.to_string()),
        }
    }
    parse_subscription_body(body).map_err(|err| err.to_string())
}

pub async fn parse_subscription_prefer_ssot_async(body: &[u8]) -> Result<Vec<TsubasaNode>, String> {
    if let Some(client) = CoreSsotClient::discover() {
        match client.parse_subscription_async(body).await {
            Ok(nodes) => return Ok(nodes),
            Err(err) if err.should_fallback_to_local() => {}
            Err(err) => return Err(err.to_string()),
        }
    }
    parse_subscription_body(body).map_err(|err| err.to_string())
}

pub fn validate_node_prefer_ssot(node: &TsubasaNode) -> Result<TsubasaNode, String> {
    if let Some(client) = CoreSsotClient::discover() {
        match client.validate_node(node) {
            Ok(validated) => return Ok(validated),
            Err(err) if err.should_fallback_to_local() => {}
            Err(err) => return Err(err.to_string()),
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
    updated.via = normalized.via;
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
