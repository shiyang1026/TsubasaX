use std::fs;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use tokio::sync::{Mutex, RwLock};
use tsubasax_ipc::{
    ControlApiCredentials, CoreLifecycleAck, CoreState, ErrorCode, HandlerFuture, HandshakeAck,
    HelperStatus, InboundMode, ModeState, OutboundMode, PROTOCOL_VERSION, PeerIdentity,
    ProtocolError, RecoveryItem, RecoveryReport, Request, RequestHandler, Response,
};
use tsubasax_logging::Secret;

use crate::config_render::{
    RenderParams, extract_preferred_mixed_listen, extract_preferred_mixed_port,
    render_runtime_config,
};
use crate::core_supervisor::{
    BackoffPolicy, CoreExitStatus, CoreLaunchSpec, CoreSupervisorBackend, ManagedCoreProcess,
    ProcessCoreBackend,
};
use crate::error::HelperError;
use crate::platform::{
    PlatformBackends, SystemProxySnapshot, TunNetworkSnapshot, TunPrepareSpec, UserContext,
};
use crate::port_allocator::{PortAllocator, SystemPortProbe};
use crate::security::{
    BinaryVerifier, DefaultBinaryVerifier, PathPolicy, generate_bearer_token, generate_snapshot_id,
    validate_core_binary,
};
use crate::service_host::HostEvent;
use crate::snapshot::{
    PersistedNetworkSnapshot, SNAPSHOT_SCHEMA_VERSION, SnapshotStore, ensure_private_dir,
};
use crate::ui_watchdog::{UiCrashPolicy, UiWatchdog};

pub const HELPER_VERSION: &str = match option_env!("TSUBASAX_HELPER_VERSION") {
    Some(ver) if !ver.is_empty() => ver,
    _ => env!("CARGO_PKG_VERSION"),
};
const DEFAULT_MIXED_PORT: u16 = 7890;
const DEFAULT_CONTROL_PORT: u16 = 9090;
const DEFAULT_READY_TIMEOUT: Duration = Duration::from_secs(10);
const DEFAULT_GRACEFUL_STOP_MS: u64 = 5_000;
const ACTIVE_CONFIG_FILE: &str = "active-core-config.json";
const CANDIDATE_CHECK_CONFIG_FILE: &str = "candidate-check-config.json";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RollbackScope {
    /// Normal stop or start/restart failure: roll back only subsystems captured/touched by the snapshot.
    SnapshotOnly,
    /// Crash-budget or dirty-snapshot self-heal: keep system proxy scoped to snapshot (never blind-clear
    /// user proxies on a pure-TUN snapshot), but pass `force = true` when rolling back a TUN snapshot.
    SnapshotForceTun,
    /// Explicit `recover_network(force: true)` or corrupted/missing snapshot: blind-clear all subsystems.
    BlindAll,
}

#[derive(Debug, Clone)]
pub struct RuntimeConfig {
    pub core_binary_path: PathBuf,
    pub state_dir: PathBuf,
    pub path_policy: PathPolicy,
    pub backoff: BackoffPolicy,
    pub ready_timeout: Duration,
    pub ui_crash_policy: UiCrashPolicy,
    pub default_mixed_port: u16,
    pub default_control_port: u16,
}

impl Default for RuntimeConfig {
    fn default() -> Self {
        let state_dir = default_state_dir();
        let core_binary_path = default_core_binary_path();
        Self {
            core_binary_path,
            state_dir,
            path_policy: PathPolicy::default(),
            backoff: BackoffPolicy::default(),
            ready_timeout: DEFAULT_READY_TIMEOUT,
            ui_crash_policy: UiCrashPolicy::default(),
            default_mixed_port: DEFAULT_MIXED_PORT,
            default_control_port: DEFAULT_CONTROL_PORT,
        }
    }
}

struct ActiveCorePaths {
    config: PathBuf,
    workdir: PathBuf,
    tempdir: PathBuf,
}

impl ActiveCorePaths {
    fn from_state(state: &InnerState) -> Option<Self> {
        Some(Self {
            config: state.active_config_path.clone()?,
            workdir: state.active_working_dir.clone()?,
            tempdir: state.active_temp_dir.clone()?,
        })
    }
}

struct ActiveCore {
    process: Box<dyn ManagedCoreProcess>,
    pid: Option<u32>,
    started_at: Instant,
    control_api_addr: SocketAddr,
    control_api_token: Secret<String>,
    resolved_mixed_addr: SocketAddr,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct ValidatedConfigFingerprint {
    canonical_binary_path: PathBuf,
    binary_len: u64,
    binary_mtime: Option<SystemTime>,
    rendered_config_sha256: [u8; 32],
    resolved_workdir: PathBuf,
}

fn build_validated_config_fingerprint(
    canonical_binary: &Path,
    rendered_config_sha256: [u8; 32],
    resolved_workdir: &Path,
) -> Option<ValidatedConfigFingerprint> {
    let meta = fs::metadata(canonical_binary).ok()?;
    Some(ValidatedConfigFingerprint {
        canonical_binary_path: canonical_binary.to_path_buf(),
        binary_len: meta.len(),
        binary_mtime: meta.modified().ok(),
        rendered_config_sha256,
        resolved_workdir: resolved_workdir.to_path_buf(),
    })
}

struct InnerState {
    core_state: CoreState,
    active_core: Option<ActiveCore>,
    active_config_path: Option<PathBuf>,
    active_working_dir: Option<PathBuf>,
    active_temp_dir: Option<PathBuf>,
    last_validated_config: Option<ValidatedConfigFingerprint>,
    inbound_mode: InboundMode,
    outbound_mode: OutboundMode,
    snapshot: Option<PersistedNetworkSnapshot>,
    target_user: UserContext,
    last_error: Option<String>,
    last_recovery_summary: Option<String>,
    suspended: bool,
    pending_resume_generation: Option<u64>,
    consecutive_crashes: u32,
    supervisor_generation: u64,
}

impl Default for InnerState {
    fn default() -> Self {
        Self {
            core_state: CoreState::Stopped,
            active_core: None,
            active_config_path: None,
            active_working_dir: None,
            active_temp_dir: None,
            last_validated_config: None,
            inbound_mode: InboundMode::Off,
            outbound_mode: OutboundMode::Rule,
            snapshot: None,
            target_user: UserContext::default(),
            last_error: None,
            last_recovery_summary: None,
            suspended: false,
            pending_resume_generation: None,
            consecutive_crashes: 0,
            supervisor_generation: 0,
        }
    }
}

#[derive(Clone)]
struct StatusView {
    core_state: CoreState,
    core_pid: Option<u32>,
    active_config_path: Option<String>,
    inbound_mode: InboundMode,
    outbound_mode: OutboundMode,
    network_snapshot_present: bool,
    last_error: Option<String>,
    resolved_mixed_addr: Option<String>,
    control_api_addr: Option<String>,
    control_api_token: Option<Secret<String>>,
    last_recovery_summary: Option<String>,
}

impl Default for StatusView {
    fn default() -> Self {
        Self {
            core_state: CoreState::Stopped,
            core_pid: None,
            active_config_path: None,
            inbound_mode: InboundMode::Off,
            outbound_mode: OutboundMode::Rule,
            network_snapshot_present: false,
            last_error: None,
            resolved_mixed_addr: None,
            control_api_addr: None,
            control_api_token: None,
            last_recovery_summary: None,
        }
    }
}

pub struct HelperRuntime {
    config: RuntimeConfig,
    started_at: Instant,
    backends: PlatformBackends,
    core_backend: Arc<dyn CoreSupervisorBackend>,
    port_allocator: Arc<PortAllocator>,
    snapshot_store: SnapshotStore,
    binary_verifier: Arc<dyn BinaryVerifier>,
    watchdog: Arc<UiWatchdog>,
    op_lock: Mutex<()>,
    state: Mutex<InnerState>,
    view: RwLock<StatusView>,
}

impl HelperRuntime {
    #[must_use]
    pub fn new(config: RuntimeConfig) -> Arc<Self> {
        Self::new_with_binary_verifier(config, Arc::new(DefaultBinaryVerifier))
    }

    #[must_use]
    pub fn new_with_binary_verifier(
        config: RuntimeConfig,
        binary_verifier: Arc<dyn BinaryVerifier>,
    ) -> Arc<Self> {
        let backends = PlatformBackends::native();
        let port_allocator = Arc::new(PortAllocator::new(
            Arc::clone(&backends.port_exclusions),
            Arc::new(SystemPortProbe),
        ));
        Self::with_components(
            config,
            backends,
            Arc::new(ProcessCoreBackend),
            port_allocator,
            binary_verifier,
        )
    }

    #[must_use]
    pub fn with_components(
        config: RuntimeConfig,
        backends: PlatformBackends,
        core_backend: Arc<dyn CoreSupervisorBackend>,
        port_allocator: Arc<PortAllocator>,
        binary_verifier: Arc<dyn BinaryVerifier>,
    ) -> Arc<Self> {
        let snapshot_path = config.state_dir.join("network-snapshot.json");
        let watchdog = Arc::new(UiWatchdog::new(
            config.ui_crash_policy,
            Arc::clone(&backends.process_inspector),
        ));
        Arc::new(Self {
            config,
            started_at: Instant::now(),
            backends,
            core_backend,
            port_allocator,
            snapshot_store: SnapshotStore::new(snapshot_path),
            binary_verifier,
            watchdog,
            op_lock: Mutex::new(()),
            state: Mutex::new(InnerState::default()),
            view: RwLock::new(StatusView::default()),
        })
    }

    pub async fn initialize(&self) -> Result<Option<RecoveryReport>, HelperError> {
        let _guard = self.op_lock.lock().await;
        ensure_private_dir(&self.config.state_dir)?;
        self.remove_runtime_config_files();

        match self.snapshot_store.load() {
            Ok(None) => Ok(None),
            Ok(Some(dirty_snapshot)) => {
                tracing::warn!(
                    event = "startup_dirty_snapshot_detected",
                    snapshot_id = %dirty_snapshot.snapshot_id,
                    core_pid = ?dirty_snapshot.core_pid,
                    "detected dirty network snapshot from previous run; initiating startup self-healing"
                );
                self.cleanup_orphaned_core_process(&dirty_snapshot);
                let report = self
                    .execute_rollback_locked(Some(dirty_snapshot), RollbackScope::SnapshotForceTun)
                    .await;
                let summary = format_recovery_summary("startup_self_heal", &report);
                {
                    let mut state = self.state.lock().await;
                    state.last_recovery_summary = Some(summary);
                    self.sync_view_from_state(&state).await;
                }
                Ok(Some(report))
            }
            Err(err) => {
                tracing::error!(
                    event = "startup_corrupted_snapshot",
                    err = %err,
                    "network snapshot file was corrupted; executing forced blind network cleanup"
                );
                let mut report = self
                    .execute_rollback_locked(None, RollbackScope::BlindAll)
                    .await;
                report.warnings.push(err.to_string());
                let _ = self.snapshot_store.remove();
                let summary = format_recovery_summary("startup_corrupt_recovery", &report);
                {
                    let mut state = self.state.lock().await;
                    state.last_recovery_summary = Some(summary);
                    self.sync_view_from_state(&state).await;
                }
                Ok(Some(report))
            }
        }
    }

    pub async fn shutdown(&self) {
        let _guard = self.op_lock.lock().await;
        self.watchdog.disarm().await;

        let had_core_or_snapshot = {
            let state = self.state.lock().await;
            state.active_core.is_some()
                || state.snapshot.is_some()
                || state.inbound_mode != InboundMode::Off
        };
        if !had_core_or_snapshot {
            self.remove_runtime_config_files();
            return;
        }

        tracing::info!(
            event = "helper_shutdown_cleanup",
            "stopping managed core and rolling back host network state before shutdown"
        );
        self.stop_active_core_locked(Duration::from_millis(DEFAULT_GRACEFUL_STOP_MS))
            .await;

        let snapshot = {
            let mut state = self.state.lock().await;
            state.core_state = CoreState::Stopped;
            state.snapshot.take()
        };
        let report = self
            .execute_rollback_locked(snapshot, RollbackScope::SnapshotOnly)
            .await;
        let summary = format_recovery_summary("graceful_shutdown", &report);
        let mut state = self.state.lock().await;
        state.inbound_mode = InboundMode::Off;
        state.last_recovery_summary = Some(summary);
        self.sync_view_from_state(&state).await;
    }

    pub async fn handle_host_event(self: &Arc<Self>, event: HostEvent) {
        match event {
            HostEvent::Stop | HostEvent::Preshutdown => {
                tracing::info!(
                    event = "host_stop_event",
                    host_event = ?event,
                    "received host stop/preshutdown notification"
                );
                self.shutdown().await;
            }
            HostEvent::PowerSuspend => {
                let _guard = self.op_lock.lock().await;
                let mut state = self.state.lock().await;
                state.suspended = true;
                tracing::info!(
                    event = "host_power_suspend",
                    "pausing core crash watchdog during system sleep"
                );
            }
            HostEvent::PowerResume => {
                let _guard = self.op_lock.lock().await;
                let pending_gen = {
                    let mut state = self.state.lock().await;
                    state.suspended = false;
                    let pending = state.pending_resume_generation.take();
                    tracing::info!(
                        event = "host_power_resume",
                        pending_recovery = pending.is_some(),
                        "resumed from system sleep"
                    );
                    pending
                };
                if let Some(expected_gen) = pending_gen {
                    self.recover_after_core_crash_budget_locked(
                        Some(expected_gen),
                        "core exited during system sleep",
                    )
                    .await;
                }
            }
            HostEvent::SessionChange => {
                tracing::info!(
                    event = "host_session_change",
                    "observed interactive user session change"
                );
            }
        }
    }

    async fn handle_request(
        self: &Arc<Self>,
        peer: &PeerIdentity,
        request: Request,
    ) -> Result<Response, ProtocolError> {
        match request {
            Request::Handshake {
                client_name,
                client_version,
            } => {
                self.watchdog
                    .register_handshake(peer.connection_id, peer.pid, &client_name)
                    .await;
                tracing::info!(
                    event = "client_handshake",
                    client_name = %client_name,
                    client_version = %client_version,
                    peer_pid = ?peer.pid,
                    connection_id = peer.connection_id,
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
                        "port_fallback".to_string(),
                        "control_api_credentials".to_string(),
                    ],
                }))
            }
            Request::Ping => Ok(Response::Pong {
                server_time_ms: unix_timestamp_ms(),
            }),
            Request::GetStatus => Ok(self.get_status().await),
            Request::GetControlApiCredentials => self.get_control_api_credentials().await,
            Request::StartCore {
                config_path,
                working_dir,
                temp_dir,
                inbound_mode,
                outbound_mode,
            } => self
                .start_core(
                    peer,
                    config_path,
                    working_dir,
                    temp_dir,
                    inbound_mode,
                    outbound_mode,
                )
                .await
                .map_err(|err| err.to_protocol_error()),
            Request::StopCore {
                graceful_timeout_ms,
            } => self
                .stop_core(graceful_timeout_ms)
                .await
                .map_err(|err| err.to_protocol_error()),
            Request::RestartCore {
                config_path,
                working_dir,
                temp_dir,
                graceful_timeout_ms,
            } => self
                .restart_core(
                    peer,
                    config_path,
                    working_dir,
                    temp_dir,
                    graceful_timeout_ms,
                )
                .await
                .map_err(|err| err.to_protocol_error()),
            Request::ReloadConfig { config_path } => self
                .reload_config(peer, config_path)
                .await
                .map_err(|err| err.to_protocol_error()),
            Request::SetInboundMode { mode } => self
                .set_inbound_mode(peer, mode)
                .await
                .map_err(|err| err.to_protocol_error()),
            Request::SetOutboundMode { mode } => self
                .set_outbound_mode(mode)
                .await
                .map_err(|err| err.to_protocol_error()),
            Request::CaptureNetworkSnapshot => self
                .capture_snapshot(peer)
                .await
                .map_err(|err| err.to_protocol_error()),
            Request::RecoverNetwork { force } => Ok(self.recover_network(peer, force).await),
        }
    }

    async fn get_status(&self) -> Response {
        let view = self.view.read().await.clone();
        Response::Status(HelperStatus {
            helper_version: HELPER_VERSION.to_string(),
            helper_pid: std::process::id(),
            uptime_secs: self.started_at.elapsed().as_secs(),
            core_state: view.core_state,
            core_pid: view.core_pid,
            active_config_path: view.active_config_path,
            inbound_mode: view.inbound_mode,
            outbound_mode: view.outbound_mode,
            network_snapshot_present: view.network_snapshot_present,
            last_error: view.last_error,
            resolved_mixed_addr: view.resolved_mixed_addr,
            control_api_addr: view.control_api_addr,
            last_recovery_summary: view.last_recovery_summary,
        })
    }

    async fn get_control_api_credentials(&self) -> Result<Response, ProtocolError> {
        let view = self.view.read().await;
        if view.core_state != CoreState::Running {
            return Err(ProtocolError::new(
                ErrorCode::InvalidState,
                "control api credentials are only available while core is running",
                false,
            ));
        }
        let (Some(addr), Some(token)) = (&view.control_api_addr, &view.control_api_token) else {
            return Err(ProtocolError::new(
                ErrorCode::NotFound,
                "control api credentials are not initialized",
                false,
            ));
        };
        Ok(Response::ControlApiCredentials(ControlApiCredentials {
            addr: addr.clone(),
            bearer_token: token.expose().clone(),
        }))
    }

    async fn start_core(
        self: &Arc<Self>,
        peer: &PeerIdentity,
        config_path: String,
        working_dir: Option<String>,
        temp_dir: Option<String>,
        inbound_mode: InboundMode,
        outbound_mode: OutboundMode,
    ) -> Result<Response, HelperError> {
        let _guard = self.op_lock.lock().await;
        {
            let state = self.state.lock().await;
            if matches!(
                state.core_state,
                CoreState::Running | CoreState::Starting | CoreState::Stopping
            ) {
                return Err(HelperError::InvalidState(
                    "core is already running or transitioning".to_string(),
                ));
            }
        }

        let canonical_binary =
            validate_core_binary(&self.config.core_binary_path, self.binary_verifier.as_ref())?;
        let user_ctx = user_context_from_peer(peer);
        let canonical_config = self
            .config
            .path_policy
            .validate_config_path_for_uid(&config_path, user_ctx.uid)?;
        let resolved_workdir = self.resolve_working_dir(working_dir.as_deref(), user_ctx.uid)?;
        let resolved_tempdir = self.resolve_temp_dir(temp_dir.as_deref(), user_ctx.uid)?;

        {
            let mut state = self.state.lock().await;
            state.core_state = CoreState::Starting;
            state.target_user = user_ctx.clone();
            state.last_error = None;
            state.pending_resume_generation = None;
            self.sync_view_from_state(&state).await;
        }

        match self
            .launch_and_takeover_locked(
                canonical_binary,
                canonical_config,
                resolved_workdir,
                resolved_tempdir,
                inbound_mode,
                outbound_mode,
                user_ctx,
            )
            .await
        {
            Ok(ack) => Ok(Response::CoreLifecycle(ack)),
            Err(err) => {
                self.fail_and_rollback_locked("core_start_failed", &err.to_string())
                    .await;
                Err(err)
            }
        }
    }

    async fn stop_core(&self, graceful_timeout_ms: u64) -> Result<Response, HelperError> {
        let _guard = self.op_lock.lock().await;
        {
            let state = self.state.lock().await;
            if state.core_state == CoreState::Stopped {
                return Err(HelperError::InvalidState(
                    "core is already stopped".to_string(),
                ));
            }
        }

        self.watchdog.disarm().await;
        {
            let mut state = self.state.lock().await;
            state.core_state = CoreState::Stopping;
            state.pending_resume_generation = None;
            self.sync_view_from_state(&state).await;
        }

        self.stop_active_core_locked(Duration::from_millis(graceful_timeout_ms))
            .await;

        let snapshot = { self.state.lock().await.snapshot.take() };
        if snapshot.is_some() {
            let report = self
                .execute_rollback_locked(snapshot, RollbackScope::SnapshotOnly)
                .await;
            let mut state = self.state.lock().await;
            state.last_recovery_summary = Some(format_recovery_summary("stop_core", &report));
        }

        let mut state = self.state.lock().await;
        state.core_state = CoreState::Stopped;
        state.inbound_mode = InboundMode::Off;
        state.consecutive_crashes = 0;
        self.sync_view_from_state(&state).await;

        tracing::info!(
            event = "core_stopped",
            "stopped tsubasax-core and restored host network state"
        );

        Ok(Response::CoreLifecycle(CoreLifecycleAck {
            state: CoreState::Stopped,
            core_pid: None,
            started_at_ms: None,
        }))
    }

    async fn restart_core(
        self: &Arc<Self>,
        peer: &PeerIdentity,
        config_path: String,
        working_dir: Option<String>,
        temp_dir: Option<String>,
        graceful_timeout_ms: u64,
    ) -> Result<Response, HelperError> {
        let _guard = self.op_lock.lock().await;
        let (inbound_mode, outbound_mode, prev_workdir, prev_tempdir) = {
            let state = self.state.lock().await;
            if state.core_state == CoreState::Stopped {
                return Err(HelperError::InvalidState(
                    "cannot restart core while stopped; call start_core instead".to_string(),
                ));
            }
            (
                state.inbound_mode.clone(),
                state.outbound_mode,
                state.active_working_dir.clone(),
                state.active_temp_dir.clone(),
            )
        };

        let canonical_binary =
            validate_core_binary(&self.config.core_binary_path, self.binary_verifier.as_ref())?;
        let user_ctx = user_context_from_peer(peer);
        let canonical_config = self
            .config
            .path_policy
            .validate_config_path_for_uid(&config_path, user_ctx.uid)?;
        let resolved_workdir = match working_dir.as_deref() {
            Some(dir) => self.resolve_working_dir(Some(dir), user_ctx.uid)?,
            None => match prev_workdir {
                Some(dir) => dir,
                None => self.resolve_working_dir(None, user_ctx.uid)?,
            },
        };
        let resolved_tempdir = match temp_dir.as_deref() {
            Some(dir) => self.resolve_temp_dir(Some(dir), user_ctx.uid)?,
            None => match prev_tempdir {
                Some(dir) => dir,
                None => self.resolve_temp_dir(None, user_ctx.uid)?,
            },
        };

        // Pre-validate candidate configuration into an isolated check file before stopping active core.
        self.precheck_candidate_config(
            &canonical_binary,
            &canonical_config,
            &resolved_workdir,
            &resolved_tempdir,
            &inbound_mode,
            outbound_mode,
        )
        .await?;

        self.stop_active_core_locked(Duration::from_millis(graceful_timeout_ms))
            .await;

        match self
            .launch_and_takeover_locked(
                canonical_binary,
                canonical_config,
                resolved_workdir,
                resolved_tempdir,
                inbound_mode,
                outbound_mode,
                user_ctx,
            )
            .await
        {
            Ok(ack) => {
                tracing::info!(
                    event = "core_restarted",
                    core_pid = ?ack.core_pid,
                    "restarted tsubasax-core cleanly"
                );
                Ok(Response::CoreLifecycle(ack))
            }
            Err(err) => {
                self.fail_and_rollback_locked("core_restart_failed", &err.to_string())
                    .await;
                Err(err)
            }
        }
    }

    async fn reload_config(
        self: &Arc<Self>,
        peer: &PeerIdentity,
        config_path: String,
    ) -> Result<Response, HelperError> {
        {
            let state = self.state.lock().await;
            if state.core_state != CoreState::Running {
                return Err(HelperError::InvalidState(
                    "cannot reload config while core is not running".to_string(),
                ));
            }
        }
        self.restart_core(peer, config_path, None, None, DEFAULT_GRACEFUL_STOP_MS)
            .await
    }

    async fn set_inbound_mode(
        self: &Arc<Self>,
        peer: &PeerIdentity,
        new_mode: InboundMode,
    ) -> Result<Response, HelperError> {
        let _guard = self.op_lock.lock().await;
        let user_ctx = user_context_from_peer(peer);

        let (core_running, old_mode, outbound_mode, active_paths, current_mixed) = {
            let mut state = self.state.lock().await;
            state.target_user = user_ctx.clone();
            (
                state.core_state == CoreState::Running,
                state.inbound_mode.clone(),
                state.outbound_mode,
                ActiveCorePaths::from_state(&state),
                state
                    .active_core
                    .as_ref()
                    .map(|core| core.resolved_mixed_addr),
            )
        };

        if !core_running {
            let mut state = self.state.lock().await;
            state.inbound_mode = new_mode;
            self.sync_view_from_state(&state).await;
            return Ok(Response::ModeState(ModeState {
                inbound_mode: state.inbound_mode.clone(),
                outbound_mode: state.outbound_mode,
            }));
        }

        if old_mode == new_mode {
            return Ok(Response::ModeState(ModeState {
                inbound_mode: old_mode,
                outbound_mode,
            }));
        }

        if new_mode != InboundMode::Off {
            self.ensure_snapshot_captured_locked(&user_ctx, &new_mode)
                .await?;
        }

        match (&old_mode, &new_mode) {
            (
                InboundMode::Off | InboundMode::SystemProxy { .. },
                InboundMode::SystemProxy { bypass_list, .. },
            ) => {
                self.enable_system_proxy_fast_locked(current_mixed, bypass_list, &user_ctx)
                    .await?;
            }
            (InboundMode::SystemProxy { .. }, InboundMode::Off) => {
                self.disable_system_proxy_fast_locked(&user_ctx).await?;
            }
            (_, InboundMode::Tun { .. }) => {
                let paths = active_paths.ok_or_else(|| {
                    HelperError::InvalidState(
                        "missing active core config paths for TUN mode switch".to_string(),
                    )
                })?;
                self.switch_into_tun_locked(paths, old_mode, new_mode, outbound_mode, user_ctx)
                    .await?;
            }
            (InboundMode::Tun { .. }, InboundMode::SystemProxy { .. } | InboundMode::Off) => {
                let paths = active_paths.ok_or_else(|| {
                    HelperError::InvalidState(
                        "missing active core config paths for TUN teardown".to_string(),
                    )
                })?;
                self.teardown_tun_mode_locked(paths, new_mode, outbound_mode, user_ctx)
                    .await?;
            }
            (InboundMode::Off, InboundMode::Off) => {}
        }

        let state = self.state.lock().await;
        tracing::info!(
            event = "inbound_mode_updated",
            inbound = ?state.inbound_mode,
            "updated helper inbound takeover mode"
        );
        Ok(Response::ModeState(ModeState {
            inbound_mode: state.inbound_mode.clone(),
            outbound_mode: state.outbound_mode,
        }))
    }

    async fn enable_system_proxy_fast_locked(
        &self,
        current_mixed: Option<SocketAddr>,
        bypass_list: &[String],
        user_ctx: &UserContext,
    ) -> Result<(), HelperError> {
        let listen = current_mixed.map_or_else(
            || format!("127.0.0.1:{}", self.config.default_mixed_port),
            |addr| addr.to_string(),
        );
        self.backends
            .system_proxy
            .apply(&listen, bypass_list, user_ctx)?;
        let mut state = self.state.lock().await;
        state.inbound_mode = InboundMode::SystemProxy {
            listen_addr: listen,
            bypass_list: bypass_list.to_vec(),
        };
        self.persist_snapshot_mode_locked(&mut state)?;
        self.sync_view_from_state(&state).await;
        Ok(())
    }

    async fn disable_system_proxy_fast_locked(
        &self,
        user_ctx: &UserContext,
    ) -> Result<(), HelperError> {
        // Restore host proxy BEFORE removing the in-memory and on-disk snapshot so failures keep retry state.
        let snapshot = { self.state.lock().await.snapshot.clone() };
        if let Some(snap) = snapshot {
            self.backends.system_proxy.restore(&snap.system_proxy)?;
            let _ = self.snapshot_store.remove();
            let mut state = self.state.lock().await;
            state.snapshot = None;
            state.inbound_mode = InboundMode::Off;
            self.sync_view_from_state(&state).await;
        } else {
            self.backends.system_proxy.clear_blind(user_ctx)?;
            let mut state = self.state.lock().await;
            state.inbound_mode = InboundMode::Off;
            self.sync_view_from_state(&state).await;
        }
        Ok(())
    }

    async fn switch_into_tun_locked(
        self: &Arc<Self>,
        paths: ActiveCorePaths,
        old_mode: InboundMode,
        new_mode: InboundMode,
        outbound_mode: OutboundMode,
        user_ctx: UserContext,
    ) -> Result<(), HelperError> {
        let canonical_binary =
            validate_core_binary(&self.config.core_binary_path, self.binary_verifier.as_ref())?;
        self.precheck_candidate_config(
            &canonical_binary,
            &paths.config,
            &paths.workdir,
            &paths.tempdir,
            &new_mode,
            outbound_mode,
        )
        .await?;

        let was_system_proxy = matches!(old_mode, InboundMode::SystemProxy { .. });
        self.stop_active_core_locked(Duration::from_millis(DEFAULT_GRACEFUL_STOP_MS))
            .await;

        match self
            .launch_and_takeover_locked(
                canonical_binary.clone(),
                paths.config.clone(),
                paths.workdir.clone(),
                paths.tempdir.clone(),
                new_mode,
                outbound_mode,
                user_ctx.clone(),
            )
            .await
        {
            Ok(_) => {
                // Clear OS system proxy only AFTER TUN + tsubasax-core are confirmed ready.
                if was_system_proxy {
                    let snap = { self.state.lock().await.snapshot.clone() };
                    if let Some(snap) = snap {
                        let _ = self.backends.system_proxy.restore(&snap.system_proxy);
                    } else {
                        let _ = self.backends.system_proxy.clear_blind(&user_ctx);
                    }
                }
                Ok(())
            }
            Err(err) => {
                tracing::error!(
                    event = "tun_switch_failed_rolling_back",
                    err = %err,
                    "failed to switch into TUN mode; restoring previous inbound mode"
                );
                let _ = self.backends.tun_network.rollback(None, true);
                if let Err(rollback_err) = self
                    .launch_and_takeover_locked(
                        canonical_binary,
                        paths.config,
                        paths.workdir,
                        paths.tempdir,
                        old_mode,
                        outbound_mode,
                        user_ctx,
                    )
                    .await
                {
                    self.fail_and_rollback_locked(
                        "tun_switch_rollback_failed",
                        &format!("{err}; fallback restore also failed: {rollback_err}"),
                    )
                    .await;
                }
                Err(err)
            }
        }
    }

    async fn teardown_tun_mode_locked(
        self: &Arc<Self>,
        paths: ActiveCorePaths,
        new_mode: InboundMode,
        outbound_mode: OutboundMode,
        user_ctx: UserContext,
    ) -> Result<(), HelperError> {
        let canonical_binary =
            validate_core_binary(&self.config.core_binary_path, self.binary_verifier.as_ref())?;
        self.stop_active_core_locked(Duration::from_millis(DEFAULT_GRACEFUL_STOP_MS))
            .await;

        let tun_snap = {
            self.state
                .lock()
                .await
                .snapshot
                .as_ref()
                .map(|s| s.tun_network.clone())
        };
        let _ = self.backends.tun_network.rollback(tun_snap.as_ref(), false);

        if let Err(err) = self
            .launch_and_takeover_locked(
                canonical_binary,
                paths.config,
                paths.workdir,
                paths.tempdir,
                new_mode.clone(),
                outbound_mode,
                user_ctx,
            )
            .await
        {
            self.fail_and_rollback_locked("tun_teardown_relaunch_failed", &err.to_string())
                .await;
            return Err(err);
        }

        if new_mode == InboundMode::Off {
            let mut state = self.state.lock().await;
            state.snapshot = None;
            let _ = self.snapshot_store.remove();
            self.sync_view_from_state(&state).await;
        }
        Ok(())
    }

    async fn set_outbound_mode(&self, mode: OutboundMode) -> Result<Response, HelperError> {
        let _guard = self.op_lock.lock().await;
        let live_target = {
            let state = self.state.lock().await;
            if state.core_state == CoreState::Running {
                state
                    .active_core
                    .as_ref()
                    .map(|core| (core.control_api_addr, core.control_api_token.clone()))
            } else {
                None
            }
        };

        if let Some((addr, token)) = live_target {
            self.core_backend
                .set_outbound_mode(addr, &token, mode)
                .await?;
        }

        let mut state = self.state.lock().await;
        state.outbound_mode = mode;
        self.sync_view_from_state(&state).await;

        tracing::info!(
            event = "outbound_mode_updated",
            mode = ?state.outbound_mode,
            "updated helper outbound routing mode"
        );
        Ok(Response::ModeState(ModeState {
            inbound_mode: state.inbound_mode.clone(),
            outbound_mode: state.outbound_mode,
        }))
    }

    async fn capture_snapshot(&self, peer: &PeerIdentity) -> Result<Response, HelperError> {
        let _guard = self.op_lock.lock().await;
        let user_ctx = user_context_from_peer(peer);
        let inbound_mode = { self.state.lock().await.inbound_mode.clone() };
        let snapshot = self
            .capture_and_persist_snapshot_locked(&user_ctx, &inbound_mode)
            .await?;
        let info = snapshot.to_info();
        tracing::info!(
            event = "network_snapshot_captured",
            snapshot_id = %info.snapshot_id,
            "captured and persisted host network state snapshot"
        );
        Ok(Response::NetworkSnapshot(info))
    }

    async fn recover_network(&self, peer: &PeerIdentity, force: bool) -> Response {
        let _guard = self.op_lock.lock().await;
        let user_ctx = user_context_from_peer(peer);
        {
            let mut state = self.state.lock().await;
            state.target_user = user_ctx;
        }

        let snapshot = {
            let mut state = self.state.lock().await;
            match state.snapshot.take() {
                Some(snap) => Some(snap),
                None => self.snapshot_store.load().ok().flatten(),
            }
        };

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

        let scope = if force {
            RollbackScope::BlindAll
        } else {
            RollbackScope::SnapshotOnly
        };
        let report = self.execute_rollback_locked(snapshot, scope).await;
        let mut state = self.state.lock().await;
        if report.recovered {
            state.inbound_mode = InboundMode::Off;
            if state.core_state == CoreState::Failed {
                state.core_state = CoreState::Stopped;
            }
        }
        state.last_recovery_summary = Some(format_recovery_summary("manual_recovery", &report));
        self.sync_view_from_state(&state).await;
        Response::Recovery(report)
    }

    async fn precheck_candidate_config(
        &self,
        canonical_binary: &Path,
        canonical_config: &Path,
        working_dir: &Path,
        temp_dir: &Path,
        inbound_mode: &InboundMode,
        outbound_mode: OutboundMode,
    ) -> Result<(), HelperError> {
        let runtime_dir = self.config.state_dir.join("runtime");
        ensure_private_dir(&runtime_dir)?;
        let candidate_path = runtime_dir.join(CANDIDATE_CHECK_CONFIG_FILE);
        let loopback = IpAddr::V4(Ipv4Addr::LOCALHOST);
        let check_token = Secret::new(generate_bearer_token()?);
        let normalized_tun_name = match inbound_mode {
            InboundMode::Tun { interface_name, .. } => Some(
                self.backends
                    .tun_network
                    .normalize_interface_name(interface_name),
            ),
            _ => None,
        };
        let rendered = render_runtime_config(&RenderParams {
            base_config_path: canonical_config.to_path_buf(),
            output_path: candidate_path.clone(),
            max_config_bytes: self.config.path_policy.max_config_bytes,
            inbound_mode: inbound_mode.clone(),
            normalized_tun_name,
            outbound_mode,
            resolved_mixed_addr: SocketAddr::new(loopback, self.config.default_mixed_port),
            control_api_addr: SocketAddr::new(loopback, self.config.default_control_port),
            control_api_token: check_token.clone(),
        })?;
        let rendered_sha256 = rendered.config_sha256;
        let spec = CoreLaunchSpec {
            binary_path: canonical_binary.to_path_buf(),
            config_path: rendered.rendered_path,
            working_dir: working_dir.to_path_buf(),
            temp_dir: temp_dir.to_path_buf(),
            control_api_addr: rendered.control_api_addr,
            control_api_token: check_token,
        };
        let check_res = self.core_backend.check_config(&spec).await;
        let _ = fs::remove_file(&candidate_path);
        if check_res.is_ok() {
            let fingerprint =
                build_validated_config_fingerprint(canonical_binary, rendered_sha256, working_dir);
            self.state.lock().await.last_validated_config = fingerprint;
        }
        check_res
    }

    #[allow(clippy::too_many_arguments, clippy::too_many_lines)]
    async fn launch_and_takeover_locked(
        self: &Arc<Self>,
        canonical_binary: PathBuf,
        canonical_config: PathBuf,
        working_dir: PathBuf,
        temp_dir: PathBuf,
        inbound_mode: InboundMode,
        outbound_mode: OutboundMode,
        user_ctx: UserContext,
    ) -> Result<CoreLifecycleAck, HelperError> {
        if inbound_mode != InboundMode::Off {
            self.ensure_snapshot_captured_locked(&user_ctx, &inbound_mode)
                .await?;
        }

        let (resolved_mixed_addr, effective_inbound, spec, rendered_sha256) = self
            .prepare_core_spec(
                &canonical_binary,
                &canonical_config,
                &working_dir,
                &temp_dir,
                &inbound_mode,
                outbound_mode,
            )?;

        let fingerprint =
            build_validated_config_fingerprint(&canonical_binary, rendered_sha256, &working_dir);
        let skip_check = {
            let state = self.state.lock().await;
            fingerprint.is_some() && state.last_validated_config == fingerprint
        };
        if skip_check {
            tracing::debug!(
                event = "core_check_config_skipped_cached",
                binary = %canonical_binary.display(),
                workdir = %working_dir.display(),
                "skipped redundant tsubasax-core check using cached validation fingerprint"
            );
        } else {
            self.core_backend.check_config(&spec).await?;
            self.state.lock().await.last_validated_config = fingerprint;
        }

        if let InboundMode::Tun {
            interface_name,
            mtu,
            strict_route,
            ipv6,
        } = &effective_inbound
        {
            let tun_spec = TunPrepareSpec {
                core_binary: canonical_binary.clone(),
                interface_name: interface_name.clone(),
                mtu: *mtu,
                strict_route: *strict_route,
                ipv6: *ipv6,
            };
            let rules = self.backends.tun_network.prepare(&tun_spec)?;
            let mut state = self.state.lock().await;
            if let Some(snap) = state.snapshot.as_mut() {
                snap.tun_network.tun_interface_name = Some(interface_name.clone());
                if !rules.is_empty() {
                    snap.tun_network.firewall_rule_names = rules;
                }
                self.snapshot_store.save_atomic(snap)?;
            }
        }

        let spawned = self.core_backend.spawn(&spec).await?;
        let core_pid = spawned.process.pid();

        if let Err(err) = self
            .core_backend
            .wait_ready(
                spec.control_api_addr,
                &spec.control_api_token,
                self.config.ready_timeout,
            )
            .await
        {
            let _ = spawned
                .process
                .stop(Duration::from_millis(DEFAULT_GRACEFUL_STOP_MS))
                .await;
            return Err(err);
        }

        if let InboundMode::SystemProxy {
            listen_addr,
            bypass_list,
        } = &effective_inbound
        {
            if let Err(err) = self
                .backends
                .system_proxy
                .apply(listen_addr, bypass_list, &user_ctx)
            {
                let _ = spawned
                    .process
                    .stop(Duration::from_millis(DEFAULT_GRACEFUL_STOP_MS))
                    .await;
                return Err(err);
            }
        }

        let started_at = Instant::now();
        let started_at_ms = unix_timestamp_ms();
        let binary_name = canonical_binary
            .file_name()
            .and_then(|name| name.to_str())
            .map(ToString::to_string);

        let generation = {
            let mut state = self.state.lock().await;
            state.supervisor_generation = state.supervisor_generation.saturating_add(1);
            let generation = state.supervisor_generation;
            state.core_state = CoreState::Running;
            state.active_core = Some(ActiveCore {
                process: spawned.process,
                pid: core_pid,
                started_at,
                control_api_addr: spec.control_api_addr,
                control_api_token: spec.control_api_token,
                resolved_mixed_addr,
            });
            state.active_config_path = Some(canonical_config);
            state.active_working_dir = Some(working_dir);
            state.active_temp_dir = Some(temp_dir);
            state.inbound_mode = effective_inbound.clone();
            state.outbound_mode = outbound_mode;
            state.last_error = None;
            if let Some(snap) = state.snapshot.as_mut() {
                snap.core_pid = core_pid;
                snap.core_binary_name = binary_name;
                snap.active_inbound_mode = effective_inbound;
                self.snapshot_store.save_atomic(snap)?;
            }
            self.sync_view_from_state(&state).await;
            generation
        };

        self.spawn_crash_watcher(generation, spawned.exit_rx);

        tracing::info!(
            event = "core_started",
            core_pid = ?core_pid,
            mixed_addr = %resolved_mixed_addr,
            "tsubasax-core started and verified ready"
        );

        Ok(CoreLifecycleAck {
            state: CoreState::Running,
            core_pid,
            started_at_ms: Some(started_at_ms),
        })
    }

    fn prepare_core_spec(
        &self,
        canonical_binary: &Path,
        canonical_config: &Path,
        working_dir: &Path,
        temp_dir: &Path,
        inbound_mode: &InboundMode,
        outbound_mode: OutboundMode,
    ) -> Result<(SocketAddr, InboundMode, CoreLaunchSpec, [u8; 32]), HelperError> {
        let preferred_mixed = extract_preferred_mixed_port(canonical_config)
            .or_else(|| match inbound_mode {
                InboundMode::SystemProxy { listen_addr, .. } => listen_addr
                    .parse::<SocketAddr>()
                    .map(|addr| addr.port())
                    .ok(),
                _ => None,
            })
            .unwrap_or(self.config.default_mixed_port);
        let loopback = IpAddr::V4(Ipv4Addr::LOCALHOST);
        let mixed_bind_ip = extract_preferred_mixed_listen(canonical_config).unwrap_or(loopback);
        let mixed_alloc =
            self.port_allocator
                .allocate_mixed_port(mixed_bind_ip, preferred_mixed, &[])?;
        let loopback_mixed_addr = SocketAddr::new(loopback, mixed_alloc.resolved.port());
        let ctrl_alloc = self.port_allocator.allocate_control_port(
            loopback,
            self.config.default_control_port,
            &[loopback_mixed_addr.port()],
        )?;
        let token = Secret::new(generate_bearer_token()?);

        let effective_inbound = match inbound_mode {
            InboundMode::Off => InboundMode::Off,
            InboundMode::SystemProxy { bypass_list, .. } => InboundMode::SystemProxy {
                listen_addr: loopback_mixed_addr.to_string(),
                bypass_list: bypass_list.clone(),
            },
            InboundMode::Tun {
                interface_name,
                mtu,
                strict_route,
                ipv6,
            } => InboundMode::Tun {
                interface_name: interface_name.clone(),
                mtu: *mtu,
                strict_route: *strict_route,
                ipv6: *ipv6,
            },
        };

        let normalized_tun_name = match &effective_inbound {
            InboundMode::Tun { interface_name, .. } => Some(
                self.backends
                    .tun_network
                    .normalize_interface_name(interface_name),
            ),
            _ => None,
        };

        let runtime_dir = self.config.state_dir.join("runtime");
        ensure_private_dir(&runtime_dir)?;
        let rendered = render_runtime_config(&RenderParams {
            base_config_path: canonical_config.to_path_buf(),
            output_path: runtime_dir.join(ACTIVE_CONFIG_FILE),
            max_config_bytes: self.config.path_policy.max_config_bytes,
            inbound_mode: effective_inbound.clone(),
            normalized_tun_name,
            outbound_mode,
            resolved_mixed_addr: loopback_mixed_addr,
            control_api_addr: ctrl_alloc.resolved,
            control_api_token: token.clone(),
        })?;

        let spec = CoreLaunchSpec {
            binary_path: canonical_binary.to_path_buf(),
            config_path: rendered.rendered_path,
            working_dir: working_dir.to_path_buf(),
            temp_dir: temp_dir.to_path_buf(),
            control_api_addr: rendered.control_api_addr,
            control_api_token: token,
        };

        Ok((
            rendered.resolved_mixed_addr,
            effective_inbound,
            spec,
            rendered.config_sha256,
        ))
    }

    fn spawn_crash_watcher(
        self: &Arc<Self>,
        generation: u64,
        exit_rx: tokio::sync::oneshot::Receiver<CoreExitStatus>,
    ) {
        let runtime = Arc::clone(self);
        tokio::spawn(async move {
            let Ok(exit_status) = exit_rx.await else {
                return;
            };
            runtime
                .handle_unexpected_core_exit(generation, exit_status)
                .await;
        });
    }

    async fn handle_unexpected_core_exit(
        self: &Arc<Self>,
        generation: u64,
        exit_status: CoreExitStatus,
    ) {
        let backoff_delay = {
            let _guard = self.op_lock.lock().await;
            let mut state = self.state.lock().await;
            if state.supervisor_generation != generation || state.core_state != CoreState::Running {
                return;
            }

            if let Some(active) = state.active_core.take() {
                if active.started_at.elapsed() >= self.config.backoff.stability_window {
                    state.consecutive_crashes = 0;
                }
            }

            if state.suspended {
                state.pending_resume_generation = Some(generation);
                self.sync_view_from_state(&state).await;
                tracing::warn!(
                    event = "core_exited_during_sleep",
                    detail = %exit_status.detail,
                    "deferred core recovery until system resumes from sleep"
                );
                return;
            }

            state.consecutive_crashes = state.consecutive_crashes.saturating_add(1);
            let attempt = state.consecutive_crashes;
            tracing::warn!(
                event = "core_crashed_unexpectedly",
                attempt = attempt,
                max_attempts = self.config.backoff.max_consecutive_crashes,
                exit_code = ?exit_status.code,
                detail = %exit_status.detail,
                "managed tsubasax-core process exited unexpectedly"
            );

            if attempt > self.config.backoff.max_consecutive_crashes {
                drop(state);
                self.recover_after_core_crash_budget_locked(
                    Some(generation),
                    &format!("tsubasax-core crashed repeatedly ({})", exit_status.detail),
                )
                .await;
                return;
            }
            self.config.backoff.delay_for_attempt(attempt)
        };

        tokio::time::sleep(backoff_delay).await;

        let _guard = self.op_lock.lock().await;
        let restart_inputs = {
            let mut state = self.state.lock().await;
            if state.supervisor_generation != generation || state.core_state != CoreState::Running {
                return;
            }
            if state.suspended {
                state.pending_resume_generation = Some(generation);
                self.sync_view_from_state(&state).await;
                tracing::warn!(
                    event = "core_backoff_deferred_for_sleep",
                    "system entered sleep during crash backoff; deferring recovery to resume"
                );
                return;
            }
            match (
                state.active_config_path.clone(),
                state.active_working_dir.clone(),
                state.active_temp_dir.clone(),
            ) {
                (Some(cfg), Some(wd), Some(td)) => Some((
                    cfg,
                    wd,
                    td,
                    state.inbound_mode.clone(),
                    state.outbound_mode,
                    state.target_user.clone(),
                )),
                _ => None,
            }
        };

        let Some((cfg, wd, td, inbound, outbound, user)) = restart_inputs else {
            return;
        };
        let restart_res = match validate_core_binary(
            &self.config.core_binary_path,
            self.binary_verifier.as_ref(),
        ) {
            Ok(bin) => self
                .launch_and_takeover_locked(bin, cfg, wd, td, inbound, outbound, user)
                .await
                .map(|_| ()),
            Err(err) => Err(err),
        };
        if let Err(err) = restart_res {
            self.recover_after_core_crash_budget_locked(
                Some(generation),
                &format!("automatic restart after core crash failed: {err}"),
            )
            .await;
        }
    }

    async fn recover_after_core_crash_budget_locked(
        &self,
        expected_generation: Option<u64>,
        reason: &str,
    ) {
        if let Some(expected) = expected_generation {
            let current = self.state.lock().await.supervisor_generation;
            if current != expected {
                return;
            }
        }
        tracing::error!(
            event = "core_crash_rollback_triggered",
            reason = %reason,
            "exhausted restart budget; rolling back host network state to prevent blackhole"
        );
        self.stop_active_core_locked(Duration::from_millis(DEFAULT_GRACEFUL_STOP_MS))
            .await;
        let snap = { self.state.lock().await.snapshot.take() };
        let scope = if snap.is_some() {
            RollbackScope::SnapshotForceTun
        } else {
            RollbackScope::BlindAll
        };
        let report = self.execute_rollback_locked(snap, scope).await;

        let mut state = self.state.lock().await;
        state.core_state = CoreState::Failed;
        state.inbound_mode = InboundMode::Off;
        state.last_error = Some(reason.to_string());
        state.last_recovery_summary = Some(format_recovery_summary("core_crash_rollback", &report));
        self.sync_view_from_state(&state).await;
    }

    async fn fail_and_rollback_locked(&self, event_name: &str, reason: &str) {
        tracing::error!(
            event = event_name,
            reason = %reason,
            "core lifecycle transition failed; rolling back state and host network changes"
        );
        self.stop_active_core_locked(Duration::from_millis(DEFAULT_GRACEFUL_STOP_MS))
            .await;
        let snap = { self.state.lock().await.snapshot.take() };
        let summary = if snap.is_some() {
            let report = self
                .execute_rollback_locked(snap, RollbackScope::SnapshotOnly)
                .await;
            Some(format_recovery_summary(event_name, &report))
        } else {
            None
        };
        let mut state = self.state.lock().await;
        state.core_state = CoreState::Failed;
        state.inbound_mode = InboundMode::Off;
        state.last_error = Some(reason.to_string());
        if summary.is_some() {
            state.last_recovery_summary = summary;
        }
        self.sync_view_from_state(&state).await;
    }

    async fn handle_ui_crash(&self, crashed_pid: u32) {
        let _guard = self.op_lock.lock().await;
        let should_rollback = {
            let state = self.state.lock().await;
            state.active_core.is_some()
                || state.snapshot.is_some()
                || state.inbound_mode != InboundMode::Off
        };
        if !should_rollback {
            return;
        }

        self.stop_active_core_locked(Duration::from_millis(DEFAULT_GRACEFUL_STOP_MS))
            .await;
        let snap = { self.state.lock().await.snapshot.take() };
        let report = self
            .execute_rollback_locked(snap, RollbackScope::SnapshotOnly)
            .await;

        let mut state = self.state.lock().await;
        state.core_state = CoreState::Stopped;
        state.inbound_mode = InboundMode::Off;
        state.last_recovery_summary = Some(format_recovery_summary(
            &format!("ui_crash_pid_{crashed_pid}"),
            &report,
        ));
        self.sync_view_from_state(&state).await;
    }

    async fn stop_active_core_locked(&self, graceful_timeout: Duration) {
        let active = {
            let mut state = self.state.lock().await;
            state.supervisor_generation = state.supervisor_generation.saturating_add(1);
            state.active_core.take()
        };
        if let Some(core) = active {
            if let Err(err) = core.process.stop(graceful_timeout).await {
                tracing::warn!(
                    event = "core_stop_warning",
                    core_pid = ?core.pid,
                    err = %err,
                    "stopping active tsubasax-core reported an error"
                );
            }
        }
        self.remove_runtime_config_files();
    }

    fn remove_runtime_config_files(&self) {
        let runtime_dir = self.config.state_dir.join("runtime");
        let _ = fs::remove_file(runtime_dir.join(ACTIVE_CONFIG_FILE));
        let _ = fs::remove_file(runtime_dir.join(CANDIDATE_CHECK_CONFIG_FILE));
    }

    async fn ensure_snapshot_captured_locked(
        &self,
        user: &UserContext,
        inbound_mode: &InboundMode,
    ) -> Result<(), HelperError> {
        let needs_system_proxy = matches!(inbound_mode, InboundMode::SystemProxy { .. });
        let needs_tun = matches!(inbound_mode, InboundMode::Tun { .. });

        let existing = { self.state.lock().await.snapshot.clone() };
        let Some(mut snap) = existing else {
            let _ = self
                .capture_snapshot_for_scope_locked(
                    user,
                    inbound_mode,
                    needs_system_proxy,
                    needs_tun,
                )
                .await?;
            return Ok(());
        };

        let mut updated = false;
        if needs_system_proxy && !snap.system_proxy.captured {
            snap.system_proxy = self.backends.system_proxy.capture(user)?;
            updated = true;
        }
        if needs_tun && !snap.tun_network.has_dns && !snap.tun_network.has_routes {
            snap.tun_network = self.backends.tun_network.capture()?;
            updated = true;
        }
        if updated {
            self.snapshot_store.save_atomic(&snap)?;
            let mut state = self.state.lock().await;
            state.snapshot = Some(snap);
            self.sync_view_from_state(&state).await;
        }
        Ok(())
    }

    async fn capture_and_persist_snapshot_locked(
        &self,
        user: &UserContext,
        inbound_mode: &InboundMode,
    ) -> Result<PersistedNetworkSnapshot, HelperError> {
        self.capture_snapshot_for_scope_locked(user, inbound_mode, true, true)
            .await
    }

    async fn capture_snapshot_for_scope_locked(
        &self,
        user: &UserContext,
        inbound_mode: &InboundMode,
        capture_system_proxy: bool,
        capture_tun_network: bool,
    ) -> Result<PersistedNetworkSnapshot, HelperError> {
        let system_proxy = if capture_system_proxy {
            self.backends.system_proxy.capture(user)?
        } else {
            SystemProxySnapshot::default()
        };
        let tun_network = if capture_tun_network {
            self.backends.tun_network.capture()?
        } else {
            TunNetworkSnapshot::default()
        };
        let snapshot_id = generate_snapshot_id()?;
        let (core_pid, core_binary_name) = {
            let state = self.state.lock().await;
            (
                state.active_core.as_ref().and_then(|c| c.pid),
                self.config
                    .core_binary_path
                    .file_name()
                    .and_then(|n| n.to_str())
                    .map(ToString::to_string),
            )
        };
        let snapshot = PersistedNetworkSnapshot {
            schema_version: SNAPSHOT_SCHEMA_VERSION,
            snapshot_id,
            captured_at_ms: unix_timestamp_ms(),
            helper_pid: std::process::id(),
            core_pid,
            core_binary_name,
            target_user_sid: user.user_sid.clone(),
            active_inbound_mode: inbound_mode.clone(),
            system_proxy,
            tun_network,
        };
        self.snapshot_store.save_atomic(&snapshot)?;

        let mut state = self.state.lock().await;
        state.snapshot = Some(snapshot.clone());
        self.sync_view_from_state(&state).await;
        Ok(snapshot)
    }

    fn persist_snapshot_mode_locked(&self, state: &mut InnerState) -> Result<(), HelperError> {
        if let Some(snap) = state.snapshot.as_mut() {
            snap.active_inbound_mode = state.inbound_mode.clone();
            self.snapshot_store.save_atomic(snap)?;
        }
        Ok(())
    }

    fn rollback_system_proxy_for_scope(
        &self,
        snapshot: Option<&PersistedNetworkSnapshot>,
        blind_all: bool,
        target_user: &UserContext,
        restored_items: &mut Vec<RecoveryItem>,
        warnings: &mut Vec<String>,
    ) -> bool {
        let mut had_failure = false;
        if let Some(snap) = snapshot.filter(|s| s.system_proxy.captured) {
            match self.backends.system_proxy.restore(&snap.system_proxy) {
                Ok(()) => restored_items.push(RecoveryItem::SystemProxy),
                Err(err) => {
                    had_failure = true;
                    warnings.push(format!("system proxy restore failed: {err}"));
                }
            }
        } else if blind_all {
            match self.backends.system_proxy.clear_blind(target_user) {
                Ok(()) => restored_items.push(RecoveryItem::SystemProxy),
                Err(err) => {
                    had_failure = true;
                    warnings.push(format!("blind system proxy clear failed: {err}"));
                }
            }
        }
        had_failure
    }

    async fn execute_rollback_locked(
        &self,
        snapshot: Option<PersistedNetworkSnapshot>,
        scope: RollbackScope,
    ) -> RecoveryReport {
        let mut restored_items = Vec::new();
        let mut warnings = Vec::new();
        let blind_all = scope == RollbackScope::BlindAll;

        let target_user = { self.state.lock().await.target_user.clone() };
        let mut had_failure = self.rollback_system_proxy_for_scope(
            snapshot.as_ref(),
            blind_all,
            &target_user,
            &mut restored_items,
            &mut warnings,
        );

        let snapshot_touched_tun = snapshot.as_ref().is_some_and(|s| {
            s.tun_network.has_dns
                || s.tun_network.has_routes
                || s.tun_network.tun_interface_name.is_some()
                || !s.tun_network.firewall_rule_names.is_empty()
                || matches!(s.active_inbound_mode, InboundMode::Tun { .. })
        });
        let should_rollback_tun = blind_all || snapshot_touched_tun;
        if should_rollback_tun {
            // Pass `None` when a proxy-only snapshot is rolled back under `BlindAll` so backends
            // execute their full blind DNS/route cleanup instead of iterating an empty snapshot.
            let tun_snap = if snapshot_touched_tun {
                snapshot.as_ref().map(|s| &s.tun_network)
            } else {
                None
            };
            let force_tun = matches!(
                scope,
                RollbackScope::BlindAll | RollbackScope::SnapshotForceTun
            );
            match self.backends.tun_network.rollback(tun_snap, force_tun) {
                Ok(tun_report) => {
                    if tun_report.restored_dns {
                        restored_items.push(RecoveryItem::Dns);
                    }
                    if tun_report.restored_routes {
                        restored_items.push(RecoveryItem::Routes);
                    }
                    if tun_report.removed_firewall {
                        restored_items.push(RecoveryItem::Firewall);
                    }
                    if tun_report.removed_tun {
                        restored_items.push(RecoveryItem::TunInterface);
                    }
                    if !tun_report.warnings.is_empty() {
                        had_failure = true;
                        warnings.extend(tun_report.warnings);
                    }
                }
                Err(err) => {
                    had_failure = true;
                    warnings.push(format!("TUN/network rollback failed: {err}"));
                }
            }
        }

        if had_failure {
            // Preserve dirty snapshot on partial failure so a subsequent retry or restart can finish cleanup.
            if let Some(snap) = snapshot {
                let _ = self.snapshot_store.save_atomic(&snap);
                let mut state = self.state.lock().await;
                state.snapshot = Some(snap);
            }
        } else if let Err(err) = self.snapshot_store.remove() {
            had_failure = true;
            warnings.push(format!("failed to delete snapshot after rollback: {err}"));
        }

        tracing::info!(
            event = "network_recovered",
            scope = ?scope,
            force = blind_all,
            recovered = !had_failure,
            restored_count = restored_items.len(),
            warning_count = warnings.len(),
            "executed host network rollback"
        );

        RecoveryReport {
            recovered: !had_failure,
            restored_items,
            warnings,
        }
    }

    fn cleanup_orphaned_core_process(&self, snapshot: &PersistedNetworkSnapshot) {
        let (Some(pid), Some(expected_name)) = (snapshot.core_pid, &snapshot.core_binary_name)
        else {
            return;
        };
        if !self.backends.process_inspector.is_process_alive(pid) {
            return;
        }
        if !self
            .backends
            .process_inspector
            .matches_binary_name(pid, expected_name)
        {
            tracing::warn!(
                event = "startup_orphan_pid_mismatch",
                pid = pid,
                expected_binary = %expected_name,
                "recorded core_pid does not match expected binary image; skipping kill to avoid recycled PID collision"
            );
            return;
        }
        tracing::warn!(
            event = "startup_terminating_orphan_core",
            pid = pid,
            binary = %expected_name,
            "terminating orphaned tsubasax-core process discovered in dirty snapshot"
        );
        if let Err(err) = self.backends.process_inspector.terminate_process(pid) {
            tracing::warn!(
                event = "startup_orphan_terminate_failed",
                pid = pid,
                err = %err,
                "failed to terminate orphaned tsubasax-core process"
            );
        }
    }

    fn resolve_working_dir(
        &self,
        requested: Option<&str>,
        peer_uid: Option<u32>,
    ) -> Result<PathBuf, HelperError> {
        if let Some(raw) = requested {
            self.config
                .path_policy
                .validate_directory_path_for_uid("working_dir", raw, peer_uid)
        } else {
            let dir = self.config.state_dir.join("workdir");
            ensure_private_dir(&dir)?;
            Ok(dir)
        }
    }

    fn resolve_temp_dir(
        &self,
        requested: Option<&str>,
        peer_uid: Option<u32>,
    ) -> Result<PathBuf, HelperError> {
        if let Some(raw) = requested {
            self.config
                .path_policy
                .validate_directory_path_for_uid("temp_dir", raw, peer_uid)
        } else {
            let dir = self.config.state_dir.join("tempdir");
            ensure_private_dir(&dir)?;
            Ok(dir)
        }
    }

    async fn sync_view_from_state(&self, state: &InnerState) {
        let mut view = self.view.write().await;
        view.core_state = state.core_state;
        view.core_pid = state.active_core.as_ref().and_then(|c| c.pid);
        view.active_config_path = state
            .active_config_path
            .as_ref()
            .map(|p| p.to_string_lossy().into_owned());
        view.inbound_mode.clone_from(&state.inbound_mode);
        view.outbound_mode = state.outbound_mode;
        view.network_snapshot_present = state.snapshot.is_some();
        view.last_error.clone_from(&state.last_error);
        view.resolved_mixed_addr = state
            .active_core
            .as_ref()
            .map(|c| c.resolved_mixed_addr.to_string());
        view.control_api_addr = state
            .active_core
            .as_ref()
            .map(|c| c.control_api_addr.to_string());
        view.control_api_token = state
            .active_core
            .as_ref()
            .map(|c| c.control_api_token.clone());
        view.last_recovery_summary
            .clone_from(&state.last_recovery_summary);
    }
}

pub struct RuntimeIpcAdapter(pub Arc<HelperRuntime>);

impl RequestHandler for RuntimeIpcAdapter {
    fn handle<'a>(&'a self, peer: &'a PeerIdentity, request: Request) -> HandlerFuture<'a> {
        Box::pin(async move { self.0.handle_request(peer, request).await })
    }

    fn on_peer_disconnected(&self, peer: &PeerIdentity) {
        let runtime = Arc::clone(&self.0);
        let connection_id = peer.connection_id;
        tokio::spawn(async move {
            let runtime_for_cb = Arc::clone(&runtime);
            runtime
                .watchdog
                .on_peer_disconnected(connection_id, move |crashed_pid| async move {
                    runtime_for_cb.handle_ui_crash(crashed_pid).await;
                })
                .await;
        });
    }
}

fn user_context_from_peer(peer: &PeerIdentity) -> UserContext {
    #[cfg(windows)]
    {
        UserContext {
            user_sid: peer.user_sid.clone(),
            uid: None,
        }
    }
    #[cfg(unix)]
    {
        UserContext {
            user_sid: None,
            uid: Some(peer.uid),
        }
    }
}

fn format_recovery_summary(trigger: &str, report: &RecoveryReport) -> String {
    format!(
        "{trigger}: recovered={}, items={}, warnings={}",
        report.recovered,
        report.restored_items.len(),
        report.warnings.len()
    )
}

#[must_use]
pub fn default_state_dir() -> PathBuf {
    #[cfg(windows)]
    {
        std::env::var_os("PROGRAMDATA").map_or_else(
            || std::env::temp_dir().join("tsubasax-helper"),
            |base| PathBuf::from(base).join("TsubasaX").join("state"),
        )
    }
    #[cfg(target_os = "macos")]
    {
        if rustix::process::geteuid().as_raw() == 0 {
            PathBuf::from("/Library/Application Support/TsubasaX/state")
        } else {
            std::env::temp_dir().join(format!(
                "tsubasax-helper-{}",
                rustix::process::geteuid().as_raw()
            ))
        }
    }
    #[cfg(target_os = "linux")]
    {
        if rustix::process::geteuid().as_raw() == 0 {
            PathBuf::from("/var/lib/tsubasax")
        } else {
            std::env::temp_dir().join(format!(
                "tsubasax-helper-{}",
                rustix::process::geteuid().as_raw()
            ))
        }
    }
}

#[must_use]
pub fn default_core_binary_path() -> PathBuf {
    #[cfg(windows)]
    let binary_name = "tsubasax-core.exe";
    #[cfg(not(windows))]
    let binary_name = "tsubasax-core";

    std::env::current_exe()
        .ok()
        .and_then(|exe| exe.parent().map(|dir| dir.join(binary_name)))
        .unwrap_or_else(|| PathBuf::from(binary_name))
}

fn unix_timestamp_ms() -> u64 {
    let dur = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    u64::try_from(dur.as_millis()).unwrap_or(u64::MAX)
}
