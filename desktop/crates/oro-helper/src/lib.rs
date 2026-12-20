use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use oro_ipc::transport::DEFAULT_IO_TIMEOUT;
use oro_ipc::{
    CoreLifecycleAck, CoreState, Endpoint, ErrorCode, FrameConfig, HandlerFuture, HandshakeAck,
    HelperStatus, InboundMode, IpcError, IpcServer, ModeState, NetworkSnapshotInfo, OutboundMode,
    PROTOCOL_VERSION, PeerIdentity, ProtocolError, RecoveryItem, RecoveryReport, Request,
    RequestHandler, Response, ServerConfig,
};
use tokio::sync::{Mutex, watch};

pub const HELPER_VERSION: &str = env!("CARGO_PKG_VERSION");

#[derive(Debug, Clone)]
pub struct HelperConfig {
    pub endpoint: Endpoint,
    pub frame: FrameConfig,
    pub io_timeout: Duration,
}

impl Default for HelperConfig {
    fn default() -> Self {
        Self {
            endpoint: Endpoint::default_local(),
            frame: FrameConfig::default(),
            io_timeout: DEFAULT_IO_TIMEOUT,
        }
    }
}

struct HelperState {
    core_state: CoreState,
    core_pid: Option<u32>,
    core_started_at_ms: Option<u64>,
    active_config_path: Option<String>,
    inbound_mode: InboundMode,
    outbound_mode: OutboundMode,
    network_snapshot: Option<NetworkSnapshotInfo>,
    snapshot_seq: u64,
    last_error: Option<String>,
}

impl Default for HelperState {
    fn default() -> Self {
        Self {
            core_state: CoreState::Stopped,
            core_pid: None,
            core_started_at_ms: None,
            active_config_path: None,
            inbound_mode: InboundMode::Off,
            outbound_mode: OutboundMode::Rule,
            network_snapshot: None,
            snapshot_seq: 0,
            last_error: None,
        }
    }
}

pub struct HelperRuntime {
    started_at: Instant,
    state: Mutex<HelperState>,
}

impl Default for HelperRuntime {
    fn default() -> Self {
        Self::new()
    }
}

impl HelperRuntime {
    #[must_use]
    pub fn new() -> Self {
        Self {
            started_at: Instant::now(),
            state: Mutex::new(HelperState::default()),
        }
    }

    async fn handle_request(
        &self,
        peer: &PeerIdentity,
        request: Request,
    ) -> Result<Response, ProtocolError> {
        match request {
            Request::Handshake {
                client_name,
                client_version,
            } => {
                tracing::info!(
                    event = "client_handshake",
                    client_name = %client_name,
                    client_version = %client_version,
                    peer_pid = ?peer.pid,
                    "completed ipc client handshake"
                );
                Ok(Response::HandshakeAck(HandshakeAck {
                    helper_version: HELPER_VERSION.to_string(),
                    protocol_version: PROTOCOL_VERSION,
                    platform: std::env::consts::OS.to_string(),
                    capabilities: vec![
                        "lifecycle".to_string(),
                        "mode_switch".to_string(),
                        "status".to_string(),
                        "network_recovery".to_string(),
                    ],
                }))
            }
            Request::Ping => Ok(Response::Pong {
                server_time_ms: unix_timestamp_ms(),
            }),
            Request::GetStatus => Ok(self.get_status().await),
            Request::StartCore {
                config_path,
                inbound_mode,
                outbound_mode,
                ..
            } => {
                self.start_core(config_path, inbound_mode, outbound_mode)
                    .await
            }
            Request::StopCore { .. } => self.stop_core().await,
            Request::RestartCore { config_path, .. } => self.restart_core(config_path).await,
            Request::ReloadConfig { config_path } => self.reload_config(config_path).await,
            Request::SetInboundMode { mode } => Ok(self.set_inbound_mode(mode).await),
            Request::SetOutboundMode { mode } => Ok(self.set_outbound_mode(mode).await),
            Request::CaptureNetworkSnapshot => Ok(self.capture_snapshot().await),
            Request::RecoverNetwork { force } => Ok(self.recover_network(force).await),
        }
    }

    async fn get_status(&self) -> Response {
        let state = self.state.lock().await;
        Response::Status(HelperStatus {
            helper_version: HELPER_VERSION.to_string(),
            helper_pid: std::process::id(),
            uptime_secs: self.started_at.elapsed().as_secs(),
            core_state: state.core_state,
            core_pid: state.core_pid,
            active_config_path: state.active_config_path.clone(),
            inbound_mode: state.inbound_mode.clone(),
            outbound_mode: state.outbound_mode,
            network_snapshot_present: state.network_snapshot.is_some(),
            last_error: state.last_error.clone(),
        })
    }

    async fn start_core(
        &self,
        config_path: String,
        inbound_mode: InboundMode,
        outbound_mode: OutboundMode,
    ) -> Result<Response, ProtocolError> {
        let mut state = self.state.lock().await;
        if matches!(state.core_state, CoreState::Running | CoreState::Starting) {
            return Err(ProtocolError::new(
                ErrorCode::InvalidState,
                "core is already running",
                false,
            ));
        }

        if inbound_mode != InboundMode::Off && state.network_snapshot.is_none() {
            let snapshot = next_snapshot(&mut state);
            state.network_snapshot = Some(snapshot);
        }

        let started_at_ms = unix_timestamp_ms();
        state.core_state = CoreState::Running;
        state.core_pid = None;
        state.core_started_at_ms = Some(started_at_ms);
        state.active_config_path = Some(config_path.clone());
        state.inbound_mode = inbound_mode;
        state.outbound_mode = outbound_mode;
        state.last_error = None;

        tracing::info!(
            event = "core_started",
            config_path = %config_path,
            mode = ?state.outbound_mode,
            "transitioned core runtime state to running"
        );

        Ok(Response::CoreLifecycle(CoreLifecycleAck {
            state: state.core_state,
            core_pid: state.core_pid,
            started_at_ms: state.core_started_at_ms,
        }))
    }

    async fn stop_core(&self) -> Result<Response, ProtocolError> {
        let mut state = self.state.lock().await;
        if state.core_state == CoreState::Stopped {
            return Err(ProtocolError::new(
                ErrorCode::InvalidState,
                "core is already stopped",
                false,
            ));
        }

        state.core_state = CoreState::Stopped;
        state.core_pid = None;
        state.core_started_at_ms = None;

        tracing::info!(
            event = "core_stopped",
            "transitioned core runtime state to stopped"
        );

        Ok(Response::CoreLifecycle(CoreLifecycleAck {
            state: state.core_state,
            core_pid: None,
            started_at_ms: None,
        }))
    }

    async fn restart_core(&self, config_path: String) -> Result<Response, ProtocolError> {
        let mut state = self.state.lock().await;
        if state.core_state == CoreState::Stopped {
            return Err(ProtocolError::new(
                ErrorCode::InvalidState,
                "cannot restart core while stopped; call start_core instead",
                false,
            ));
        }

        let started_at_ms = unix_timestamp_ms();
        state.core_state = CoreState::Running;
        state.core_pid = None;
        state.core_started_at_ms = Some(started_at_ms);
        state.active_config_path = Some(config_path.clone());
        state.last_error = None;

        tracing::info!(
            event = "core_restarted",
            config_path = %config_path,
            "restarted core runtime state"
        );

        Ok(Response::CoreLifecycle(CoreLifecycleAck {
            state: state.core_state,
            core_pid: state.core_pid,
            started_at_ms: state.core_started_at_ms,
        }))
    }

    async fn reload_config(&self, config_path: String) -> Result<Response, ProtocolError> {
        let mut state = self.state.lock().await;
        if state.core_state != CoreState::Running {
            return Err(ProtocolError::new(
                ErrorCode::InvalidState,
                "cannot reload config while core is not running",
                false,
            ));
        }

        state.active_config_path = Some(config_path.clone());
        tracing::info!(
            event = "core_config_reloaded",
            config_path = %config_path,
            "reloaded core configuration"
        );

        Ok(Response::CoreLifecycle(CoreLifecycleAck {
            state: state.core_state,
            core_pid: state.core_pid,
            started_at_ms: state.core_started_at_ms,
        }))
    }

    async fn set_inbound_mode(&self, mode: InboundMode) -> Response {
        let mut state = self.state.lock().await;
        if mode != InboundMode::Off && state.network_snapshot.is_none() {
            let snapshot = next_snapshot(&mut state);
            state.network_snapshot = Some(snapshot);
        }
        state.inbound_mode = mode;

        tracing::info!(
            event = "inbound_mode_updated",
            inbound = ?state.inbound_mode,
            "updated helper inbound takeover mode"
        );

        Response::ModeState(ModeState {
            inbound_mode: state.inbound_mode.clone(),
            outbound_mode: state.outbound_mode,
        })
    }

    async fn set_outbound_mode(&self, mode: OutboundMode) -> Response {
        let mut state = self.state.lock().await;
        state.outbound_mode = mode;

        tracing::info!(
            event = "outbound_mode_updated",
            mode = ?state.outbound_mode,
            "updated helper outbound routing mode"
        );

        Response::ModeState(ModeState {
            inbound_mode: state.inbound_mode.clone(),
            outbound_mode: state.outbound_mode,
        })
    }

    async fn capture_snapshot(&self) -> Response {
        let mut state = self.state.lock().await;
        let snapshot = next_snapshot(&mut state);
        state.network_snapshot = Some(snapshot.clone());

        tracing::info!(
            event = "network_snapshot_captured",
            snapshot_id = %snapshot.snapshot_id,
            "captured host network state snapshot"
        );
        Response::NetworkSnapshot(snapshot)
    }

    async fn recover_network(&self, force: bool) -> Response {
        let mut state = self.state.lock().await;
        let snapshot = state.network_snapshot.take();

        if snapshot.is_none() && !force {
            tracing::warn!(
                event = "network_recovery_skipped",
                "skipped network recovery because no snapshot was present and force=false"
            );
            return Response::Recovery(RecoveryReport {
                recovered: false,
                restored_items: Vec::new(),
                warnings: vec![
                    "no network snapshot captured; pass force=true to execute blind cleanup"
                        .to_string(),
                ],
            });
        }

        let mut restored_items = vec![
            RecoveryItem::SystemProxy,
            RecoveryItem::Dns,
            RecoveryItem::Routes,
        ];
        if force || matches!(state.inbound_mode, InboundMode::Tun { .. }) {
            restored_items.push(RecoveryItem::Firewall);
            restored_items.push(RecoveryItem::TunInterface);
        }
        state.inbound_mode = InboundMode::Off;

        tracing::info!(
            event = "network_recovered",
            force = force,
            restored_count = restored_items.len(),
            "restored host network settings"
        );

        Response::Recovery(RecoveryReport {
            recovered: true,
            restored_items,
            warnings: Vec::new(),
        })
    }
}

impl RequestHandler for HelperRuntime {
    fn handle<'a>(&'a self, peer: &'a PeerIdentity, request: Request) -> HandlerFuture<'a> {
        Box::pin(async move { self.handle_request(peer, request).await })
    }
}

pub fn bind_server(config: HelperConfig) -> Result<IpcServer, IpcError> {
    let server_config = ServerConfig::new(config.endpoint)
        .with_frame_config(config.frame)
        .with_io_timeout(config.io_timeout);
    IpcServer::bind(server_config)
}

pub async fn run_server(
    config: HelperConfig,
    runtime: Arc<HelperRuntime>,
    shutdown: watch::Receiver<bool>,
) -> Result<(), IpcError> {
    let server = bind_server(config)?;
    server.serve(runtime, shutdown).await
}

fn next_snapshot(state: &mut HelperState) -> NetworkSnapshotInfo {
    state.snapshot_seq = state.snapshot_seq.saturating_add(1);
    NetworkSnapshotInfo {
        snapshot_id: format!("snap-{}", state.snapshot_seq),
        captured_at_ms: unix_timestamp_ms(),
        has_system_proxy: true,
        has_dns: true,
        has_routes: true,
    }
}

fn unix_timestamp_ms() -> u64 {
    let dur = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    u64::try_from(dur.as_millis()).unwrap_or(u64::MAX)
}
