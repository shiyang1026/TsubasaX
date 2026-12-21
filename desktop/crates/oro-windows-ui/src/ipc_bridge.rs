use std::time::Duration;

use oro_ipc::{
    ClientConfig, ControlApiCredentials, CoreState, Endpoint, HelperStatus, InboundMode, IpcClient,
    IpcError, OutboundMode, RecoveryReport,
};

pub const UI_CLIENT_NAME: &str = "oro-windows-ui";
pub const UI_PROBE_CLIENT_NAME: &str = "oro-windows-ui-probe";
pub const UI_CLIENT_VERSION: &str = env!("CARGO_PKG_VERSION");

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UiConnectionState {
    Disconnected,
    Connected(HelperStatus),
    Error(String),
}

#[derive(Debug, Clone)]
pub struct HelperBridge {
    config: ClientConfig,
}

impl HelperBridge {
    #[must_use]
    pub fn new(endpoint: Endpoint) -> Self {
        Self {
            config: ClientConfig::new(endpoint),
        }
    }

    #[must_use]
    pub fn with_io_timeout(mut self, timeout: Duration) -> Self {
        self.config = self.config.with_io_timeout(timeout);
        self
    }

    #[must_use]
    pub fn endpoint(&self) -> &Endpoint {
        &self.config.endpoint
    }

    pub async fn probe_status(&self) -> Result<HelperStatus, IpcError> {
        let mut client = IpcClient::connect(&self.config).await?;
        let ack = client
            .handshake(UI_PROBE_CLIENT_NAME, UI_CLIENT_VERSION)
            .await?;
        tracing::info!(
            event = "helper_handshake_ok",
            helper_version = %ack.helper_version,
            protocol_version = ack.protocol_version,
            "connected to oro-helper"
        );
        client.get_status().await
    }

    pub async fn recover_network(&self, force: bool) -> Result<RecoveryReport, IpcError> {
        let mut client = IpcClient::connect(&self.config).await?;
        client.recover_network(force).await
    }

    pub async fn get_control_api_credentials(&self) -> Result<ControlApiCredentials, IpcError> {
        let mut client = IpcClient::connect(&self.config).await?;
        client.get_control_api_credentials().await
    }
}

#[must_use]
pub fn format_status_summary(state: &UiConnectionState) -> String {
    match state {
        UiConnectionState::Disconnected => "Helper: disconnected".to_string(),
        UiConnectionState::Error(msg) => format!("Helper error: {msg}"),
        UiConnectionState::Connected(status) => {
            let core = format_core_state(status.core_state);
            let inbound = format_inbound_mode(&status.inbound_mode);
            let outbound = format_outbound_mode(status.outbound_mode);
            format!(
                "Helper v{} (pid {}) | core={core} | inbound={inbound} | outbound={outbound}",
                status.helper_version, status.helper_pid
            )
        }
    }
}

const fn format_core_state(state: CoreState) -> &'static str {
    match state {
        CoreState::Stopped => "stopped",
        CoreState::Starting => "starting",
        CoreState::Running => "running",
        CoreState::Stopping => "stopping",
        CoreState::Failed => "failed",
    }
}

const fn format_inbound_mode(mode: &InboundMode) -> &'static str {
    match mode {
        InboundMode::Off => "off",
        InboundMode::SystemProxy { .. } => "system_proxy",
        InboundMode::Tun { .. } => "tun",
    }
}

const fn format_outbound_mode(mode: OutboundMode) -> &'static str {
    match mode {
        OutboundMode::Rule => "rule",
        OutboundMode::Global => "global",
        OutboundMode::Direct => "direct",
    }
}
