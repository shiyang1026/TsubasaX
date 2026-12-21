use std::fmt;
use std::path::{Component, Path};

use serde::{Deserialize, Serialize};

use crate::error::IpcError;

pub const PROTOCOL_VERSION: u16 = 1;
const MIN_TUN_MTU: u16 = 576;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RequestEnvelope {
    pub version: u16,
    pub id: u64,
    pub payload: Request,
}

impl RequestEnvelope {
    #[must_use]
    pub const fn new(id: u64, payload: Request) -> Self {
        Self {
            version: PROTOCOL_VERSION,
            id,
            payload,
        }
    }

    pub fn validate(&self) -> Result<(), IpcError> {
        if self.version != PROTOCOL_VERSION {
            return Err(IpcError::UnsupportedProtocolVersion {
                expected: PROTOCOL_VERSION,
                actual: self.version,
            });
        }
        if self.id == 0 {
            return Err(IpcError::InvalidPayload(
                "request id must be non-zero".to_string(),
            ));
        }
        self.payload.validate()
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ResponseEnvelope {
    pub version: u16,
    pub id: u64,
    pub result: ResponseResult,
}

impl ResponseEnvelope {
    #[must_use]
    pub const fn ok(id: u64, response: Response) -> Self {
        Self {
            version: PROTOCOL_VERSION,
            id,
            result: ResponseResult::Ok(response),
        }
    }

    #[must_use]
    pub const fn err(id: u64, error: ProtocolError) -> Self {
        Self {
            version: PROTOCOL_VERSION,
            id,
            result: ResponseResult::Err(error),
        }
    }

    pub fn validate(&self) -> Result<(), IpcError> {
        if self.version != PROTOCOL_VERSION {
            return Err(IpcError::UnsupportedProtocolVersion {
                expected: PROTOCOL_VERSION,
                actual: self.version,
            });
        }
        if self.id == 0 && matches!(self.result, ResponseResult::Ok(_)) {
            return Err(IpcError::InvalidPayload(
                "response id must be non-zero".to_string(),
            ));
        }
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(
    tag = "status",
    content = "data",
    rename_all = "snake_case",
    deny_unknown_fields
)]
pub enum ResponseResult {
    Ok(Response),
    Err(ProtocolError),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ErrorCode {
    UnsupportedVersion,
    InvalidRequest,
    Unauthorized,
    InvalidState,
    NotFound,
    Timeout,
    Internal,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProtocolError {
    pub code: ErrorCode,
    pub message: String,
    pub retryable: bool,
}

impl ProtocolError {
    #[must_use]
    pub fn new(code: ErrorCode, message: impl Into<String>, retryable: bool) -> Self {
        Self {
            code,
            message: message.into(),
            retryable,
        }
    }
}

impl fmt::Display for ProtocolError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{:?}: {}", self.code, self.message)
    }
}

impl std::error::Error for ProtocolError {}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CoreState {
    Stopped,
    Starting,
    Running,
    Stopping,
    Failed,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub enum InboundMode {
    Off,
    SystemProxy {
        listen_addr: String,
        bypass_list: Vec<String>,
    },
    Tun {
        interface_name: String,
        mtu: u16,
        strict_route: bool,
        ipv6: bool,
    },
}

impl InboundMode {
    pub fn validate(&self) -> Result<(), IpcError> {
        match self {
            Self::Off => Ok(()),
            Self::SystemProxy {
                listen_addr,
                bypass_list,
            } => {
                validate_non_empty_token("listen_addr", listen_addr)?;
                for entry in bypass_list {
                    validate_non_empty_no_control("bypass_list entry", entry)?;
                }
                Ok(())
            }
            Self::Tun {
                interface_name,
                mtu,
                ..
            } => {
                validate_interface_name(interface_name)?;
                if *mtu < MIN_TUN_MTU {
                    return Err(IpcError::InvalidPayload(format!(
                        "tun mtu must be at least {MIN_TUN_MTU}, got {mtu}"
                    )));
                }
                Ok(())
            }
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OutboundMode {
    Rule,
    Global,
    Direct,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(
    tag = "method",
    content = "params",
    rename_all = "snake_case",
    deny_unknown_fields
)]
pub enum Request {
    Handshake {
        client_name: String,
        client_version: String,
    },
    Ping,
    GetStatus,
    StartCore {
        config_path: String,
        working_dir: Option<String>,
        temp_dir: Option<String>,
        inbound_mode: InboundMode,
        outbound_mode: OutboundMode,
    },
    StopCore {
        graceful_timeout_ms: u64,
    },
    RestartCore {
        config_path: String,
        working_dir: Option<String>,
        temp_dir: Option<String>,
        graceful_timeout_ms: u64,
    },
    ReloadConfig {
        config_path: String,
    },
    SetInboundMode {
        mode: InboundMode,
    },
    SetOutboundMode {
        mode: OutboundMode,
    },
    CaptureNetworkSnapshot,
    RecoverNetwork {
        force: bool,
    },
    GetControlApiCredentials,
}

impl Request {
    #[must_use]
    pub const fn method_name(&self) -> &'static str {
        match self {
            Self::Handshake { .. } => "handshake",
            Self::Ping => "ping",
            Self::GetStatus => "get_status",
            Self::StartCore { .. } => "start_core",
            Self::StopCore { .. } => "stop_core",
            Self::RestartCore { .. } => "restart_core",
            Self::ReloadConfig { .. } => "reload_config",
            Self::SetInboundMode { .. } => "set_inbound_mode",
            Self::SetOutboundMode { .. } => "set_outbound_mode",
            Self::CaptureNetworkSnapshot => "capture_network_snapshot",
            Self::RecoverNetwork { .. } => "recover_network",
            Self::GetControlApiCredentials => "get_control_api_credentials",
        }
    }

    pub fn validate(&self) -> Result<(), IpcError> {
        match self {
            Self::Handshake {
                client_name,
                client_version,
            } => {
                validate_non_empty_no_control("client_name", client_name)?;
                validate_non_empty_no_control("client_version", client_version)?;
                Ok(())
            }
            Self::Ping
            | Self::GetStatus
            | Self::SetOutboundMode { .. }
            | Self::CaptureNetworkSnapshot
            | Self::RecoverNetwork { .. }
            | Self::GetControlApiCredentials => Ok(()),
            Self::StartCore {
                config_path,
                working_dir,
                temp_dir,
                inbound_mode,
                ..
            } => {
                validate_path_string("config_path", config_path)?;
                validate_optional_path("working_dir", working_dir.as_deref())?;
                validate_optional_path("temp_dir", temp_dir.as_deref())?;
                inbound_mode.validate()
            }
            Self::StopCore {
                graceful_timeout_ms,
            } => validate_timeout_ms(*graceful_timeout_ms),
            Self::RestartCore {
                config_path,
                working_dir,
                temp_dir,
                graceful_timeout_ms,
            } => {
                validate_path_string("config_path", config_path)?;
                validate_optional_path("working_dir", working_dir.as_deref())?;
                validate_optional_path("temp_dir", temp_dir.as_deref())?;
                validate_timeout_ms(*graceful_timeout_ms)
            }
            Self::ReloadConfig { config_path } => validate_path_string("config_path", config_path),
            Self::SetInboundMode { mode } => mode.validate(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(
    tag = "type",
    content = "value",
    rename_all = "snake_case",
    deny_unknown_fields
)]
pub enum Response {
    HandshakeAck(HandshakeAck),
    Pong { server_time_ms: u64 },
    Status(HelperStatus),
    CoreLifecycle(CoreLifecycleAck),
    ModeState(ModeState),
    NetworkSnapshot(NetworkSnapshotInfo),
    Recovery(RecoveryReport),
    ControlApiCredentials(ControlApiCredentials),
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ControlApiCredentials {
    pub addr: String,
    pub bearer_token: String,
}

impl fmt::Debug for ControlApiCredentials {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ControlApiCredentials")
            .field("addr", &self.addr)
            .field("bearer_token", &"[REDACTED]")
            .finish()
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct HandshakeAck {
    pub helper_version: String,
    pub protocol_version: u16,
    pub platform: String,
    pub capabilities: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct HelperStatus {
    pub helper_version: String,
    pub helper_pid: u32,
    pub uptime_secs: u64,
    pub core_state: CoreState,
    pub core_pid: Option<u32>,
    pub active_config_path: Option<String>,
    pub inbound_mode: InboundMode,
    pub outbound_mode: OutboundMode,
    pub network_snapshot_present: bool,
    pub last_error: Option<String>,
    #[serde(default)]
    pub resolved_mixed_addr: Option<String>,
    #[serde(default)]
    pub control_api_addr: Option<String>,
    #[serde(default)]
    pub last_recovery_summary: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CoreLifecycleAck {
    pub state: CoreState,
    pub core_pid: Option<u32>,
    pub started_at_ms: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ModeState {
    pub inbound_mode: InboundMode,
    pub outbound_mode: OutboundMode,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NetworkSnapshotInfo {
    pub snapshot_id: String,
    pub captured_at_ms: u64,
    pub has_system_proxy: bool,
    pub has_dns: bool,
    pub has_routes: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RecoveryItem {
    SystemProxy,
    Dns,
    Routes,
    Firewall,
    TunInterface,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RecoveryReport {
    pub recovered: bool,
    pub restored_items: Vec<RecoveryItem>,
    pub warnings: Vec<String>,
}

fn validate_non_empty_no_control(field: &str, value: &str) -> Result<(), IpcError> {
    if value.trim().is_empty() {
        return Err(IpcError::InvalidPayload(format!(
            "{field} must not be empty"
        )));
    }
    if value.chars().any(char::is_control) {
        return Err(IpcError::InvalidPayload(format!(
            "{field} must not contain control characters"
        )));
    }
    Ok(())
}

fn validate_non_empty_token(field: &str, value: &str) -> Result<(), IpcError> {
    validate_non_empty_no_control(field, value)?;
    if value.chars().any(char::is_whitespace) {
        return Err(IpcError::InvalidPayload(format!(
            "{field} must not contain whitespace"
        )));
    }
    Ok(())
}

fn validate_interface_name(name: &str) -> Result<(), IpcError> {
    validate_non_empty_token("interface_name", name)?;
    if !name
        .chars()
        .all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, '-' | '_'))
    {
        return Err(IpcError::InvalidPayload(
            "interface_name must contain only ASCII alphanumeric, '-' or '_'".to_string(),
        ));
    }
    Ok(())
}

fn validate_path_string(field: &str, path: &str) -> Result<(), IpcError> {
    if path.trim().is_empty() {
        return Err(IpcError::InvalidPayload(format!(
            "{field} must not be empty"
        )));
    }
    if path.contains('\0') || path.chars().any(char::is_control) {
        return Err(IpcError::InvalidPayload(format!(
            "{field} must not contain NUL or control characters"
        )));
    }
    if path.split(['/', '\\']).any(|segment| segment == "..")
        || Path::new(path)
            .components()
            .any(|component| matches!(component, Component::ParentDir))
    {
        return Err(IpcError::InvalidPayload(format!(
            "{field} must not contain parent directory traversal segments"
        )));
    }
    Ok(())
}

fn validate_optional_path(field: &str, path: Option<&str>) -> Result<(), IpcError> {
    match path {
        Some(value) => validate_path_string(field, value),
        None => Ok(()),
    }
}

fn validate_timeout_ms(timeout_ms: u64) -> Result<(), IpcError> {
    if timeout_ms == 0 {
        return Err(IpcError::InvalidPayload(
            "graceful_timeout_ms must be greater than zero".to_string(),
        ));
    }
    Ok(())
}
