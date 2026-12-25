use std::time::Duration;

use tsubasax_ipc::{
    ClientConfig, ControlApiCredentials, CoreState, Endpoint, HelperStatus, InboundMode, IpcClient,
    IpcError, NetworkSnapshotInfo, OutboundMode, RecoveryReport,
};

pub const UI_CLIENT_NAME: &str = "tsubasax-windows-ui";
pub const UI_PROBE_CLIENT_NAME: &str = "tsubasax-windows-ui-probe";
pub const UI_CLIENT_VERSION: &str = env!("CARGO_PKG_VERSION");

const DEFAULT_STOP_GRACE_MS: u64 = 5_000;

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
            "connected to tsubasax-helper"
        );
        client.get_status().await
    }

    pub async fn start_core(
        &self,
        config_path: String,
        inbound_mode: InboundMode,
        outbound_mode: OutboundMode,
    ) -> Result<HelperStatus, IpcError> {
        let mut client = self.connect_ui_session().await?;
        let _ = client
            .start_core(config_path, None, None, inbound_mode, outbound_mode)
            .await?;
        client.get_status().await
    }

    pub async fn stop_core(&self) -> Result<HelperStatus, IpcError> {
        let mut client = self.connect_ui_session().await?;
        let _ = client.stop_core(DEFAULT_STOP_GRACE_MS).await?;
        client.get_status().await
    }

    pub async fn restart_core(&self, config_path: String) -> Result<HelperStatus, IpcError> {
        let mut client = self.connect_ui_session().await?;
        let _ = client
            .restart_core(config_path, None, None, DEFAULT_STOP_GRACE_MS)
            .await?;
        client.get_status().await
    }

    pub async fn reload_config(&self, config_path: String) -> Result<HelperStatus, IpcError> {
        let mut client = self.connect_ui_session().await?;
        let _ = client.reload_config(config_path).await?;
        client.get_status().await
    }

    pub async fn set_inbound_mode(&self, mode: InboundMode) -> Result<HelperStatus, IpcError> {
        let mut client = self.connect_ui_session().await?;
        let _ = client.set_inbound_mode(mode).await?;
        client.get_status().await
    }

    pub async fn set_outbound_mode(&self, mode: OutboundMode) -> Result<HelperStatus, IpcError> {
        let mut client = self.connect_ui_session().await?;
        let _ = client.set_outbound_mode(mode).await?;
        client.get_status().await
    }

    pub async fn capture_network_snapshot(&self) -> Result<NetworkSnapshotInfo, IpcError> {
        let mut client = self.connect_ui_session().await?;
        client.capture_network_snapshot().await
    }

    pub async fn recover_network(&self, force: bool) -> Result<RecoveryReport, IpcError> {
        let mut client = IpcClient::connect(&self.config).await?;
        client.recover_network(force).await
    }

    pub async fn get_control_api_credentials(&self) -> Result<ControlApiCredentials, IpcError> {
        let mut client = IpcClient::connect(&self.config).await?;
        client.get_control_api_credentials().await
    }

    async fn connect_ui_session(&self) -> Result<IpcClient, IpcError> {
        let mut client = IpcClient::connect(&self.config).await?;
        let _ = client.handshake(UI_CLIENT_NAME, UI_CLIENT_VERSION).await?;
        Ok(client)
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
