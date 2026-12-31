use std::collections::{BTreeMap, BTreeSet, HashMap, VecDeque};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, RwLock};
use std::time::{Duration, Instant};

use time::OffsetDateTime;
use time::format_description::well_known::Rfc3339;
use tokio::sync::{mpsc, watch};
use tsubasax_ipc::{
    ClientConfig, CoreState, Endpoint, HelperStatus, InboundMode, IpcClient, OutboundMode,
};
use uuid::Uuid;

use crate::control_api::{
    ActiveConnection, CloseConnectionsByRuleRequest, ControlApiClient, CustomRulesetSourceInput,
    DnsDecisionsSnapshot, GroupInfo, MeshChangeRequest, MeshCreateRequest, MeshInviteRequest,
    MeshJoinRequest, MeshLeaveRequest, MeshRemoteServerSummary, MeshRemoteStatusResponse,
    MeshRemoteSwitchRequest, MeshRevokeRequest, MeshServiceThing, MeshShareRequest,
    MeshStatusResponse, OutboundTelemetry, RuleTryResult, RulesetSyncPayload, RulesetUpdateOutcome,
    RulesetsSnapshot, SelectorSwitchRequest, SubscriptionFetchOutcome, TrafficTick,
    fetch_subscription,
};
use crate::core_ssot::{
    BackupImportMode, ConfigBackup, CoreSsotClient, apply_backup_to_app_config,
    build_delay_probe_json_prefer_ssot_async, build_profile_json_prefer_ssot,
};
use crate::diagnostics::{
    LogEntry, LogLevel, LogRingBuffer, enforce_log_retention, export_redacted_bundle, redact_text,
};
use crate::ipc_bridge::{
    UI_CLIENT_NAME, UI_CLIENT_VERSION, UiConnectionState, format_status_summary,
};
use crate::model::{
    AppConfig, AppSettings, CustomGroupConfig, CustomRuleSetConfig, GROUP_DEFAULT, LanDeviceKey,
    Language, MeshExitConfig, SubscriptionSource, SubscriptionUserInfo, TsubasaNode, UiInboundMode,
    UiOutboundMode, UserRule,
};
use crate::presentation::{
    LastSessionSummary, LinkHealthEvaluator, LinkHealthStatus, SUB_OUTBOUND_SUFFIX_ANYTLS,
    format_mesh_api_error, normalize_logical_node_tag, rename_mesh_exits_for_node,
    resolve_leaf_outbound, resolve_raw_leaf_outbound,
};
use crate::profile_gen::ProfileRenderPaths;
use crate::service_probe::{
    ServiceProbeResult, ServiceProbeStatus, find_service_spec, initial_service_results,
    probe_all_services, probe_single_service,
};
use crate::storage::{
    AppPaths, dir_size_bytes, enforce_ruleset_cache_budget, load_config, save_config,
    write_text_atomic,
};
use crate::updater::{
    UpdateCheckOutcome, UpdateReleaseInfo, check_for_updates, download_and_extract_update,
};
use crate::windivert::{WinDivertStatus, config_uses_faketcp, detect_windivert_status};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PendingForceSwitch {
    pub group: String,
    pub target: String,
    pub previous: String,
    pub reason: String,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct MeshGeneratedLine {
    pub title: String,
    pub line: String,
    pub is_server_invite: bool,
}

#[derive(Debug, Clone, Default)]
pub struct MeshRemoteNodeSnapshot {
    pub status: Option<MeshRemoteStatusResponse>,
    pub server_summary: Option<MeshRemoteServerSummary>,
    pub groups: Vec<GroupInfo>,
    pub active_connections: usize,
    pub forbidden: bool,
    pub error: Option<String>,
}

#[derive(Debug, Clone, Default)]
pub enum UpdateUiState {
    #[default]
    Idle,
    Checking,
    UpToDate {
        current_version: String,
    },
    Available(UpdateReleaseInfo),
    Downloading {
        release: UpdateReleaseInfo,
        downloaded: u64,
        total: u64,
    },
    ReadyToApply {
        release: UpdateReleaseInfo,
        payload_dir: PathBuf,
    },
    Error(String),
}

pub const TRAFFIC_HISTORY_LEN: usize = 60;
const DEFAULT_STOP_GRACE_MS: u64 = 5_000;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TrafficSample {
    pub label: String,
    pub up_bps: u64,
    pub down_bps: u64,
}

#[derive(Debug, Clone)]
#[allow(clippy::struct_excessive_bools)]
pub struct RuntimeSnapshot {
    pub config: AppConfig,
    pub helper_state: UiConnectionState,
    pub helper_service_running: bool,
    pub proxy_running: bool,
    pub busy_message: Option<String>,
    pub last_notice: Option<(bool, String)>,
    pub notice_seq: u64,
    pub current_speed: TrafficTick,
    pub peak_up_bps: u64,
    pub peak_down_bps: u64,
    pub connected_since: Option<Instant>,
    pub upload_total: u64,
    pub download_total: u64,
    pub traffic_history: VecDeque<TrafficSample>,
    pub groups: Vec<GroupInfo>,
    pub node_delays: BTreeMap<String, Option<u16>>,
    pub testing_nodes: BTreeSet<String>,
    pub service_probes: Vec<ServiceProbeResult>,
    pub probing_services: bool,
    pub telemetry: Vec<OutboundTelemetry>,
    pub rulesets: RulesetsSnapshot,
    pub custom_ruleset_errors: BTreeMap<String, String>,
    pub dns_decisions: DnsDecisionsSnapshot,
    pub rule_try_result: Option<Result<RuleTryResult, String>>,
    pub update_state: UpdateUiState,
    pub connections: Vec<ActiveConnection>,
    pub connection_prev_bytes: HashMap<String, (u64, u64)>,
    pub connection_poll_elapsed_ms: u64,
    pub control_api_metrics_url: Option<String>,
    pub windivert_status: WinDivertStatus,
    pub pending_force_switch: Option<PendingForceSwitch>,
    pub logs: Vec<LogEntry>,
    pub log_dir_bytes: u64,
    pub ruleset_dir_bytes: u64,
    pub peak_connections: usize,
    pub last_session: Option<LastSessionSummary>,
    pub link_health: LinkHealthStatus,
    pub display_loss_rate: f64,
    pub mesh_status: MeshStatusResponse,
    pub mesh_has_local_state: bool,
    pub mesh_things: BTreeMap<String, Vec<MeshServiceThing>>,
    pub mesh_things_loading: Option<String>,
    pub mesh_remote: BTreeMap<String, MeshRemoteNodeSnapshot>,
    pub mesh_remote_loading: Option<String>,
    pub mesh_last_owner_key: Option<(String, String)>,
    pub mesh_last_generated_line: Option<MeshGeneratedLine>,
    pub mesh_last_renamed: Option<(String, String)>,
    pub revision: u64,
}

impl RuntimeSnapshot {
    #[must_use]
    pub fn initial(config: AppConfig) -> Self {
        let history = empty_traffic_history();
        Self {
            config,
            helper_state: UiConnectionState::Disconnected,
            helper_service_running: false,
            proxy_running: false,
            busy_message: None,
            last_notice: None,
            notice_seq: 0,
            current_speed: TrafficTick::default(),
            peak_up_bps: 0,
            peak_down_bps: 0,
            connected_since: None,
            upload_total: 0,
            download_total: 0,
            traffic_history: history,
            groups: Vec::new(),
            node_delays: BTreeMap::new(),
            testing_nodes: BTreeSet::new(),
            service_probes: initial_service_results(),
            probing_services: false,
            telemetry: Vec::new(),
            rulesets: RulesetsSnapshot::default(),
            custom_ruleset_errors: BTreeMap::new(),
            dns_decisions: DnsDecisionsSnapshot::default(),
            rule_try_result: None,
            update_state: UpdateUiState::Idle,
            connections: Vec::new(),
            connection_prev_bytes: HashMap::new(),
            connection_poll_elapsed_ms: 0,
            control_api_metrics_url: None,
            windivert_status: WinDivertStatus::default(),
            pending_force_switch: None,
            logs: Vec::new(),
            log_dir_bytes: 0,
            ruleset_dir_bytes: 0,
            peak_connections: 0,
            last_session: None,
            link_health: LinkHealthStatus::Healthy,
            display_loss_rate: 0.0,
            mesh_status: MeshStatusResponse::default(),
            mesh_has_local_state: false,
            mesh_things: BTreeMap::new(),
            mesh_things_loading: None,
            mesh_remote: BTreeMap::new(),
            mesh_remote_loading: None,
            mesh_last_owner_key: None,
            mesh_last_generated_line: None,
            mesh_last_renamed: None,
            revision: 0,
        }
    }

    #[must_use]
    pub fn default_group_now(&self) -> String {
        if let Some(group) = self.groups.iter().find(|g| g.tag == GROUP_DEFAULT)
            && !group.now.is_empty()
        {
            return group.now.clone();
        }
        self.config
            .selected_members
            .get(GROUP_DEFAULT)
            .cloned()
            .unwrap_or_else(|| "自动选择".to_string())
    }

    #[must_use]
    pub fn active_raw_leaf_outbound(&self) -> String {
        let selected = self.default_group_now();
        resolve_raw_leaf_outbound(&selected, &self.groups)
    }

    #[must_use]
    pub fn is_active_anytls(&self) -> bool {
        let raw_leaf = self.active_raw_leaf_outbound();
        if raw_leaf.ends_with(SUB_OUTBOUND_SUFFIX_ANYTLS) {
            return true;
        }
        let logical_leaf = normalize_logical_node_tag(&raw_leaf);
        self.config
            .active_nodes()
            .into_iter()
            .find(|n| n.name.trim() == logical_leaf)
            .is_some_and(|n| n.transport.trim().eq_ignore_ascii_case("tcp"))
    }

    #[must_use]
    pub fn active_telemetry(&self) -> Option<&OutboundTelemetry> {
        let selected = self.default_group_now();
        let raw_leaf = resolve_raw_leaf_outbound(&selected, &self.groups);
        let leaf = resolve_leaf_outbound(&selected, &self.groups);
        let logical_selected = normalize_logical_node_tag(&selected);

        if self.is_active_anytls() {
            return self
                .telemetry
                .iter()
                .find(|t| t.tag == raw_leaf)
                .or_else(|| {
                    self.telemetry.iter().find(|t| {
                        normalize_logical_node_tag(&t.tag) == leaf
                            && t.active_transport.eq_ignore_ascii_case("anytls")
                    })
                });
        }

        self.telemetry
            .iter()
            .find(|t| t.tag == raw_leaf)
            .or_else(|| {
                self.telemetry
                    .iter()
                    .find(|t| normalize_logical_node_tag(&t.tag) == leaf)
            })
            .or_else(|| {
                self.telemetry
                    .iter()
                    .find(|t| normalize_logical_node_tag(&t.tag) == logical_selected)
            })
            .or_else(|| self.telemetry.iter().find(|t| !t.quiesced))
            .or_else(|| self.telemetry.first())
    }
}

pub enum UiCommand {
    StartProxy,
    StopProxy,
    ToggleProxy,
    SetInboundMode(UiInboundMode),
    SetOutboundMode(UiOutboundMode),
    SelectGroupMember {
        group: String,
        member: String,
    },
    SelectGroupMemberForce {
        group: String,
        member: String,
    },
    DismissPendingForceSwitch,
    AddSubscription {
        source: SubscriptionSource,
        refresh_now: bool,
    },
    UpdateSubscription(SubscriptionSource),
    DeleteSubscription(Uuid),
    RefreshSubscription(Uuid),
    RefreshAllSubscriptions,
    AddCustomGroup(CustomGroupConfig),
    UpdateCustomGroup(CustomGroupConfig),
    DeleteCustomGroup(Uuid),
    AddNode(TsubasaNode),
    AddNodes(Vec<TsubasaNode>),
    DeleteNode(Uuid),
    AddRule(UserRule),
    UpdateRule(UserRule),
    MoveRule {
        id: Uuid,
        offset: isize,
    },
    UpdateNode(TsubasaNode),
    ToggleNode {
        id: Uuid,
        enabled: bool,
    },
    ToggleRule {
        id: Uuid,
        enabled: bool,
    },
    DeleteRule(Uuid),
    AddCustomRuleSet(CustomRuleSetConfig),
    UpdateCustomRuleSet(CustomRuleSetConfig),
    DeleteCustomRuleSet(Uuid),
    SyncCustomRulesets(Option<String>),
    TryDomainRule {
        domain: String,
        ip: String,
        port: u16,
        network: String,
        process: String,
    },
    RefreshDnsDecisions {
        query: Option<String>,
    },
    ClearDnsDecisions,
    ImportBackup {
        backup: Box<ConfigBackup>,
        mode: BackupImportMode,
    },
    CheckForUpdates {
        manual: bool,
    },
    DownloadUpdate,
    UpdateSettings(Box<dyn FnOnce(&mut AppSettings) + Send>),
    TestAllDelays,
    TestSingleNodeDelay(String),
    ProbeAllServices,
    ProbeSingleService(String),
    UpdateRulesets(Option<String>),
    DisconnectConnection(String),
    DisconnectConnectionsBatch {
        process_name: String,
        ids: Vec<String>,
    },
    DisconnectAllConnections,
    RepairNetwork,
    InstallHelperService {
        switch_to_tun: bool,
    },
    UninstallHelperService,
    ClearLogs,
    ExportDiagnostics(PathBuf),
    RefreshMeshStatus,
    SetMeshConfig {
        enabled: Option<bool>,
        enable_dht: Option<bool>,
        expose_local_ports: Option<bool>,
        transport: Option<String>,
    },
    SetMeshAllowRemoteManage(bool),
    MeshFetchRemoteState {
        node_name: String,
        network: Option<String>,
    },
    MeshRemoteSwitchOutbound {
        node_name: String,
        network: Option<String>,
        group: String,
        target: String,
    },
    AddLanDevice {
        name: String,
    },
    ToggleLanDevice {
        id: Uuid,
        enabled: bool,
    },
    RevokeLanDevice(Uuid),
    SetLanguage(Language),
    MeshCreate {
        name: String,
    },
    MeshJoin {
        line: String,
        name: String,
    },
    MeshInvite {
        role: String,
        owner_key: String,
    },
    MeshShare {
        targets: Vec<String>,
        owner_key: String,
    },
    MeshChange {
        who: String,
        name: String,
        can: String,
        behind: Vec<String>,
        owner_key: String,
    },
    MeshRevoke {
        who: String,
        owner_key: String,
    },
    MeshLeave {
        id: Option<String>,
    },
    MeshFetchNodeThings {
        node_name: String,
        network: Option<String>,
    },
    AddMeshExit {
        tag: String,
        exit_node: String,
        via_node: String,
    },
    RemoveMeshExit {
        tag: String,
    },
    ClearMeshOneTimeSecret,
    SetUiVisible(bool),
    Shutdown,
}

#[derive(Clone)]
pub struct AppController {
    cmd_tx: mpsc::UnboundedSender<UiCommand>,
    snapshot: Arc<RwLock<RuntimeSnapshot>>,
    shutdown_done: Arc<(Mutex<bool>, Condvar)>,
    ui_visible: Arc<AtomicBool>,
    paths: AppPaths,
    endpoint: Endpoint,
}

impl AppController {
    pub fn spawn(endpoint: Endpoint) -> Result<Self, String> {
        Self::spawn_with_visibility(endpoint, true)
    }

    pub fn spawn_with_visibility(
        endpoint: Endpoint,
        initial_ui_visible: bool,
    ) -> Result<Self, String> {
        let paths = AppPaths::resolve_default().map_err(|err| err.to_string())?;
        paths.ensure_dirs().map_err(|err| err.to_string())?;
        let _ = enforce_log_retention(&paths.log_dir);
        let _ = enforce_ruleset_cache_budget(&paths);

        let loaded = load_config(&paths).map_err(|err| err.to_string())?;
        let mut initial = RuntimeSnapshot::initial(loaded.config);
        initial.log_dir_bytes = dir_size_bytes(&paths.log_dir);
        initial.ruleset_dir_bytes = dir_size_bytes(&paths.ruleset_dir);
        initial.mesh_has_local_state = has_persisted_mesh_state(&paths.mesh_state_dir());
        if let Some(warn) = loaded.warning {
            initial.last_notice = Some((false, warn));
            initial.notice_seq = 1;
        }

        let snapshot = Arc::new(RwLock::new(initial));
        let shutdown_done = Arc::new((Mutex::new(false), Condvar::new()));
        let ui_visible = Arc::new(AtomicBool::new(initial_ui_visible));
        let (cmd_tx, cmd_rx) = mpsc::unbounded_channel();

        let snap_bg = Arc::clone(&snapshot);
        let shutdown_bg = Arc::clone(&shutdown_done);
        let ui_visible_bg = Arc::clone(&ui_visible);
        let paths_bg = paths.clone();
        let endpoint_bg = endpoint.clone();

        std::thread::Builder::new()
            .name("tsubasax-ui-runtime".to_string())
            .spawn(move || {
                let Ok(rt) = tokio::runtime::Builder::new_multi_thread()
                    .worker_threads(2)
                    .enable_all()
                    .build()
                else {
                    tracing::error!(
                        event = "ui_runtime_init_failed",
                        "failed to create tokio runtime for UI controller"
                    );
                    mark_shutdown_done(&shutdown_bg);
                    return;
                };
                rt.block_on(run_controller_loop(
                    endpoint_bg,
                    paths_bg,
                    snap_bg,
                    ui_visible_bg,
                    cmd_rx,
                ));
                // Drop the Tokio runtime before signaling shutdown complete so any spawned
                // background tasks finish cleanup before process exit.
                drop(rt);
                mark_shutdown_done(&shutdown_bg);
            })
            .map_err(|err| format!("启动后台运行时线程失败: {err}"))?;

        Ok(Self {
            cmd_tx,
            snapshot,
            shutdown_done,
            ui_visible,
            paths,
            endpoint,
        })
    }

    pub fn send(&self, cmd: UiCommand) {
        let _ = self.cmd_tx.send(cmd);
    }

    /// Sends `UiCommand::Shutdown` and blocks until the background controller completes core
    /// teardown and child helper cleanup, bounded by `timeout`.
    pub fn shutdown_blocking(&self, timeout: Duration) {
        let _ = self.cmd_tx.send(UiCommand::Shutdown);
        let (lock, cvar) = &*self.shutdown_done;
        if let Ok(guard) = lock.lock()
            && !*guard
        {
            let _ = cvar.wait_timeout_while(guard, timeout, |done| !*done);
        }
    }

    pub fn set_ui_visible(&self, visible: bool) {
        self.ui_visible.store(visible, Ordering::Relaxed);
        let _ = self.cmd_tx.send(UiCommand::SetUiVisible(visible));
    }

    #[must_use]
    pub fn snapshot(&self) -> RuntimeSnapshot {
        self.snapshot.read().map_or_else(
            |_| RuntimeSnapshot::initial(AppConfig::default()),
            |g| g.clone(),
        )
    }

    #[must_use]
    pub fn revision(&self) -> u64 {
        self.snapshot.read().map_or(0, |g| g.revision)
    }

    #[must_use]
    pub fn paths(&self) -> &AppPaths {
        &self.paths
    }

    #[must_use]
    pub fn endpoint(&self) -> &Endpoint {
        &self.endpoint
    }
}

fn mark_shutdown_done(pair: &Arc<(Mutex<bool>, Condvar)>) {
    let (lock, cvar) = &**pair;
    if let Ok(mut done) = lock.lock() {
        *done = true;
        cvar.notify_all();
    }
}

struct StreamHandles {
    cancel_tx: watch::Sender<bool>,
}

impl StreamHandles {
    fn stop(self) {
        let _ = self.cancel_tx.send(true);
    }
}

struct ControllerState {
    ipc_config: ClientConfig,
    ipc_session: Option<IpcClient>,
    paths: AppPaths,
    snapshot: Arc<RwLock<RuntimeSnapshot>>,
    ui_visible: Arc<AtomicBool>,
    log_ring: Arc<Mutex<LogRingBuffer>>,
    control_client: Option<ControlApiClient>,
    bound_core_identity: Option<(Option<u32>, Option<String>)>,
    streams: Option<StreamHandles>,
    local_helper_child: Option<tokio::process::Child>,
    last_sub_check: Instant,
    last_disk_check: Instant,
    hidden_since: Option<Instant>,
    probe_epoch: Arc<AtomicU64>,
    delay_epoch: watch::Sender<u64>,
    service_running: bool,
    link_health: LinkHealthEvaluator,
    last_conn_poll_at: Option<Instant>,
    windivert_warned: bool,
}

impl ControllerState {
    fn update_snapshot(&self, f: impl FnOnce(&mut RuntimeSnapshot)) {
        if let Ok(mut guard) = self.snapshot.write() {
            f(&mut guard);
            guard.revision = guard.revision.wrapping_add(1);
        }
    }

    fn push_log(&self, level: LogLevel, source: &str, msg: impl Into<String>) {
        let logs = if let Ok(mut ring) = self.log_ring.lock() {
            ring.push(level, source, msg);
            ring.snapshot_vec()
        } else {
            return;
        };
        self.update_snapshot(|s| {
            s.logs = logs;
        });
    }

    fn set_notice(&self, ok: bool, msg: impl Into<String>) {
        let text = msg.into();
        self.update_snapshot(|s| {
            s.last_notice = Some((ok, text));
            s.notice_seq = s.notice_seq.wrapping_add(1);
        });
    }

    fn set_busy(&self, msg: Option<&str>) {
        let owned = msg.map(ToString::to_string);
        self.update_snapshot(|s| {
            s.busy_message = owned;
        });
    }

    fn current_config(&self) -> AppConfig {
        self.snapshot
            .read()
            .map_or_else(|_| AppConfig::default(), |g| g.config.clone())
    }

    /// Maintains a single persistent IPC connection to `tsubasax-helper` so `ui_watchdog` tracks UI
    /// liveness accurately without triggering false 5-second crash rollbacks or handshake log spam.
    async fn ensure_ipc_session(&mut self) -> Result<&mut IpcClient, tsubasax_ipc::IpcError> {
        if self.ipc_session.is_none() {
            let mut client = IpcClient::connect(&self.ipc_config).await?;
            let ack = client.handshake(UI_CLIENT_NAME, UI_CLIENT_VERSION).await?;
            tracing::info!(
                event = "helper_session_established",
                helper_version = %ack.helper_version,
                protocol_version = ack.protocol_version,
                "established persistent IPC session with tsubasax-helper"
            );
            self.ipc_session = Some(client);
        }
        self.ipc_session.as_mut().ok_or_else(|| {
            tsubasax_ipc::IpcError::InvalidPayload("missing ipc session".to_string())
        })
    }

    fn drop_ipc_session(&mut self) {
        self.ipc_session = None;
    }

    async fn ipc_get_status(&mut self) -> Result<HelperStatus, tsubasax_ipc::IpcError> {
        let res = match self.ensure_ipc_session().await {
            Ok(client) => client.get_status().await,
            Err(err) => Err(err),
        };
        if res.is_err() {
            self.drop_ipc_session();
        }
        res
    }

    async fn ipc_get_control_credentials(
        &mut self,
    ) -> Result<tsubasax_ipc::ControlApiCredentials, tsubasax_ipc::IpcError> {
        let res = match self.ensure_ipc_session().await {
            Ok(client) => client.get_control_api_credentials().await,
            Err(err) => Err(err),
        };
        if res.is_err() {
            self.drop_ipc_session();
        }
        res
    }

    fn render_profile_json(&self, cfg: &AppConfig) -> Result<String, String> {
        let render_paths = ProfileRenderPaths {
            cache_file_path: Some(
                self.paths
                    .core_cache_db_path()
                    .to_string_lossy()
                    .into_owned(),
            ),
            ruleset_dir: Some(self.paths.ruleset_dir.to_string_lossy().into_owned()),
            mesh_state_dir: Some(self.paths.mesh_state_dir().to_string_lossy().into_owned()),
        };
        build_profile_json_prefer_ssot(cfg, &render_paths)
    }

    fn persist_and_render_profile(&self, cfg: &AppConfig) -> Result<PathBuf, String> {
        // Validate & render core profile BEFORE writing config.json / last-good backup.
        let rendered = self.render_profile_json(cfg)?;
        save_config(&self.paths, cfg).map_err(|err| err.to_string())?;
        self.write_rendered_profile(&rendered)
    }

    fn write_rendered_profile(&self, rendered: &str) -> Result<PathBuf, String> {
        // Prefer shared service profiles directory when running against installed Windows Service,
        // falling back to user data_dir if the shared dir is absent or not writable.
        let preferred_path = self.paths.resolve_core_profile_path(self.service_running);
        if write_text_atomic(&preferred_path, rendered).is_ok() {
            return Ok(preferred_path);
        }
        let fallback = self.paths.core_profile_path();
        write_text_atomic(&fallback, rendered).map_err(|err| err.to_string())?;
        Ok(fallback)
    }

    fn reap_exited_local_helper(&mut self) {
        if let Some(child) = self.local_helper_child.as_mut()
            && matches!(child.try_wait(), Ok(Some(_)) | Err(_))
        {
            self.local_helper_child = None;
        }
    }

    async fn terminate_local_helper(&mut self) {
        self.drop_ipc_session();
        if let Some(mut child) = self.local_helper_child.take() {
            let _ = child.start_kill();
            let _ = tokio::time::timeout(Duration::from_secs(3), child.wait()).await;
        }
    }

    async fn ensure_helper_available(&mut self) -> Result<HelperStatus, String> {
        let had_cached_session = self.ipc_session.is_some();
        if let Ok(status) = self.ipc_get_status().await {
            self.apply_helper_status(status.clone()).await;
            return Ok(status);
        }
        // Retry once on a fresh IPC connection if a stale cached pipe caused the first probe to fail.
        if had_cached_session && let Ok(status) = self.ipc_get_status().await {
            self.apply_helper_status(status.clone()).await;
            return Ok(status);
        }

        self.reap_exited_local_helper();

        // Fallback: spawn local unprivileged tsubasax-helper in user mode (System Proxy zero-elevation).
        if let Some(helper_bin) = discover_sibling_binary("tsubasax-helper")
            && self.local_helper_child.is_none()
        {
            let mut cmd = tokio::process::Command::new(&helper_bin);
            cmd.arg("--endpoint")
                .arg(self.ipc_config.endpoint.to_string())
                .arg("--state-dir")
                .arg(&self.paths.data_dir)
                .arg("--allowed-root")
                .arg(&self.paths.data_dir)
                .arg("--ui-crash-policy")
                .arg("rollback:5");
            if let Some(core_bin) = discover_sibling_binary("tsubasax-core") {
                cmd.arg("--core-binary").arg(core_bin);
            }
            #[cfg(windows)]
            {
                const CREATE_NO_WINDOW: u32 = 0x0800_0000;
                cmd.creation_flags(CREATE_NO_WINDOW);
            }
            if let Ok(child) = cmd.spawn() {
                self.local_helper_child = Some(child);
                self.push_log(
                    LogLevel::Info,
                    "helper",
                    format!(
                        "已按用户态启动本地 tsubasax-helper: {}",
                        helper_bin.display()
                    ),
                );
                for _ in 0..15 {
                    tokio::time::sleep(Duration::from_millis(120)).await;
                    if let Ok(status) = self.ipc_get_status().await {
                        self.apply_helper_status(status.clone()).await;
                        return Ok(status);
                    }
                }
            }
        }

        Err(
            "无法连接到 tsubasax-helper（请确认服务已启动或便携目录内包含 tsubasax-helper）"
                .to_string(),
        )
    }

    fn invalidate_service_probes(&self) {
        self.probe_epoch.fetch_add(1, Ordering::AcqRel);
        let needs_reset = self.snapshot.read().is_ok_and(|s| {
            s.probing_services
                || s.service_probes
                    .iter()
                    .any(|p| !matches!(p.status, ServiceProbeStatus::Untested))
        });
        if needs_reset {
            self.update_snapshot(|s| {
                s.probing_services = false;
                s.service_probes = initial_service_results();
            });
        }
    }

    fn bump_delay_epoch(&self) -> u64 {
        advance_delay_epoch(&self.delay_epoch)
    }

    fn invalidate_delay_tests(&self) {
        self.bump_delay_epoch();
        let has_testing = self
            .snapshot
            .read()
            .is_ok_and(|s| !s.testing_nodes.is_empty());
        if has_testing {
            self.update_snapshot(|s| {
                s.testing_nodes.clear();
            });
        }
    }

    fn invalidate_control_client(&mut self) {
        self.control_client = None;
        self.bound_core_identity = None;
        if let Some(streams) = self.streams.take() {
            streams.stop();
        }
        self.update_snapshot(|s| {
            s.control_api_metrics_url = None;
        });
    }

    async fn apply_helper_status(&mut self, status: HelperStatus) {
        let running = matches!(status.core_state, CoreState::Running | CoreState::Starting);
        let new_identity = (status.core_pid, status.control_api_addr.clone());
        let next_state = UiConnectionState::Connected(status);

        let state_changed = self
            .snapshot
            .read()
            .is_ok_and(|s| s.proxy_running != running || s.helper_state != next_state);
        let was_running = self.snapshot.read().is_ok_and(|s| s.proxy_running);
        if state_changed {
            self.update_snapshot(|s| {
                s.proxy_running = running;
                s.helper_state = next_state;
                if running {
                    s.connected_since.get_or_insert_with(Instant::now);
                }
            });
        }

        if running {
            if !was_running {
                self.invalidate_service_probes();
                self.invalidate_delay_tests();
            }
            let needs_refresh = self.control_client.is_none()
                || self.bound_core_identity.as_ref() != Some(&new_identity);
            if needs_refresh {
                self.invalidate_control_client();
                if let Ok(creds) = self.ipc_get_control_credentials().await
                    && let Ok(client) = ControlApiClient::new(&creds)
                {
                    let metrics_url = client.metrics_url();
                    self.control_client = Some(client.clone());
                    self.bound_core_identity = Some(new_identity);
                    self.update_snapshot(|s| {
                        s.control_api_metrics_url = Some(metrics_url);
                    });
                    if self.ui_visible.load(Ordering::Relaxed) {
                        self.start_streams(client);
                    }
                }
            }
        } else {
            self.invalidate_control_client();
            if was_running {
                self.invalidate_service_probes();
                self.invalidate_delay_tests();
            }
            let needs_clear = was_running
                || self.snapshot.read().is_ok_and(|s| {
                    s.current_speed.up != 0
                        || s.current_speed.down != 0
                        || s.peak_up_bps != 0
                        || s.peak_down_bps != 0
                        || s.upload_total != 0
                        || s.download_total != 0
                        || s.connected_since.is_some()
                        || !s.connections.is_empty()
                        || !s.telemetry.is_empty()
                });
            if needs_clear {
                self.link_health.reset();
                self.update_snapshot(clear_live_session_state);
            }
        }
    }

    #[allow(clippy::too_many_lines)]
    fn start_streams(&mut self, client: ControlApiClient) {
        if let Some(old) = self.streams.take() {
            old.stop();
        }
        let (cancel_tx, mut cancel_rx_traffic) = watch::channel(false);
        let mut cancel_rx_logs = cancel_tx.subscribe();

        let snap_traffic = Arc::clone(&self.snapshot);
        let client_traffic = client.clone();
        tokio::spawn(async move {
            let mut backoff = Duration::from_secs(1);
            let mut hydrated_history = false;
            loop {
                if *cancel_rx_traffic.borrow() {
                    break;
                }
                if !hydrated_history {
                    hydrated_history = true;
                    let history_res = tokio::select! {
                        _ = cancel_rx_traffic.changed() => return,
                        res = client_traffic.get_traffic_history() => res,
                    };
                    match history_res {
                        Ok(history) if history.sample_count() > 0 => {
                            if let Ok(mut guard) = snap_traffic.write() {
                                let (peak_up, peak_down) =
                                    backfill_traffic_history(&mut guard.traffic_history, &history);
                                guard.peak_up_bps = guard.peak_up_bps.max(peak_up);
                                guard.peak_down_bps = guard.peak_down_bps.max(peak_down);
                                guard.revision = guard.revision.wrapping_add(1);
                            }
                        }
                        Ok(_) => {}
                        Err(err) => {
                            tracing::debug!(
                                event = "traffic_history_backfill_skipped",
                                error = %err,
                                "traffic history backfill unavailable; falling back to incremental stream"
                            );
                        }
                    }
                }
                let (tx, mut rx) = mpsc::channel::<TrafficTick>(32);
                let c = client_traffic.clone();
                let stream_task = tokio::spawn(async move { c.stream_traffic(tx).await });
                let mut received_any = false;
                loop {
                    tokio::select! {
                        _ = cancel_rx_traffic.changed() => {
                            stream_task.abort();
                            return;
                        }
                        maybe_tick = rx.recv() => {
                            let Some(tick) = maybe_tick else { break };
                            received_any = true;
                            if let Ok(mut guard) = snap_traffic.write() {
                                guard.current_speed = tick;
                                guard.peak_up_bps = guard.peak_up_bps.max(tick.up);
                                guard.peak_down_bps = guard.peak_down_bps.max(tick.down);
                                guard.upload_total = guard.upload_total.saturating_add(tick.up);
                                guard.download_total = guard.download_total.saturating_add(tick.down);
                                if guard.traffic_history.len() >= TRAFFIC_HISTORY_LEN {
                                    let _ = guard.traffic_history.pop_front();
                                }
                                guard.traffic_history.push_back(TrafficSample {
                                    label: String::new(),
                                    up_bps: tick.up,
                                    down_bps: tick.down,
                                });
                                relabel_traffic_history(&mut guard.traffic_history);
                                guard.revision = guard.revision.wrapping_add(1);
                            }
                        }
                    }
                }
                if received_any {
                    backoff = Duration::from_secs(1);
                }
                tokio::select! {
                    _ = cancel_rx_traffic.changed() => break,
                    () = tokio::time::sleep(backoff) => {
                        backoff = (backoff * 2).min(Duration::from_secs(5));
                    }
                }
            }
        });

        let snap_logs = Arc::clone(&self.snapshot);
        let ring_logs = Arc::clone(&self.log_ring);
        let log_level = self.current_config().settings.log_level;
        tokio::spawn(async move {
            let mut backoff = Duration::from_secs(1);
            loop {
                if *cancel_rx_logs.borrow() {
                    break;
                }
                let (tx, mut rx) = mpsc::channel(128);
                let c = client.clone();
                let lvl = log_level.clone();
                let stream_task = tokio::spawn(async move { c.stream_logs(&lvl, tx).await });
                let mut received_any = false;
                loop {
                    tokio::select! {
                        _ = cancel_rx_logs.changed() => {
                            stream_task.abort();
                            return;
                        }
                        maybe_evt = rx.recv() => {
                            let Some(evt) = maybe_evt else { break };
                            received_any = true;
                            let updated = if let Ok(mut ring) = ring_logs.lock() {
                                ring.push(
                                    LogLevel::parse_loose(&evt.level),
                                    "tsubasax-core",
                                    evt.payload,
                                );
                                Some(ring.snapshot_vec())
                            } else {
                                None
                            };
                            if let Some(logs) = updated
                                && let Ok(mut guard) = snap_logs.write()
                            {
                                guard.logs = logs;
                                guard.revision = guard.revision.wrapping_add(1);
                            }
                        }
                    }
                }
                if received_any {
                    backoff = Duration::from_secs(1);
                }
                tokio::select! {
                    _ = cancel_rx_logs.changed() => break,
                    () = tokio::time::sleep(backoff) => {
                        backoff = (backoff * 2).min(Duration::from_secs(5));
                    }
                }
            }
        });

        self.streams = Some(StreamHandles { cancel_tx });
    }

    #[allow(clippy::too_many_lines)]
    async fn poll_live_state(&mut self) {
        self.reap_exited_local_helper();

        let visible = self.ui_visible.load(Ordering::Relaxed);
        let disk_interval = if visible {
            Duration::from_secs(10)
        } else {
            Duration::from_secs(60)
        };
        if self.last_disk_check.elapsed() >= disk_interval {
            self.last_disk_check = Instant::now();
            self.refresh_disk_and_service_state().await;
        }

        match self.ipc_get_status().await {
            Ok(status) => self.apply_helper_status(status).await,
            Err(err) => self.handle_helper_poll_error(&err.to_string()),
        }

        if !visible {
            return;
        }

        let Some(client) = self.control_client.clone() else {
            return;
        };

        let mesh_enabled = self.snapshot.read().is_ok_and(|s| s.config.mesh.enabled);
        let (groups_res, telemetry_res, rulesets_res, conns_res, mesh_res) = tokio::join!(
            client.get_groups(),
            client.get_tsubasa_telemetry(None),
            client.get_rulesets(),
            client.get_connections(),
            async {
                if mesh_enabled {
                    Some(client.get_mesh_status().await)
                } else {
                    None
                }
            },
        );

        let any_unauthorized = groups_res
            .as_ref()
            .is_err_and(crate::control_api::ControlApiError::is_unauthorized)
            || telemetry_res
                .as_ref()
                .is_err_and(crate::control_api::ControlApiError::is_unauthorized)
            || conns_res
                .as_ref()
                .is_err_and(crate::control_api::ControlApiError::is_unauthorized);
        if any_unauthorized {
            self.invalidate_control_client();
            return;
        }

        if let Err(err) = &telemetry_res {
            tracing::warn!(
                component = "windows_ui",
                event = "telemetry_fetch_failed",
                err = %redact_text(&err.to_string()),
                "failed to fetch or decode tsubasa telemetry"
            );
        }

        let now_poll = Instant::now();
        let conn_elapsed_ms = self.last_conn_poll_at.map_or(0, |prev| {
            u64::try_from(now_poll.saturating_duration_since(prev).as_millis()).unwrap_or(u64::MAX)
        });
        if conns_res.is_ok() {
            self.last_conn_poll_at = Some(now_poll);
        }

        self.update_snapshot(|s| {
            if let Ok(groups) = groups_res {
                for g in &groups {
                    for (member, delay) in &g.delays {
                        if *delay == 0 {
                            continue;
                        }
                        let logical = normalize_logical_node_tag(member);
                        let is_sub_outbound = logical != member.as_str();
                        if is_sub_outbound
                            && g.now != *member
                            && s.node_delays.contains_key(logical)
                        {
                            continue;
                        }
                        if !matches!(s.node_delays.get(logical), Some(None)) {
                            s.node_delays.insert(logical.to_string(), Some(*delay));
                        }
                    }
                }
                s.groups = groups;
            }
            if let Ok(telemetry) = telemetry_res {
                s.telemetry = telemetry;
            }
            if let Ok(rulesets) = rulesets_res {
                s.rulesets = rulesets;
            }
            if let Ok(conns) = conns_res {
                let prev_bytes: HashMap<String, (u64, u64)> = s
                    .connections
                    .iter()
                    .map(|c| (c.id.clone(), (c.upload, c.download)))
                    .collect();
                s.connection_prev_bytes = prev_bytes;
                s.connection_poll_elapsed_ms = conn_elapsed_ms;
                s.upload_total = conns.upload_total;
                s.download_total = conns.download_total;
                s.connections = conns.connections;
                s.peak_connections = s.peak_connections.max(s.connections.len());
            }
            if let Some(Ok(mesh_status)) = mesh_res {
                s.mesh_status = mesh_status;
            }
        });
        self.refresh_link_health();
    }

    fn refresh_link_health(&mut self) {
        let (active, is_anytls_fallback) = self.snapshot.read().map_or((None, false), |s| {
            let active = s.active_telemetry().cloned();
            let fallback = s.proxy_running
                && active.is_none()
                && s.active_raw_leaf_outbound()
                    .ends_with(SUB_OUTBOUND_SUFFIX_ANYTLS);
            (active, fallback)
        });
        let status = if is_anytls_fallback {
            LinkHealthStatus::TcpFallback
        } else {
            self.link_health.evaluate(active.as_ref())
        };
        let display_loss = if is_anytls_fallback {
            0.0
        } else {
            self.link_health.display_loss_rate(active.as_ref())
        };
        let changed = self.snapshot.read().is_ok_and(|s| {
            s.link_health != status || (s.display_loss_rate - display_loss).abs() > 1e-6
        });
        if changed {
            self.update_snapshot(|s| {
                s.link_health = status;
                s.display_loss_rate = display_loss;
            });
        }
    }

    fn handle_helper_poll_error(&mut self, err_msg: &str) {
        let (was_running, was_error) = self.snapshot.read().map_or((false, false), |s| {
            (
                s.proxy_running,
                matches!(s.helper_state, UiConnectionState::Error(_)),
            )
        });
        let had_client = self.control_client.is_some();
        self.invalidate_control_client();
        // Only invalidate probes/delay tests when leaving an active session;
        // repeated idle polls must not cancel in-flight offline delay probes.
        if was_running || had_client {
            self.invalidate_service_probes();
            self.invalidate_delay_tests();
        }
        if was_running {
            let msg = format!("代理核心或特权服务连接中断: {err_msg}");
            self.push_log(LogLevel::Error, "helper", msg.clone());
            self.set_notice(false, msg);
        }
        // In portable/user mode before the user clicks Start, no helper is running yet;
        // preserve any runtime Error state until explicitly recovered or reset.
        let next_state = if !self.service_running
            && self.local_helper_child.is_none()
            && !was_running
            && !was_error
        {
            UiConnectionState::Disconnected
        } else {
            UiConnectionState::Error(err_msg.to_string())
        };
        let changed = self.snapshot.read().is_ok_and(|s| {
            s.proxy_running
                || s.helper_state != next_state
                || s.connected_since.is_some()
                || !s.connections.is_empty()
        });
        if changed {
            self.link_health.reset();
            self.update_snapshot(|s| {
                s.proxy_running = false;
                s.helper_state = next_state;
                clear_live_session_state(s);
            });
        }
    }

    async fn refresh_disk_and_service_state(&mut self) {
        let log_dir = self.paths.log_dir.clone();
        let rs_dir = self.paths.ruleset_dir.clone();
        let mesh_dir = self.paths.mesh_state_dir();
        let res = tokio::task::spawn_blocking(move || {
            let log_b = dir_size_bytes(&log_dir);
            let rs_b = dir_size_bytes(&rs_dir);
            let mesh_local = has_persisted_mesh_state(&mesh_dir);
            #[cfg(target_os = "windows")]
            let svc_running = crate::platform_win::is_helper_service_running();
            #[cfg(not(target_os = "windows"))]
            let svc_running = false;
            (log_b, rs_b, mesh_local, svc_running)
        })
        .await;

        if let Ok((log_b, rs_b, mesh_local, svc_running)) = res {
            self.service_running = svc_running;
            let wd_status = detect_windivert_status(&self.paths.data_dir, svc_running);
            let uses_faketcp = config_uses_faketcp(&self.current_config());
            if uses_faketcp && !wd_status.is_ready_for_faketcp() {
                if !self.windivert_warned {
                    self.windivert_warned = true;
                    tracing::warn!(
                        component = "windivert",
                        event = "windivert_missing_for_faketcp",
                        dll_found = wd_status.dll_found.is_some(),
                        sys_found = wd_status.sys_found.is_some(),
                        helper_privileged = wd_status.helper_privileged,
                        reason = %wd_status.missing_reason().unwrap_or_default(),
                        "faketcp configured without ready windivert driver or helper service"
                    );
                }
            } else {
                self.windivert_warned = false;
            }
            self.update_snapshot(|s| {
                s.log_dir_bytes = log_b;
                s.ruleset_dir_bytes = rs_b;
                s.mesh_has_local_state = mesh_local;
                s.helper_service_running = svc_running;
                s.windivert_status = wd_status;
            });
        }
    }

    #[allow(clippy::too_many_lines)]
    async fn handle_command(&mut self, cmd: UiCommand) -> bool {
        match cmd {
            UiCommand::StartProxy => self.cmd_start_proxy().await,
            UiCommand::StopProxy => self.cmd_stop_proxy().await,
            UiCommand::ToggleProxy => {
                let running = self.snapshot.read().is_ok_and(|g| g.proxy_running);
                if running {
                    self.cmd_stop_proxy().await;
                } else {
                    self.cmd_start_proxy().await;
                }
            }
            UiCommand::SetInboundMode(mode) => self.cmd_set_inbound_mode(mode).await,
            UiCommand::SetOutboundMode(mode) => self.cmd_set_outbound_mode(mode).await,
            UiCommand::SelectGroupMember { group, member } => {
                self.cmd_select_group_member(group, member, false).await;
            }
            UiCommand::SelectGroupMemberForce { group, member } => {
                self.cmd_select_group_member(group, member, true).await;
            }
            UiCommand::DismissPendingForceSwitch => {
                self.update_snapshot(|s| s.pending_force_switch = None);
            }
            UiCommand::AddSubscription {
                source,
                refresh_now,
            } => {
                let sub_id = source.id;
                self.mutate_config_and_reload(move |cfg| cfg.subscriptions.push(source))
                    .await;
                if refresh_now {
                    self.cmd_refresh_subscription(sub_id).await;
                }
            }
            UiCommand::UpdateSubscription(updated) => {
                self.mutate_config_and_reload(move |cfg| {
                    if let Some(slot) = cfg.subscriptions.iter_mut().find(|s| s.id == updated.id) {
                        let url_changed = slot.url != updated.url;
                        slot.name = updated.name;
                        slot.url = updated.url;
                        slot.cadence = updated.cadence;
                        slot.enabled = updated.enabled;
                        if url_changed {
                            slot.etag = None;
                            slot.last_error = None;
                        }
                    }
                })
                .await;
            }
            UiCommand::DeleteSubscription(sub_id) => {
                self.mutate_config_and_reload(move |cfg| {
                    cfg.subscriptions.retain(|s| s.id != sub_id);
                    cfg.nodes.retain(|n| n.subscription_id != Some(sub_id));
                })
                .await;
            }
            UiCommand::RefreshSubscription(id) => self.cmd_refresh_subscription(id).await,
            UiCommand::RefreshAllSubscriptions => self.cmd_refresh_all_subscriptions().await,
            UiCommand::AddCustomGroup(group) => {
                self.mutate_config_and_reload(move |cfg| cfg.custom_groups.push(group))
                    .await;
            }
            UiCommand::UpdateCustomGroup(group) => {
                self.mutate_config_and_reload(move |cfg| {
                    update_custom_group_in_config(cfg, group);
                })
                .await;
            }
            UiCommand::DeleteCustomGroup(group_id) => {
                self.mutate_config_and_reload(move |cfg| {
                    delete_custom_group_in_config(cfg, group_id);
                })
                .await;
            }
            UiCommand::AddNode(node) => {
                self.mutate_config_and_reload(move |cfg| cfg.nodes.push(node))
                    .await;
            }
            UiCommand::AddNodes(nodes) => {
                if !nodes.is_empty() {
                    self.mutate_config_and_reload(move |cfg| cfg.nodes.extend(nodes))
                        .await;
                }
            }
            UiCommand::DeleteNode(node_id) => {
                self.mutate_config_and_reload(move |cfg| cfg.nodes.retain(|n| n.id != node_id))
                    .await;
            }
            UiCommand::AddRule(rule) => {
                let close_req = rule.enabled.then(|| CloseConnectionsByRuleRequest {
                    kind: rule.kind.label().to_string(),
                    pattern: rule.pattern.trim().to_string(),
                });
                self.mutate_config_and_reload(move |cfg| cfg.user_rules.insert(0, rule))
                    .await;
                if let Some(req) = close_req {
                    self.close_matching_connections_after_rule(&req).await;
                }
            }
            UiCommand::UpdateRule(rule) => {
                let prev_rule = self
                    .current_config()
                    .user_rules
                    .into_iter()
                    .find(|r| r.id == rule.id);
                let new_close_req = rule.enabled.then(|| CloseConnectionsByRuleRequest {
                    kind: rule.kind.label().to_string(),
                    pattern: rule.pattern.trim().to_string(),
                });
                let old_close_req = prev_rule.and_then(|old| {
                    let changed_or_disabled = !rule.enabled
                        || old.kind != rule.kind
                        || old.pattern.trim() != rule.pattern.trim();
                    (old.enabled && changed_or_disabled).then(|| CloseConnectionsByRuleRequest {
                        kind: old.kind.label().to_string(),
                        pattern: old.pattern.trim().to_string(),
                    })
                });
                self.mutate_config_and_reload(move |cfg| {
                    if let Some(slot) = cfg.user_rules.iter_mut().find(|r| r.id == rule.id) {
                        *slot = rule;
                    }
                })
                .await;
                if let Some(req) = old_close_req {
                    self.close_matching_connections_after_rule(&req).await;
                }
                if let Some(req) = new_close_req {
                    self.close_matching_connections_after_rule(&req).await;
                }
            }
            UiCommand::MoveRule { id, offset } => {
                self.mutate_config_and_reload(move |cfg| {
                    move_rule(&mut cfg.user_rules, id, offset);
                })
                .await;
            }
            UiCommand::UpdateNode(node) => {
                self.mutate_config_and_reload(move |cfg| update_node_in_config(cfg, node))
                    .await;
            }
            UiCommand::ToggleNode { id, enabled } => {
                self.mutate_config_and_reload(move |cfg| {
                    if let Some(n) = cfg.nodes.iter_mut().find(|n| n.id == id) {
                        n.enabled = enabled;
                    }
                })
                .await;
            }
            UiCommand::ToggleRule { id, enabled } => {
                self.mutate_config_and_reload(move |cfg| {
                    if let Some(r) = cfg.user_rules.iter_mut().find(|r| r.id == id) {
                        r.enabled = enabled;
                    }
                })
                .await;
            }
            UiCommand::DeleteRule(id) => {
                self.mutate_config_and_reload(move |cfg| cfg.user_rules.retain(|r| r.id != id))
                    .await;
            }
            UiCommand::AddCustomRuleSet(rs) => {
                let tag = rs.tag.clone();
                self.mutate_config_and_reload(move |cfg| cfg.custom_rule_sets.push(rs))
                    .await;
                self.cmd_sync_custom_rulesets(Some(tag)).await;
            }
            UiCommand::UpdateCustomRuleSet(rs) => {
                let tag = rs.tag.clone();
                self.mutate_config_and_reload(move |cfg| {
                    if let Some(slot) = cfg.custom_rule_sets.iter_mut().find(|r| r.id == rs.id) {
                        *slot = rs;
                    }
                })
                .await;
                self.cmd_sync_custom_rulesets(Some(tag)).await;
            }
            UiCommand::DeleteCustomRuleSet(id) => {
                self.cmd_delete_custom_ruleset(id).await;
            }
            UiCommand::SyncCustomRulesets(tag) => {
                self.cmd_sync_custom_rulesets(tag).await;
            }
            UiCommand::TryDomainRule {
                domain,
                ip,
                port,
                network,
                process,
            } => {
                self.cmd_try_domain_rule(&domain, &ip, port, &network, &process)
                    .await;
            }
            UiCommand::RefreshDnsDecisions { query } => {
                self.cmd_refresh_dns_decisions(query.as_deref()).await;
            }
            UiCommand::ClearDnsDecisions => {
                self.cmd_clear_dns_decisions().await;
            }
            UiCommand::ImportBackup { backup, mode } => {
                let backup = *backup;
                self.mutate_config_and_reload(move |cfg| {
                    apply_backup_to_app_config(cfg, &backup, mode);
                })
                .await;
                self.set_notice(
                    true,
                    match mode {
                        BackupImportMode::Merge => "已合并导入配置备份",
                        BackupImportMode::Overwrite => "已覆盖导入配置备份",
                    },
                );
            }
            UiCommand::CheckForUpdates { manual } => {
                self.cmd_check_for_updates(manual);
            }
            UiCommand::DownloadUpdate => {
                self.cmd_download_update();
            }
            UiCommand::UpdateSettings(f) => {
                self.mutate_config_and_reload(move |cfg| f(&mut cfg.settings))
                    .await;
            }
            UiCommand::TestAllDelays => self.cmd_test_all_delays(),
            UiCommand::TestSingleNodeDelay(name) => self.cmd_test_single_node_delay(name),
            UiCommand::ProbeAllServices => self.cmd_probe_all_services(),
            UiCommand::ProbeSingleService(id) => self.cmd_probe_single_service(&id),
            UiCommand::UpdateRulesets(tag) => self.cmd_update_rulesets(tag).await,
            UiCommand::DisconnectConnection(id) => self.cmd_disconnect_connection(&id).await,
            UiCommand::DisconnectConnectionsBatch { process_name, ids } => {
                self.cmd_disconnect_connections_batch(&process_name, &ids)
                    .await;
            }
            UiCommand::DisconnectAllConnections => self.cmd_disconnect_all().await,
            UiCommand::RepairNetwork => self.cmd_repair_network().await,
            UiCommand::InstallHelperService { switch_to_tun } => {
                self.cmd_install_helper_service(switch_to_tun).await;
            }
            UiCommand::UninstallHelperService => self.cmd_uninstall_helper_service().await,
            UiCommand::ClearLogs => {
                if let Ok(mut ring) = self.log_ring.lock() {
                    ring.clear();
                }
                self.update_snapshot(|s| s.logs.clear());
            }
            UiCommand::ExportDiagnostics(output_path) => {
                self.cmd_export_diagnostics(output_path).await;
            }
            UiCommand::RefreshMeshStatus => self.cmd_refresh_mesh_status().await,
            UiCommand::SetMeshConfig {
                enabled,
                enable_dht,
                expose_local_ports,
                transport,
            } => {
                self.mutate_config_and_reload(move |cfg| {
                    if let Some(v) = enabled {
                        cfg.mesh.enabled = v;
                    }
                    if let Some(v) = enable_dht {
                        cfg.mesh.enable_dht = v;
                    }
                    if let Some(v) = expose_local_ports {
                        cfg.mesh.expose_local_ports = v;
                    }
                    if let Some(t) = transport {
                        cfg.mesh.transport = t;
                    }
                })
                .await;
                self.cmd_refresh_mesh_status().await;
                if expose_local_ports == Some(true)
                    && let Some((net_id, self_name)) = self.snapshot.read().ok().and_then(|s| {
                        let primary = s.mesh_status.primary.as_ref()?;
                        let self_node = primary.self_node();
                        if self_node.is_some_and(crate::control_api::MeshPeerNode::is_revoked) {
                            return None;
                        }
                        let name = self_node
                            .map(|n| n.name.trim())
                            .filter(|n| !n.is_empty())
                            .unwrap_or_else(|| primary.self_name.trim());
                        (!name.is_empty()).then(|| (primary.id.clone(), name.to_string()))
                    })
                {
                    self.cmd_mesh_fetch_node_things(self_name, Some(net_id))
                        .await;
                }
            }
            UiCommand::MeshCreate { name } => self.cmd_mesh_create(name).await,
            UiCommand::MeshJoin { line, name } => self.cmd_mesh_join(line, name).await,
            UiCommand::MeshInvite { role, owner_key } => {
                self.cmd_mesh_invite(role, owner_key).await;
            }
            UiCommand::MeshShare { targets, owner_key } => {
                self.cmd_mesh_share(targets, owner_key).await;
            }
            UiCommand::MeshChange {
                who,
                name,
                can,
                behind,
                owner_key,
            } => {
                self.cmd_mesh_change(who, name, can, behind, owner_key)
                    .await;
            }
            UiCommand::MeshRevoke { who, owner_key } => {
                self.cmd_mesh_revoke(who, owner_key).await;
            }
            UiCommand::MeshLeave { id } => self.cmd_mesh_leave(id).await,
            UiCommand::MeshFetchNodeThings { node_name, network } => {
                self.cmd_mesh_fetch_node_things(node_name, network).await;
            }
            UiCommand::AddMeshExit {
                tag,
                exit_node,
                via_node,
            } => {
                self.cmd_add_mesh_exit(tag, exit_node, via_node).await;
            }
            UiCommand::RemoveMeshExit { tag } => {
                self.cmd_remove_mesh_exit(tag).await;
            }
            UiCommand::SetMeshAllowRemoteManage(allow) => {
                self.mutate_config_and_reload(move |cfg| {
                    cfg.mesh.allow_remote_manage = allow;
                })
                .await;
                tracing::info!(
                    component = "windows_ui",
                    event = "mesh_allow_remote_manage_changed",
                    allow_remote_manage = allow,
                    "updated local mesh allow_remote_manage policy"
                );
                self.set_notice(
                    true,
                    if allow {
                        "已开启允许网内管理设备远程控制本机"
                    } else {
                        "已关闭允许网内管理设备远程控制本机"
                    },
                );
            }
            UiCommand::MeshFetchRemoteState { node_name, network } => {
                self.cmd_mesh_fetch_remote_state(node_name, network).await;
            }
            UiCommand::MeshRemoteSwitchOutbound {
                node_name,
                network,
                group,
                target,
            } => {
                self.cmd_mesh_remote_switch_outbound(node_name, network, group, target)
                    .await;
            }
            UiCommand::AddLanDevice { name } => self.cmd_add_lan_device(name).await,
            UiCommand::ToggleLanDevice { id, enabled } => {
                self.cmd_toggle_lan_device(id, enabled).await;
            }
            UiCommand::RevokeLanDevice(id) => self.cmd_revoke_lan_device(id).await,
            UiCommand::SetLanguage(lang) => {
                let mut cfg = self.current_config();
                if cfg.settings.language != lang {
                    cfg.settings.language = lang;
                    let _ = save_config(&self.paths, &cfg);
                    self.update_snapshot(|s| s.config.settings.language = lang);
                    tracing::info!(
                        component = "windows_ui",
                        event = "language_changed",
                        language = lang.code(),
                        "updated desktop ui language preference"
                    );
                }
            }
            UiCommand::ClearMeshOneTimeSecret => {
                self.update_snapshot(|s| {
                    s.mesh_last_owner_key = None;
                    s.mesh_last_generated_line = None;
                });
            }
            UiCommand::SetUiVisible(visible) => self.cmd_set_ui_visible(visible).await,
            UiCommand::Shutdown => {
                self.cmd_shutdown().await;
                return false;
            }
        }
        true
    }

    async fn cmd_set_ui_visible(&mut self, visible: bool) {
        if visible {
            let stale_history = self
                .hidden_since
                .take()
                .is_some_and(|since| since.elapsed() > Duration::from_secs(60));
            if stale_history {
                self.update_snapshot(|s| {
                    s.traffic_history = empty_traffic_history();
                });
            }
            if self.streams.is_none()
                && let Some(client) = self.control_client.clone()
            {
                self.start_streams(client);
            }
            self.poll_live_state().await;
        } else {
            self.hidden_since.get_or_insert_with(Instant::now);
            if let Some(streams) = self.streams.take() {
                streams.stop();
            }
            let has_speed = self
                .snapshot
                .read()
                .is_ok_and(|s| s.current_speed.up != 0 || s.current_speed.down != 0);
            if has_speed {
                self.update_snapshot(|s| {
                    s.current_speed = TrafficTick::default();
                });
            }
        }
    }

    async fn mutate_config_and_reload(&mut self, mutate: impl FnOnce(&mut AppConfig)) {
        let _ = self.mutate_config_and_reload_checked(mutate, true).await;
    }

    #[allow(clippy::too_many_lines)]
    async fn mutate_config_and_reload_checked(
        &mut self,
        mutate: impl FnOnce(&mut AppConfig),
        emit_notice: bool,
    ) -> Result<(), String> {
        let prev_cfg = self.current_config();
        let prev_rendered = self.render_profile_json(&prev_cfg).ok();
        let prev_inbound = build_ipc_inbound(&prev_cfg);

        let mut cfg = prev_cfg;
        mutate(&mut cfg);
        cfg.deduplicate_node_names();
        let disabled_rules = cfg.disable_orphaned_user_rules();
        let next_inbound = build_ipc_inbound(&cfg);

        let next_rendered = match self.render_profile_json(&cfg) {
            Ok(json) => json,
            Err(err) => {
                let msg = format!("保存配置失败: {err}");
                self.push_log(LogLevel::Error, "storage", msg.clone());
                if emit_notice {
                    self.set_notice(false, msg.clone());
                }
                return Err(msg);
            }
        };
        if let Err(err) = save_config(&self.paths, &cfg) {
            let msg = format!("保存配置失败: {err}");
            self.push_log(LogLevel::Error, "storage", msg.clone());
            if emit_notice {
                self.set_notice(false, msg.clone());
            }
            return Err(msg);
        }
        self.update_snapshot(|s| s.config = cfg);
        if disabled_rules > 0 {
            let msg = format!("已自动禁用 {disabled_rules} 条引用已移除节点的自定义规则");
            self.push_log(LogLevel::Warning, "rules", msg.clone());
            if emit_notice {
                self.set_notice(true, msg);
            }
        }

        let profile_changed = prev_rendered.as_deref() != Some(next_rendered.as_str());
        let inbound_changed = prev_inbound != next_inbound;
        if !profile_changed && !inbound_changed {
            return Ok(());
        }

        let mut written_profile: Option<PathBuf> = None;
        if profile_changed {
            self.invalidate_delay_tests();
            match self.write_rendered_profile(&next_rendered) {
                Ok(path) => written_profile = Some(path),
                Err(err) => {
                    let msg = format!("写入核心配置失败: {err}");
                    self.push_log(LogLevel::Error, "storage", msg.clone());
                    if emit_notice {
                        self.set_notice(false, msg.clone());
                    }
                    return Err(msg);
                }
            }
        }

        let running = self.snapshot.read().is_ok_and(|g| g.proxy_running);
        if !running {
            return Ok(());
        }

        if inbound_changed {
            let sync_res = match self.ensure_ipc_session().await {
                Ok(client) => match client.set_inbound_mode(next_inbound).await {
                    Ok(_) => client.get_status().await,
                    Err(err) => Err(err),
                },
                Err(err) => Err(err),
            };
            match sync_res {
                Ok(status) => {
                    self.invalidate_control_client();
                    self.invalidate_service_probes();
                    self.invalidate_delay_tests();
                    self.apply_helper_status(status).await;
                    self.push_log(LogLevel::Info, "inbound", "已同步入站参数至特权服务");
                }
                Err(err) => {
                    self.drop_ipc_session();
                    let msg = format!("同步网络设置失败: {err}");
                    self.push_log(
                        LogLevel::Warning,
                        "inbound",
                        format!("同步入站参数失败: {err}"),
                    );
                    if emit_notice {
                        self.set_notice(false, msg.clone());
                    }
                    return Err(msg);
                }
            }
        }

        if let Some(profile_path) = written_profile {
            self.reload_rendered_profile_checked(profile_path, emit_notice)
                .await
        } else {
            self.poll_live_state().await;
            Ok(())
        }
    }

    async fn reload_rendered_profile(&mut self, profile_path: PathBuf) {
        let _ = self
            .reload_rendered_profile_checked(profile_path, true)
            .await;
    }

    async fn reload_rendered_profile_checked(
        &mut self,
        profile_path: PathBuf,
        emit_notice: bool,
    ) -> Result<(), String> {
        let running = self.snapshot.read().is_ok_and(|g| g.proxy_running);
        if !running {
            return Ok(());
        }
        let path_str = profile_path.to_string_lossy().into_owned();
        let res = match self.ensure_ipc_session().await {
            Ok(client) => match client.reload_config(path_str).await {
                Ok(_) => client.get_status().await,
                Err(err) => Err(err),
            },
            Err(err) => Err(err),
        };
        match res {
            Ok(status) => {
                // Force Control API refresh since reload_config restarts core with a new secret/port.
                self.invalidate_control_client();
                self.invalidate_service_probes();
                self.invalidate_delay_tests();
                self.apply_helper_status(status).await;
                self.push_log(LogLevel::Info, "core", "已热重载核心配置");
                self.poll_live_state().await;
                Ok(())
            }
            Err(err) => {
                self.drop_ipc_session();
                let msg = format!("重载配置失败: {err}");
                self.push_log(
                    LogLevel::Warning,
                    "core",
                    format!("重载核心配置失败: {err}"),
                );
                if emit_notice {
                    self.set_notice(false, msg.clone());
                }
                Err(msg)
            }
        }
    }

    async fn start_core_once(
        &mut self,
        path_str: &str,
        inbound: InboundMode,
        outbound: OutboundMode,
    ) -> Result<HelperStatus, tsubasax_ipc::IpcError> {
        let client = self.ensure_ipc_session().await?;
        let status = client.get_status().await?;
        if status.core_state == CoreState::Starting {
            return Ok(status);
        }
        if status.core_state == CoreState::Running {
            if status.inbound_mode == inbound {
                let _ = client
                    .restart_core(path_str.to_string(), None, None, DEFAULT_STOP_GRACE_MS)
                    .await?;
                if status.outbound_mode != outbound {
                    let _ = client.set_outbound_mode(outbound).await;
                }
            } else {
                match client.stop_core(DEFAULT_STOP_GRACE_MS).await {
                    Ok(_) => {}
                    Err(tsubasax_ipc::IpcError::Protocol(ref proto))
                        if is_core_already_stopped_protocol_error(proto) => {}
                    Err(err) => return Err(err),
                }
                let _ = client
                    .start_core(path_str.to_string(), None, None, inbound, outbound)
                    .await?;
            }
        } else {
            let _ = client
                .start_core(path_str.to_string(), None, None, inbound, outbound)
                .await?;
        }
        client.get_status().await
    }

    async fn start_core_for_mesh(&mut self) -> Result<(), String> {
        self.invalidate_delay_tests();
        let cfg = self.current_config();
        let profile_path = self
            .persist_and_render_profile(&cfg)
            .map_err(|err| format!("配置生成失败: {err}"))?;
        let had_cached_session = self.ipc_session.is_some();
        self.ensure_helper_available().await?;
        let inbound = build_ipc_inbound(&cfg);
        let outbound: OutboundMode = cfg.settings.outbound_mode.into();
        let path_str = profile_path.to_string_lossy().into_owned();
        let res = match self
            .start_core_once(&path_str, inbound.clone(), outbound)
            .await
        {
            Ok(status) => Ok(status),
            Err(err) if is_recoverable_stale_ipc_error(&err, had_cached_session) => {
                self.push_log(
                    LogLevel::Warning,
                    "core",
                    format!("检测到后台服务 IPC 连接已失效，正在重建连接并重试启动: {err}"),
                );
                self.drop_ipc_session();
                self.ensure_helper_available().await?;
                self.start_core_once(&path_str, inbound, outbound).await
            }
            Err(err) => Err(err),
        };
        match res {
            Ok(status) => {
                self.invalidate_control_client();
                self.apply_helper_status(status).await;
                self.push_log(LogLevel::Info, "core", "代理核心已启动");
                self.poll_live_state().await;
                Ok(())
            }
            Err(err) => {
                self.drop_ipc_session();
                Err(format!("启动失败: {err}"))
            }
        }
    }

    async fn cmd_start_proxy(&mut self) {
        self.set_busy(Some("正在启动代理核心..."));
        match self.start_core_for_mesh().await {
            Ok(()) => {
                self.set_notice(true, "代理已开启");
            }
            Err(err) => {
                self.push_log(LogLevel::Error, "core", err.clone());
                self.set_notice(false, err);
            }
        }
        self.set_busy(None);
    }

    async fn stop_core_internal(&mut self, emit_notice: bool) {
        let res = match self.ensure_ipc_session().await {
            Ok(client) => match client.stop_core(DEFAULT_STOP_GRACE_MS).await {
                Ok(_) => client.get_status().await,
                Err(err) => Err(err),
            },
            Err(err) => Err(err),
        };
        match res {
            Ok(status) => {
                self.apply_helper_status(status).await;
                self.push_log(LogLevel::Info, "core", "代理核心已停止并恢复网络");
                if emit_notice {
                    self.set_notice(true, "代理已停止");
                }
            }
            Err(err) => {
                self.drop_ipc_session();
                self.push_log(LogLevel::Error, "core", format!("停止代理失败: {err}"));
                let was_running = self.snapshot.read().is_ok_and(|s| s.proxy_running);
                if !was_running {
                    self.update_snapshot(|s| {
                        s.helper_state = UiConnectionState::Disconnected;
                    });
                }
                if emit_notice {
                    self.set_notice(false, format!("停止失败: {err}"));
                }
            }
        }
    }

    async fn cmd_stop_proxy(&mut self) {
        self.set_busy(Some("正在停止代理核心..."));
        self.stop_core_internal(true).await;
        self.set_busy(None);
    }

    async fn cmd_set_inbound_mode(&mut self, mode: UiInboundMode) {
        let prev_cfg = self.current_config();
        let prev_mode = prev_cfg.settings.inbound_mode;
        let mut next_cfg = prev_cfg.clone();
        next_cfg.settings.inbound_mode = mode;

        let running = self.snapshot.read().is_ok_and(|g| g.proxy_running);
        if !running {
            self.update_snapshot(|s| s.config.settings.inbound_mode = mode);
            let _ = self.persist_and_render_profile(&next_cfg);
            self.set_notice(true, format!("已切换默认入站模式为 {mode:?}"));
            return;
        }

        self.set_busy(Some("正在切换入站模式..."));
        let ipc_mode = build_ipc_inbound(&next_cfg);
        let res = match self.ensure_ipc_session().await {
            Ok(client) => match client.set_inbound_mode(ipc_mode).await {
                Ok(_) => client.get_status().await,
                Err(err) => Err(err),
            },
            Err(err) => Err(err),
        };
        match res {
            Ok(status) => {
                self.update_snapshot(|s| s.config.settings.inbound_mode = mode);
                let _ = self.persist_and_render_profile(&next_cfg);
                // Switching inbound restarts core with fresh Control API credentials.
                self.invalidate_control_client();
                self.invalidate_service_probes();
                self.invalidate_delay_tests();
                self.apply_helper_status(status).await;
                self.push_log(
                    LogLevel::Info,
                    "inbound",
                    format!("入站模式已切换为 {mode:?}"),
                );
                self.set_notice(true, "入站模式已切换");
            }
            Err(err) => {
                self.drop_ipc_session();
                self.update_snapshot(|s| s.config.settings.inbound_mode = prev_mode);
                self.push_log(LogLevel::Error, "inbound", format!("入站切换失败: {err}"));
                self.set_notice(false, format!("入站切换失败，已回滚: {err}"));
            }
        }
        self.set_busy(None);
    }

    async fn cmd_set_outbound_mode(&mut self, mode: UiOutboundMode) {
        let prev_cfg = self.current_config();
        let prev_mode = prev_cfg.settings.outbound_mode;
        let mut next_cfg = prev_cfg.clone();
        next_cfg.settings.outbound_mode = mode;

        let running = self.snapshot.read().is_ok_and(|g| g.proxy_running);
        if !running {
            self.update_snapshot(|s| s.config.settings.outbound_mode = mode);
            let _ = save_config(&self.paths, &next_cfg);
            return;
        }

        let ipc_mode: OutboundMode = mode.into();
        let ipc_res = match self.ensure_ipc_session().await {
            Ok(client) => client.set_outbound_mode(ipc_mode).await.map(|_| ()),
            Err(err) => Err(err),
        };
        let applied = if ipc_res.is_ok() {
            true
        } else {
            self.drop_ipc_session();
            if let Some(client) = self.control_client.clone() {
                client.patch_outbound_mode(mode).await.is_ok()
            } else {
                false
            }
        };

        if applied {
            self.update_snapshot(|s| s.config.settings.outbound_mode = mode);
            let _ = save_config(&self.paths, &next_cfg);
            self.invalidate_service_probes();
            self.push_log(
                LogLevel::Info,
                "outbound",
                format!("出站模式切换为 {}", mode.as_clash_mode()),
            );
        } else {
            self.update_snapshot(|s| s.config.settings.outbound_mode = prev_mode);
            let err_msg = ipc_res
                .err()
                .map_or_else(|| "未知错误".to_string(), |e| e.to_string());
            self.push_log(
                LogLevel::Error,
                "outbound",
                format!("出站模式切换失败: {err_msg}"),
            );
            self.set_notice(false, format!("模式切换失败: {err_msg}"));
        }
    }

    #[allow(clippy::too_many_lines)]
    async fn cmd_select_group_member(&mut self, group: String, member: String, force: bool) {
        self.update_snapshot(|s| s.pending_force_switch = None);
        if let Some(client) = self.control_client.clone() {
            tracing::info!(
                component = "windows_ui",
                event = "selector_switch_started",
                group = %group,
                target = %member,
                force = force,
                "initiating selector outbound switch"
            );
            let req = SelectorSwitchRequest {
                group: group.clone(),
                target: member.clone(),
                prewarm: !force,
                force,
                timeout_ms: Some(5000),
            };
            match client.switch_selector_outbound(&req).await {
                Ok(resp) if resp.switched => {
                    tracing::info!(
                        component = "windows_ui",
                        event = "selector_switch_committed",
                        group = %group,
                        previous = %resp.previous,
                        target = %member,
                        force = force,
                        "selector switch committed via make-before-break"
                    );
                }
                Ok(resp) => {
                    let safe_reason = redact_text(&resp.reason);
                    tracing::warn!(
                        component = "windows_ui",
                        event = "selector_switch_prewarm_failed",
                        group = %group,
                        previous = %resp.previous,
                        target = %member,
                        reason = %safe_reason,
                        "target prewarm failed; keeping existing outbound"
                    );
                    self.update_snapshot(|s| {
                        s.pending_force_switch = Some(PendingForceSwitch {
                            group: group.clone(),
                            target: member.clone(),
                            previous: resp.previous.clone(),
                            reason: safe_reason.clone(),
                        });
                    });
                    self.push_log(
                        LogLevel::Warning,
                        "group",
                        format!("目标节点 {member} 预检未通过（{safe_reason}），已保持当前连接"),
                    );
                    self.set_notice(false, "目标节点暂不可达，已保持当前连接");
                    return;
                }
                Err(err) if err.is_not_found() => {
                    tracing::info!(
                        component = "windows_ui",
                        event = "selector_switch_fallback_legacy",
                        group = %group,
                        target = %member,
                        "running core does not expose /tsubasax/selector/switch; falling back to PUT /proxies"
                    );
                    if let Err(legacy_err) = client.select_group_member(&group, &member).await {
                        if legacy_err.is_unauthorized() {
                            self.invalidate_control_client();
                        }
                        let safe_err = redact_text(&legacy_err.to_string());
                        tracing::warn!(
                            component = "windows_ui",
                            event = "selector_switch_failed",
                            group = %group,
                            target = %member,
                            err = %safe_err,
                            "legacy selector switch failed"
                        );
                        self.push_log(
                            LogLevel::Error,
                            "group",
                            format!("策略组切换失败: {safe_err}"),
                        );
                        self.set_notice(false, format!("切换失败: {safe_err}"));
                        return;
                    }
                }
                Err(err) => {
                    if err.is_unauthorized() {
                        self.invalidate_control_client();
                    }
                    let safe_err = redact_text(&err.to_string());
                    tracing::warn!(
                        component = "windows_ui",
                        event = "selector_switch_failed",
                        group = %group,
                        target = %member,
                        err = %safe_err,
                        "selector switch request failed"
                    );
                    self.push_log(
                        LogLevel::Error,
                        "group",
                        format!("策略组切换失败: {safe_err}"),
                    );
                    self.set_notice(false, format!("切换失败: {safe_err}"));
                    return;
                }
            }
        }

        let mut cfg = self.current_config();
        cfg.selected_members.insert(group.clone(), member.clone());
        let _ = save_config(&self.paths, &cfg);
        self.update_snapshot(|s| {
            s.config
                .selected_members
                .insert(group.clone(), member.clone());
            if let Some(g) = s.groups.iter_mut().find(|g| g.tag == group) {
                g.now.clone_from(&member);
            }
        });
        self.invalidate_service_probes();
        self.push_log(
            LogLevel::Info,
            "group",
            format!("策略组 {group} 已切换至 {member}"),
        );
    }

    async fn cmd_refresh_subscription(&mut self, sub_id: Uuid) {
        let cfg = self.current_config();
        let Some(sub) = cfg.subscriptions.iter().find(|s| s.id == sub_id).cloned() else {
            return;
        };
        self.set_busy(Some(&format!("正在拉取订阅 {}...", sub.name)));
        match fetch_subscription(&sub.url, sub.etag.as_deref()).await {
            Ok(SubscriptionFetchOutcome::NotModified { user_info }) => {
                self.update_sub_status(sub_id, None, None, user_info, None);
                self.push_log(
                    LogLevel::Info,
                    "sub",
                    format!("订阅 {} 无变更 (304)", sub.name),
                );
                self.set_notice(true, format!("订阅 {} 已是最新", sub.name));
            }
            Ok(SubscriptionFetchOutcome::Updated {
                nodes,
                etag,
                user_info,
            }) => {
                let count = nodes.len();
                self.invalidate_delay_tests();
                let updated_cfg =
                    self.update_sub_status(sub_id, Some(nodes), etag, user_info, None);
                self.push_log(
                    LogLevel::Info,
                    "sub",
                    format!("订阅 {} 更新完成，导入 {count} 个节点", sub.name),
                );
                self.set_notice(true, format!("订阅 {} 已更新（{count} 节点）", sub.name));
                if let Ok(profile_path) = self.persist_and_render_profile(&updated_cfg) {
                    self.reload_rendered_profile(profile_path).await;
                }
            }
            Err(err) => {
                let err_msg = crate::diagnostics::redact_text(&err.to_string());
                self.update_sub_status(sub_id, None, None, None, Some(err_msg.clone()));
                self.push_log(
                    LogLevel::Error,
                    "sub",
                    format!("订阅 {} 更新失败: {err_msg}", sub.name),
                );
                self.set_notice(false, format!("订阅更新失败: {err_msg}"));
            }
        }
        self.set_busy(None);
    }

    fn update_sub_status(
        &self,
        sub_id: Uuid,
        new_nodes: Option<Vec<TsubasaNode>>,
        new_etag: Option<String>,
        new_user_info: Option<SubscriptionUserInfo>,
        error: Option<String>,
    ) -> AppConfig {
        let now = OffsetDateTime::now_utc()
            .format(&Rfc3339)
            .unwrap_or_else(|_| "now".to_string());
        let mut updated_cfg = self.current_config();
        if let Some(nodes) = new_nodes {
            updated_cfg.replace_subscription_nodes(sub_id, nodes);
            let disabled = updated_cfg.disable_orphaned_user_rules();
            if disabled > 0 {
                self.push_log(
                    LogLevel::Warning,
                    "rules",
                    format!("订阅更新后自动禁用 {disabled} 条引用失效节点的自定义规则"),
                );
            }
        }
        if let Some(sub) = updated_cfg
            .subscriptions
            .iter_mut()
            .find(|s| s.id == sub_id)
        {
            if let Some(tag) = new_etag {
                sub.etag = Some(tag);
            }
            if let Some(info) = new_user_info {
                sub.user_info = Some(info);
            }
            if error.is_none() {
                sub.last_updated_rfc3339 = Some(now);
            }
            sub.last_error = error;
        }
        let _ = save_config(&self.paths, &updated_cfg);
        self.update_snapshot(|s| s.config = updated_cfg.clone());
        updated_cfg
    }

    async fn cmd_refresh_all_subscriptions(&mut self) {
        let ids: Vec<Uuid> = self
            .current_config()
            .subscriptions
            .iter()
            .filter(|s| s.enabled)
            .map(|s| s.id)
            .collect();
        for id in ids {
            self.cmd_refresh_subscription(id).await;
        }
    }

    fn cmd_test_all_delays(&self) {
        let cfg = self.current_config();
        let names: Vec<String> = cfg
            .active_nodes()
            .into_iter()
            .map(|n| n.name.clone())
            .collect();
        if names.is_empty() {
            self.set_notice(false, "当前无可用节点");
            return;
        }
        let client_opt = self.control_client.clone();
        let epoch = self.bump_delay_epoch();
        let epoch_rx = self.delay_epoch.subscribe();
        let snap = Arc::clone(&self.snapshot);
        let log_ring = Arc::clone(&self.log_ring);
        let url = resolve_url_test_url(&cfg);

        self.update_snapshot(|s| {
            s.testing_nodes.clear();
            for name in &names {
                s.testing_nodes.insert(name.clone());
            }
        });

        tokio::spawn(async move {
            let mut guard_cleanup =
                TestingNodesGuard::new(Arc::clone(&snap), names.clone(), epoch_rx.clone(), epoch);
            let Some(results) = run_delay_probe_with_timeout(
                client_opt,
                &cfg,
                &names,
                &url,
                epoch_rx.clone(),
                epoch,
                Duration::from_secs(30),
                "批量测速超时，请稍后重试",
            )
            .await
            else {
                guard_cleanup.disarm();
                return;
            };
            if *epoch_rx.borrow() != epoch {
                guard_cleanup.disarm();
                return;
            }
            match results {
                Ok(results) => {
                    let ok_count = results.values().filter(|v| v.is_some()).count();
                    let summary = format!("测速完成：{ok_count}/{} 节点可达", names.len());
                    let logs = log_ring.lock().ok().map(|mut ring| {
                        ring.push(
                            LogLevel::Info,
                            "delay",
                            format!("并发测速完成: {ok_count}/{} 节点可达", names.len()),
                        );
                        ring.snapshot_vec()
                    });
                    if let Ok(mut guard) = snap.write() {
                        for name in &names {
                            guard.testing_nodes.remove(name);
                        }
                        for (k, v) in results {
                            apply_node_delay_update(&mut guard, k, v);
                        }
                        if let Some(logs) = logs {
                            guard.logs = logs;
                        }
                        guard.last_notice = Some((true, summary));
                        guard.notice_seq = guard.notice_seq.wrapping_add(1);
                        guard.revision = guard.revision.wrapping_add(1);
                    }
                    guard_cleanup.disarm();
                }
                Err(err) => {
                    if let Ok(mut guard) = snap.write() {
                        for name in &names {
                            guard.testing_nodes.remove(name);
                        }
                        guard.last_notice = Some((false, format!("测速失败: {err}")));
                        guard.notice_seq = guard.notice_seq.wrapping_add(1);
                        guard.revision = guard.revision.wrapping_add(1);
                    }
                    guard_cleanup.disarm();
                }
            }
        });
    }

    fn cmd_test_single_node_delay(&self, name: String) {
        let already_testing = self
            .snapshot
            .read()
            .is_ok_and(|s| s.testing_nodes.contains(&name));
        if already_testing {
            return;
        }
        let client_opt = self.control_client.clone();
        let cfg = self.current_config();
        let epoch = *self.delay_epoch.borrow();
        let epoch_rx = self.delay_epoch.subscribe();
        let url = resolve_url_test_url(&cfg);
        let snap = Arc::clone(&self.snapshot);
        self.update_snapshot(|s| {
            s.testing_nodes.insert(name.clone());
        });
        tokio::spawn(async move {
            let names = [name.clone()];
            let mut guard_cleanup = TestingNodesGuard::new(
                Arc::clone(&snap),
                vec![name.clone()],
                epoch_rx.clone(),
                epoch,
            );
            let Some(res) = run_delay_probe_with_timeout(
                client_opt,
                &cfg,
                &names,
                &url,
                epoch_rx.clone(),
                epoch,
                Duration::from_secs(20),
                "单节点测速超时，请稍后重试",
            )
            .await
            else {
                guard_cleanup.disarm();
                return;
            };
            if *epoch_rx.borrow() != epoch {
                guard_cleanup.disarm();
                return;
            }
            match res {
                Ok(results) => {
                    let delay = results.get(&name).copied().flatten();
                    if let Ok(mut guard) = snap.write() {
                        guard.testing_nodes.remove(&name);
                        apply_node_delay_update(&mut guard, name, delay);
                        guard.revision = guard.revision.wrapping_add(1);
                    }
                    guard_cleanup.disarm();
                }
                Err(err) => {
                    if let Ok(mut guard) = snap.write() {
                        guard.testing_nodes.remove(&name);
                        guard.last_notice = Some((false, format!("测速失败: {err}")));
                        guard.notice_seq = guard.notice_seq.wrapping_add(1);
                        guard.revision = guard.revision.wrapping_add(1);
                    }
                    guard_cleanup.disarm();
                }
            }
        });
    }

    fn cmd_probe_all_services(&self) {
        let already = self.snapshot.read().is_ok_and(|s| s.probing_services);
        if already {
            return;
        }
        let epoch = self.probe_epoch.fetch_add(1, Ordering::AcqRel) + 1;
        let probe_epoch = Arc::clone(&self.probe_epoch);
        let (running, mixed_port) = self.snapshot.read().map_or((false, 7890), |s| {
            (s.proxy_running, s.config.settings.mixed_port)
        });
        let proxy_port = running.then_some(mixed_port);
        let snap = Arc::clone(&self.snapshot);
        self.update_snapshot(|s| {
            s.probing_services = true;
            for item in &mut s.service_probes {
                item.status = ServiceProbeStatus::Checking;
            }
        });
        tokio::spawn(async move {
            let results = probe_all_services(proxy_port).await;
            if probe_epoch.load(Ordering::Acquire) != epoch {
                return;
            }
            if let Ok(mut guard) = snap.write() {
                guard.service_probes = results;
                guard.probing_services = false;
                guard.revision = guard.revision.wrapping_add(1);
            }
        });
    }

    fn cmd_probe_single_service(&self, id: &str) {
        let Some(spec) = find_service_spec(id) else {
            return;
        };
        let busy = self.snapshot.read().is_ok_and(|s| {
            s.probing_services
                || s.service_probes
                    .iter()
                    .any(|p| p.id == id && matches!(p.status, ServiceProbeStatus::Checking))
        });
        if busy {
            return;
        }
        let epoch = self.probe_epoch.load(Ordering::Acquire);
        let probe_epoch = Arc::clone(&self.probe_epoch);
        let (running, mixed_port) = self.snapshot.read().map_or((false, 7890), |s| {
            (s.proxy_running, s.config.settings.mixed_port)
        });
        let proxy_port = running.then_some(mixed_port);
        let snap = Arc::clone(&self.snapshot);
        self.update_snapshot(|s| {
            if let Some(item) = s.service_probes.iter_mut().find(|p| p.id == id) {
                item.status = ServiceProbeStatus::Checking;
            }
        });
        tokio::spawn(async move {
            let mut result = probe_single_service(spec, proxy_port).await;
            if probe_epoch.load(Ordering::Acquire) != epoch {
                return;
            }
            if let Ok(mut guard) = snap.write() {
                if let Some(slot) = guard.service_probes.iter_mut().find(|p| p.id == result.id) {
                    // Preserve same-session exit region/IP when single re-probe succeeded without its own trace.
                    if result.status.supports_exit_backfill()
                        && result.id != "bilibili"
                        && result.region.is_none()
                    {
                        result.region.clone_from(&slot.region);
                        result.exit_ip.clone_from(&slot.exit_ip);
                    }
                    *slot = result;
                }
                guard.revision = guard.revision.wrapping_add(1);
            }
        });
    }

    async fn cmd_update_rulesets(&mut self, tag: Option<String>) {
        let Some(client) = self.control_client.clone() else {
            self.set_notice(false, "请先启动代理核心后再更新规则集");
            return;
        };
        self.set_busy(Some("正在更新 .srs 规则集..."));
        match client.update_rulesets(tag.as_deref()).await {
            Ok(RulesetUpdateOutcome::Single(record)) => {
                let _ = enforce_ruleset_cache_budget(&self.paths);
                let updated_tag = record.tag.clone();
                self.update_snapshot(|s| {
                    if let Some(existing) =
                        s.rulesets.rulesets.iter_mut().find(|r| r.tag == record.tag)
                    {
                        *existing = record;
                    } else {
                        s.rulesets.rulesets.push(record);
                    }
                });
                self.push_log(
                    LogLevel::Info,
                    "ruleset",
                    format!("已更新规则集 {updated_tag}"),
                );
                self.set_notice(true, format!("规则集 {updated_tag} 更新完成"));
            }
            Ok(RulesetUpdateOutcome::All(snap)) => {
                let _ = enforce_ruleset_cache_budget(&self.paths);
                let count = snap.rulesets.len();
                self.update_snapshot(|s| s.rulesets = snap);
                self.push_log(
                    LogLevel::Info,
                    "ruleset",
                    format!("已刷新 {count} 个 .srs 规则集"),
                );
                self.set_notice(true, "规则集更新完成");
            }
            Err(err) => {
                if err.is_unauthorized() {
                    self.invalidate_control_client();
                }
                let hint = if err.is_not_found() {
                    "当前运行中的 tsubasax-core 未挂载远端规则集管理端点 (/tsubasax/rulesets)"
                        .to_string()
                } else {
                    format!("规则集更新失败: {err}")
                };
                self.push_log(LogLevel::Error, "ruleset", hint.clone());
                self.set_notice(false, hint);
            }
        }
        self.set_busy(None);
    }

    async fn cmd_disconnect_connection(&mut self, id: &str) {
        let Some(client) = self.control_client.clone() else {
            return;
        };
        if let Err(err) = client.close_connection(id).await {
            self.set_notice(false, format!("断开连接失败: {err}"));
        } else {
            self.poll_live_state().await;
        }
    }

    async fn cmd_disconnect_connections_batch(&mut self, process_name: &str, ids: &[String]) {
        let Some(client) = self.control_client.clone() else {
            return;
        };
        if ids.is_empty() {
            return;
        }
        let mut closed = 0usize;
        let mut failed = 0usize;
        for id in ids {
            if client.close_connection(id).await.is_ok() {
                closed += 1;
            } else {
                failed += 1;
            }
        }
        tracing::info!(
            component = "windows_ui",
            event = "connections_group_closed",
            process = %process_name,
            requested = ids.len(),
            closed = closed,
            failed = failed,
            "closed active connections grouped by process"
        );
        if failed == 0 {
            self.set_notice(true, format!("已断开「{process_name}」的 {closed} 个连接"));
        } else {
            self.set_notice(
                false,
                format!("「{process_name}」已断开 {closed} 个连接，{failed} 个失败"),
            );
        }
        self.poll_live_state().await;
    }

    async fn cmd_disconnect_all(&mut self) {
        let Some(client) = self.control_client.clone() else {
            return;
        };
        if let Err(err) = client.close_all_connections().await {
            self.set_notice(false, format!("断开全部连接失败: {err}"));
        } else {
            self.set_notice(true, "已断开全部活动连接");
            self.poll_live_state().await;
        }
    }

    async fn close_matching_connections_after_rule(&mut self, req: &CloseConnectionsByRuleRequest) {
        if req.pattern.is_empty() {
            return;
        }
        let Some(client) = self.control_client.clone() else {
            return;
        };
        match client.close_connections_by_rule(req).await {
            Ok(resp) => {
                if resp.closed > 0 {
                    self.push_log(
                        LogLevel::Info,
                        "rules",
                        format!(
                            "规则生效后已自动断开 {} 条匹配存量连接（{}={}）",
                            resp.closed, req.kind, req.pattern
                        ),
                    );
                    self.set_notice(
                        true,
                        format!("规则已保存，并断开 {} 条匹配存量连接", resp.closed),
                    );
                }
            }
            Err(err) if err.is_not_found() => {
                tracing::debug!(
                    event = "close_by_rule_unsupported",
                    "running tsubasax-core does not expose /tsubasax/connections/close-by-rule"
                );
            }
            Err(err) => {
                tracing::warn!(
                    event = "close_by_rule_failed",
                    error = %err,
                    "failed to close existing connections matching rule"
                );
            }
        }
    }

    async fn cmd_try_domain_rule(
        &mut self,
        domain: &str,
        ip: &str,
        port: u16,
        network: &str,
        process: &str,
    ) {
        let Some(client) = self.control_client.clone() else {
            self.update_snapshot(|s| {
                s.rule_try_result = Some(Err("请先启动代理核心后再执行规则试算".to_string()));
            });
            return;
        };
        let res = client.try_rule(domain, ip, port, network, process).await;
        match res {
            Ok(result) => {
                self.update_snapshot(|s| {
                    s.rule_try_result = Some(Ok(result));
                });
            }
            Err(err) => {
                if err.is_unauthorized() {
                    self.invalidate_control_client();
                }
                let msg = if err.is_not_found() {
                    "当前运行中的 tsubasax-core 不支持 /tsubasax/rules/try 端点".to_string()
                } else {
                    format!("规则试算失败: {err}")
                };
                self.update_snapshot(|s| {
                    s.rule_try_result = Some(Err(msg));
                });
            }
        }
    }

    async fn cmd_refresh_dns_decisions(&mut self, query: Option<&str>) {
        let Some(client) = self.control_client.clone() else {
            return;
        };
        match client.get_dns_decisions(Some(256), query).await {
            Ok(snap) => {
                self.update_snapshot(|s| {
                    s.dns_decisions = snap;
                });
            }
            Err(err) if err.is_unauthorized() => {
                self.invalidate_control_client();
            }
            Err(err) if !err.is_not_found() => {
                self.set_notice(false, format!("读取 DNS 决策记录失败: {err}"));
            }
            Err(_) => {}
        }
    }

    async fn cmd_clear_dns_decisions(&mut self) {
        let Some(client) = self.control_client.clone() else {
            self.update_snapshot(|s| {
                s.dns_decisions.decisions.clear();
                s.dns_decisions.count = 0;
            });
            return;
        };
        match client.clear_dns_decisions().await {
            Ok(()) => {
                self.update_snapshot(|s| {
                    s.dns_decisions.decisions.clear();
                    s.dns_decisions.count = 0;
                });
                self.set_notice(true, "已清空近期 DNS 决策记录");
            }
            Err(err) => {
                self.set_notice(false, format!("清空 DNS 决策失败: {err}"));
            }
        }
    }

    async fn cmd_sync_custom_rulesets(&mut self, tag: Option<String>) {
        let cfg = self.current_config();
        let custom_sources: Vec<CustomRulesetSourceInput> = cfg
            .custom_rule_sets
            .iter()
            .map(|r| CustomRulesetSourceInput {
                tag: r.tag.trim().to_string(),
                url: r.url.trim().to_string(),
                format: r.format.as_core_str().to_string(),
                sha256: String::new(),
                sha256_url: String::new(),
            })
            .collect();
        let tags: Vec<String> = tag
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| vec![s.to_string()])
            .unwrap_or_default();

        self.set_busy(Some("正在同步自定义规则集…"));
        let sync_res = if let Some(client) = self.control_client.clone() {
            let payload = RulesetSyncPayload {
                dir: None,
                include_builtin: tags.is_empty(),
                custom_sources: custom_sources.clone(),
                tags: tags.clone(),
            };
            match client.sync_rulesets(&payload).await {
                Ok(resp) => Ok(resp),
                Err(err) if err.is_not_found() => {
                    self.sync_rulesets_via_cli(tags.is_empty(), custom_sources, tags)
                        .await
                }
                Err(err) => Err(err.to_string()),
            }
        } else {
            self.sync_rulesets_via_cli(tags.is_empty(), custom_sources, tags)
                .await
        };

        match sync_res {
            Ok(resp) => {
                let _ = enforce_ruleset_cache_budget(&self.paths);
                let err_count = resp.errors.len();
                let updated_count = resp.rulesets.len();
                self.update_snapshot(|s| {
                    for rec in resp.rulesets {
                        s.custom_ruleset_errors.remove(&rec.tag);
                        if let Some(slot) =
                            s.rulesets.rulesets.iter_mut().find(|r| r.tag == rec.tag)
                        {
                            *slot = rec;
                        } else {
                            s.rulesets.rulesets.push(rec);
                        }
                    }
                    for (k, v) in resp.errors {
                        s.custom_ruleset_errors.insert(k, v);
                    }
                });
                if err_count == 0 {
                    self.set_notice(true, format!("规则集同步完成（{updated_count} 项）"));
                } else {
                    self.set_notice(
                        false,
                        format!("规则集同步完成，{err_count} 项失败，请查看状态详情"),
                    );
                }
                let updated_cfg = self.current_config();
                if let Ok(profile_path) = self.persist_and_render_profile(&updated_cfg) {
                    self.reload_rendered_profile(profile_path).await;
                }
            }
            Err(err) => {
                if let Some(ref t) = tag {
                    self.update_snapshot(|s| {
                        s.custom_ruleset_errors.insert(t.clone(), err.clone());
                    });
                }
                self.push_log(LogLevel::Error, "ruleset", format!("规则集同步失败: {err}"));
                self.set_notice(false, format!("规则集同步失败: {err}"));
            }
        }
        self.set_busy(None);
    }

    async fn sync_rulesets_via_cli(
        &self,
        include_builtin: bool,
        custom_sources: Vec<CustomRulesetSourceInput>,
        tags: Vec<String>,
    ) -> Result<crate::control_api::RulesetSyncResponse, String> {
        let Some(ssot) = CoreSsotClient::discover() else {
            return Err("未找到 tsubasax-core，无法同步远程规则集".to_string());
        };
        let payload = RulesetSyncPayload {
            dir: Some(self.paths.ruleset_dir.to_string_lossy().into_owned()),
            include_builtin,
            custom_sources,
            tags,
        };
        ssot.ruleset_sync_async(&payload)
            .await
            .map_err(|err| err.to_string())
    }

    async fn cmd_delete_custom_ruleset(&mut self, id: Uuid) {
        let removed_tag = self
            .current_config()
            .custom_rule_sets
            .iter()
            .find(|r| r.id == id)
            .map(|r| r.tag.clone());
        self.mutate_config_and_reload(move |cfg| {
            cfg.custom_rule_sets.retain(|r| r.id != id);
        })
        .await;
        if let Some(tag) = removed_tag {
            let deleted_live = if let Some(client) = self.control_client.clone() {
                client.delete_custom_ruleset(&tag).await.is_ok()
            } else {
                false
            };
            if !deleted_live && let Some(ssot) = CoreSsotClient::discover() {
                let _ = ssot
                    .ruleset_delete_async(&self.paths.ruleset_dir, &tag)
                    .await;
            }
            self.update_snapshot(|s| {
                s.rulesets.rulesets.retain(|r| r.tag != tag);
                s.custom_ruleset_errors.remove(&tag);
            });
            self.set_notice(true, format!("已删除自定义规则集 {tag}"));
        }
    }

    fn cmd_check_for_updates(&self, manual: bool) {
        let already_busy = self.snapshot.read().is_ok_and(|s| {
            matches!(
                s.update_state,
                UpdateUiState::Checking | UpdateUiState::Downloading { .. }
            )
        });
        if already_busy {
            return;
        }
        let current_version = crate::setup_engine::APP_VERSION.to_string();
        let include_prerelease = current_version.contains('-');
        let snap = Arc::clone(&self.snapshot);
        self.update_snapshot(|s| {
            s.update_state = UpdateUiState::Checking;
        });
        tokio::spawn(async move {
            match check_for_updates(&current_version, include_prerelease).await {
                Ok(UpdateCheckOutcome::UpToDate { current_version }) => {
                    if let Ok(mut guard) = snap.write() {
                        guard.update_state = UpdateUiState::UpToDate {
                            current_version: current_version.clone(),
                        };
                        if manual {
                            guard.last_notice =
                                Some((true, format!("当前 v{current_version} 已是最新版本")));
                            guard.notice_seq = guard.notice_seq.wrapping_add(1);
                        }
                        guard.revision = guard.revision.wrapping_add(1);
                    }
                }
                Ok(UpdateCheckOutcome::Available(info)) => {
                    let ver = info.version.clone();
                    if let Ok(mut guard) = snap.write() {
                        guard.update_state = UpdateUiState::Available(*info);
                        guard.last_notice = Some((true, format!("发现新版本 v{ver}")));
                        guard.notice_seq = guard.notice_seq.wrapping_add(1);
                        guard.revision = guard.revision.wrapping_add(1);
                    }
                }
                Err(err) => {
                    let msg = err.to_string();
                    if let Ok(mut guard) = snap.write() {
                        guard.update_state = if manual {
                            UpdateUiState::Error(msg.clone())
                        } else {
                            UpdateUiState::Idle
                        };
                        if manual {
                            guard.last_notice = Some((false, format!("检查更新失败: {msg}")));
                            guard.notice_seq = guard.notice_seq.wrapping_add(1);
                        }
                        guard.revision = guard.revision.wrapping_add(1);
                    }
                }
            }
        });
    }

    fn cmd_download_update(&self) {
        let release = self
            .snapshot
            .read()
            .ok()
            .and_then(|s| match &s.update_state {
                UpdateUiState::Available(info) => Some(info.clone()),
                _ => None,
            });
        let Some(release) = release else {
            return;
        };
        if !release.can_auto_apply {
            self.set_notice(
                false,
                "当前版本低于最低增量升级要求，请前往发布页手动下载安装",
            );
            return;
        }
        let work_dir = crate::setup_engine::update_staging_dir(&release.version);
        let snap = Arc::clone(&self.snapshot);
        let release_for_progress = release.clone();
        let total_size = release.asset_size;
        self.update_snapshot(|s| {
            s.update_state = UpdateUiState::Downloading {
                release: release.clone(),
                downloaded: 0,
                total: total_size,
            };
        });
        tokio::spawn(async move {
            let snap_cb = Arc::clone(&snap);
            let last_pct = Arc::new(AtomicU64::new(0));
            let rel_cb = release_for_progress.clone();
            let res = download_and_extract_update(&release, &work_dir, move |done, total| {
                let pct = done.saturating_mul(100).checked_div(total).unwrap_or(0);
                let prev = last_pct.load(Ordering::Relaxed);
                if (pct > prev || done == total)
                    && last_pct
                        .compare_exchange(prev, pct, Ordering::Relaxed, Ordering::Relaxed)
                        .is_ok()
                    && let Ok(mut guard) = snap_cb.write()
                {
                    guard.update_state = UpdateUiState::Downloading {
                        release: rel_cb.clone(),
                        downloaded: done,
                        total,
                    };
                    guard.revision = guard.revision.wrapping_add(1);
                }
            })
            .await;

            match res {
                Ok(payload_dir) => {
                    let ver = release.version.clone();
                    if let Ok(mut guard) = snap.write() {
                        guard.update_state = UpdateUiState::ReadyToApply {
                            release,
                            payload_dir,
                        };
                        guard.last_notice =
                            Some((true, format!("v{ver} 下载并校验通过，可重启应用更新")));
                        guard.notice_seq = guard.notice_seq.wrapping_add(1);
                        guard.revision = guard.revision.wrapping_add(1);
                    }
                }
                Err(err) => {
                    let msg = err.to_string();
                    if let Ok(mut guard) = snap.write() {
                        guard.update_state = UpdateUiState::Error(msg.clone());
                        guard.last_notice = Some((false, format!("下载更新失败: {msg}")));
                        guard.notice_seq = guard.notice_seq.wrapping_add(1);
                        guard.revision = guard.revision.wrapping_add(1);
                    }
                }
            }
        });
    }

    async fn cmd_repair_network(&mut self) {
        self.set_busy(Some("正在修复系统网络设置..."));
        let res = match self.ensure_ipc_session().await {
            Ok(client) => client.recover_network(true).await,
            Err(err) => Err(err),
        };
        match res {
            Ok(report) => {
                let msg = format!(
                    "网络修复完成（恢复状态={}，清理残留={}）",
                    report.recovered,
                    report.warnings.len()
                );
                self.push_log(LogLevel::Info, "recovery", msg.clone());
                self.set_notice(true, msg);
                self.poll_live_state().await;
            }
            Err(err) => {
                self.drop_ipc_session();
                self.push_log(LogLevel::Error, "recovery", format!("网络修复失败: {err}"));
                self.set_notice(false, format!("网络修复失败: {err}"));
            }
        }
        self.set_busy(None);
    }

    #[cfg(target_os = "windows")]
    async fn cmd_install_helper_service(&mut self, switch_to_tun: bool) {
        self.set_busy(Some("正在释放本地管道并注册 TsubasaXHelper 系统服务..."));
        // Stop running core and terminate unprivileged local helper so the named pipe is free.
        let was_running = self.snapshot.read().is_ok_and(|g| g.proxy_running);
        if was_running {
            self.stop_core_internal(false).await;
        }
        self.terminate_local_helper().await;

        let endpoint = self.ipc_config.endpoint.clone();
        let paths = self.paths.clone();
        let install_res = tokio::task::spawn_blocking(move || {
            crate::platform_win::elevate_install_helper_service(&endpoint, &paths)
        })
        .await;

        match install_res {
            Ok(Ok(())) => {
                self.refresh_disk_and_service_state().await;
                self.push_log(
                    LogLevel::Info,
                    "helper",
                    "TsubasaXHelper Windows 服务已注册并启动",
                );
                self.set_notice(true, "TsubasaXHelper 特权服务已启动");
                self.poll_live_state().await;
                if switch_to_tun && self.service_running {
                    self.cmd_set_inbound_mode(UiInboundMode::Tun).await;
                }
                if was_running && self.service_running {
                    self.cmd_start_proxy().await;
                    return;
                }
            }
            Ok(Err(err)) => {
                self.push_log(LogLevel::Error, "helper", err.clone());
                self.set_notice(false, err);
            }
            Err(err) => {
                self.set_notice(false, format!("服务注册任务异常: {err}"));
            }
        }
        self.set_busy(None);
    }

    #[cfg(not(target_os = "windows"))]
    #[allow(clippy::unused_async)]
    async fn cmd_install_helper_service(&mut self, _switch_to_tun: bool) {
        self.set_notice(false, "仅 Windows 平台支持注册 TsubasaXHelper 系统服务");
    }

    #[cfg(target_os = "windows")]
    async fn cmd_uninstall_helper_service(&mut self) {
        self.set_busy(Some("正在停止代理并卸载 TsubasaXHelper 服务..."));
        let was_running = self.snapshot.read().is_ok_and(|g| g.proxy_running);
        if was_running {
            self.stop_core_internal(false).await;
        }
        self.terminate_local_helper().await;

        let res =
            tokio::task::spawn_blocking(crate::platform_win::elevate_uninstall_helper_service)
                .await;
        match res {
            Ok(Ok(())) => {
                self.refresh_disk_and_service_state().await;
                self.update_snapshot(|s| {
                    s.helper_state = UiConnectionState::Disconnected;
                });
                self.push_log(LogLevel::Info, "helper", "TsubasaXHelper 服务已卸载");
                self.set_notice(true, "TsubasaXHelper 服务已卸载");
            }
            Ok(Err(err)) => {
                self.push_log(LogLevel::Error, "helper", err.clone());
                self.set_notice(false, err);
            }
            Err(err) => {
                self.set_notice(false, format!("服务卸载任务异常: {err}"));
            }
        }
        self.set_busy(None);
    }

    #[cfg(not(target_os = "windows"))]
    #[allow(clippy::unused_async)]
    async fn cmd_uninstall_helper_service(&mut self) {
        self.set_notice(false, "仅 Windows 平台支持卸载 TsubasaXHelper 系统服务");
    }

    async fn cmd_export_diagnostics(&mut self, output_path: PathBuf) {
        let Some(snap) = self.snapshot.read().ok().map(|g| g.clone()) else {
            return;
        };
        let summary = format_status_summary(&snap.helper_state);
        let ring_clone = self
            .log_ring
            .lock()
            .map_or_else(|_| LogRingBuffer::default(), |r| r.clone());
        let paths = self.paths.clone();
        self.set_busy(Some("正在打包脱敏诊断信息..."));

        let res = tokio::task::spawn_blocking(move || {
            export_redacted_bundle(&output_path, &paths, &snap.config, &ring_clone, &summary)
        })
        .await;

        match res {
            Ok(Ok(report)) => {
                let msg = format!(
                    "已导出脱敏诊断包: {} ({} 个文件)",
                    report.output_path.display(),
                    report.archived_files
                );
                self.push_log(LogLevel::Info, "diagnostics", msg.clone());
                self.set_notice(true, msg);
            }
            Ok(Err(err)) => {
                self.push_log(
                    LogLevel::Error,
                    "diagnostics",
                    format!("导出诊断包失败: {err}"),
                );
                self.set_notice(false, format!("导出诊断包失败: {err}"));
            }
            Err(err) => {
                self.set_notice(false, format!("诊断包导出任务异常: {err}"));
            }
        }
        self.set_busy(None);
    }

    async fn cmd_shutdown(&mut self) {
        self.invalidate_control_client();
        self.invalidate_service_probes();
        self.invalidate_delay_tests();
        // Wait briefly for any cancelled ephemeral delay probe to terminate tsubasax-core
        // and remove its temporary config file before process exit.
        let lock = EPHEMERAL_PROBE_LOCK.get_or_init(|| tokio::sync::Mutex::new(()));
        let _ = tokio::time::timeout(Duration::from_secs(3), lock.lock()).await;
        // Only stop core when it was actually running; never blindly wipe a user's pre-existing proxy.
        let was_running = self.snapshot.read().is_ok_and(|g| g.proxy_running);
        if was_running && let Ok(client) = self.ensure_ipc_session().await {
            let _ = client.stop_core(DEFAULT_STOP_GRACE_MS).await;
        }
        self.terminate_local_helper().await;
    }

    fn current_language(&self) -> Language {
        self.snapshot
            .read()
            .map_or(Language::ZhCn, |s| s.config.settings.language)
    }

    async fn rollback_auto_enabled_mesh(&mut self, started_for_mesh: bool) {
        if has_persisted_mesh_state(&self.paths.mesh_state_dir()) {
            return;
        }
        let mut cfg = self.current_config();
        let had_nodes = cfg.has_nodes();
        if !had_nodes {
            cfg.mesh.enabled = false;
            let _ = save_config(&self.paths, &cfg);
            self.update_snapshot(|s| {
                s.config.mesh.enabled = false;
                s.mesh_has_local_state = false;
            });
            if started_for_mesh || self.snapshot.read().is_ok_and(|s| s.proxy_running) {
                self.stop_core_internal(false).await;
            }
            return;
        }
        let _ = self
            .mutate_config_and_reload_checked(|c| c.mesh.enabled = false, false)
            .await;
        self.update_snapshot(|s| s.mesh_has_local_state = false);
    }

    async fn ensure_mesh_control_client(
        &mut self,
    ) -> Result<(ControlApiClient, bool, bool), String> {
        let cfg = self.current_config();
        let was_mesh_enabled = cfg.mesh.enabled;
        let auto_enabled_mesh = !was_mesh_enabled;
        let mut started_for_mesh = false;

        if auto_enabled_mesh {
            let _ = std::fs::create_dir_all(self.paths.mesh_state_dir());
            if let Err(err) = self
                .mutate_config_and_reload_checked(|c| c.mesh.enabled = true, false)
                .await
            {
                self.rollback_auto_enabled_mesh(false).await;
                return Err(err);
            }
        }
        let running = self.snapshot.read().is_ok_and(|s| s.proxy_running);
        if !running {
            started_for_mesh = true;
            if let Err(err) = self.start_core_for_mesh().await {
                if auto_enabled_mesh {
                    self.rollback_auto_enabled_mesh(true).await;
                }
                return Err(err);
            }
        }
        if let Some(client) = self.control_client.clone() {
            return Ok((client, auto_enabled_mesh, started_for_mesh));
        }
        if auto_enabled_mesh {
            self.rollback_auto_enabled_mesh(started_for_mesh).await;
        }
        Err("核心服务未运行，请先启动连接后再操作组网".to_string())
    }

    async fn cmd_refresh_mesh_status(&mut self) {
        let has_local = has_persisted_mesh_state(&self.paths.mesh_state_dir());
        let Some(client) = self.control_client.clone() else {
            self.update_snapshot(|s| {
                s.mesh_status = MeshStatusResponse::default();
                s.mesh_has_local_state = has_local;
            });
            return;
        };
        if let Ok(status) = client.get_mesh_status().await {
            self.update_snapshot(|s| {
                s.mesh_status = status;
                s.mesh_has_local_state = has_local;
            });
        }
    }

    async fn cmd_mesh_create(&mut self, name: String) {
        self.set_busy(Some("正在创建组网..."));
        let (client, auto_enabled_mesh, started_for_mesh) =
            match self.ensure_mesh_control_client().await {
                Ok(res) => res,
                Err(err) => {
                    self.set_notice(false, err);
                    self.set_busy(None);
                    return;
                }
            };
        let req = MeshCreateRequest {
            name: name.trim().to_string(),
            can: String::new(),
        };
        match client.mesh_create(&req).await {
            Ok(resp) => {
                self.update_snapshot(|s| {
                    s.mesh_last_owner_key = Some((resp.name.clone(), resp.owner_key.clone()));
                    s.mesh_has_local_state = true;
                });
                tracing::info!(
                    component = "windows_ui",
                    event = "mesh_network_created",
                    node = %resp.name,
                    network = %resp.network,
                    "created mesh network"
                );
                self.push_log(
                    LogLevel::Info,
                    "mesh",
                    format!("已创建组网，本机名称：{}", resp.name),
                );
                self.set_notice(true, format!("已创建网络，本机名称：{}", resp.name));
                self.cmd_refresh_mesh_status().await;
            }
            Err(err) => {
                let raw_safe = crate::diagnostics::redact_text(&err.to_string());
                let user_msg = format_mesh_api_error(&err, self.current_language());
                tracing::warn!(
                    component = "windows_ui",
                    event = "mesh_network_create_failed",
                    err = %raw_safe,
                    "failed to create mesh network"
                );
                if auto_enabled_mesh {
                    self.rollback_auto_enabled_mesh(started_for_mesh).await;
                }
                self.push_log(LogLevel::Error, "mesh", format!("创建网络失败：{user_msg}"));
                self.set_notice(false, format!("创建网络失败：{user_msg}"));
            }
        }
        self.set_busy(None);
    }

    async fn cmd_mesh_join(&mut self, line: String, name: String) {
        let trimmed_line = line.trim().to_string();
        if trimmed_line.is_empty() {
            self.set_notice(false, "请粘贴邀请码或临时分享链接");
            return;
        }
        self.set_busy(Some("正在加入网络..."));
        let (client, auto_enabled_mesh, started_for_mesh) =
            match self.ensure_mesh_control_client().await {
                Ok(res) => res,
                Err(err) => {
                    self.set_notice(false, err);
                    self.set_busy(None);
                    return;
                }
            };
        let req = MeshJoinRequest {
            line: trimmed_line,
            name: name.trim().to_string(),
        };
        match client.mesh_join(&req).await {
            Ok(resp) => {
                let label = if resp.kind == "share" {
                    "已接收临时分享"
                } else {
                    "已加入组网"
                };
                self.update_snapshot(|s| s.mesh_has_local_state = true);
                tracing::info!(
                    component = "windows_ui",
                    event = "mesh_network_joined",
                    kind = %resp.kind,
                    network_id = %resp.id,
                    node = %resp.name,
                    "joined mesh network or accepted share"
                );
                self.push_log(LogLevel::Info, "mesh", format!("{label}：{}", resp.name));
                self.set_notice(true, format!("{label}：{}", resp.name));
                self.cmd_refresh_mesh_status().await;
            }
            Err(err) => {
                let raw_safe = crate::diagnostics::redact_text(&err.to_string());
                let user_msg = format_mesh_api_error(&err, self.current_language());
                tracing::warn!(
                    component = "windows_ui",
                    event = "mesh_network_join_failed",
                    err = %raw_safe,
                    "failed to join mesh network"
                );
                if auto_enabled_mesh {
                    self.rollback_auto_enabled_mesh(started_for_mesh).await;
                }
                self.push_log(LogLevel::Error, "mesh", format!("加入网络失败：{user_msg}"));
                self.set_notice(false, format!("加入网络失败：{user_msg}"));
            }
        }
        self.set_busy(None);
    }

    async fn cmd_mesh_invite(&mut self, role: String, owner_key: String) {
        let Some(client) = self.control_client.clone() else {
            self.set_notice(false, "请先启动连接后再邀请设备");
            return;
        };
        let req = MeshInviteRequest {
            can: role.trim().to_string(),
            at: Vec::new(),
            owner_key: owner_key.trim().to_string(),
        };
        let is_server = req.can.eq_ignore_ascii_case("server");
        match client.mesh_invite(&req).await {
            Ok(resp) => {
                self.update_snapshot(|s| {
                    s.mesh_last_generated_line = Some(MeshGeneratedLine {
                        title: if is_server {
                            "添加服务器节点（24 小时有效）".to_string()
                        } else {
                            "添加新设备（24 小时有效）".to_string()
                        },
                        line: resp.line,
                        is_server_invite: is_server,
                    });
                });
                tracing::info!(
                    component = "windows_ui",
                    event = "mesh_invite_issued",
                    role = %req.can,
                    "issued mesh device invite"
                );
                self.push_log(LogLevel::Info, "mesh", "已生成设备邀请码");
                self.cmd_refresh_mesh_status().await;
            }
            Err(err) => {
                let raw_safe = crate::diagnostics::redact_text(&err.to_string());
                let user_msg = format_mesh_api_error(&err, self.current_language());
                tracing::warn!(
                    component = "windows_ui",
                    event = "mesh_invite_failed",
                    err = %raw_safe,
                    "failed to issue mesh invite"
                );
                self.push_log(
                    LogLevel::Error,
                    "mesh",
                    format!("生成邀请码失败：{user_msg}"),
                );
                self.set_notice(false, format!("生成邀请码失败：{user_msg}"));
            }
        }
    }

    async fn cmd_mesh_share(&mut self, targets: Vec<String>, owner_key: String) {
        let Some(client) = self.control_client.clone() else {
            self.set_notice(false, "请先启动连接后再发起分享");
            return;
        };
        let req = MeshShareRequest {
            targets,
            only: Vec::new(),
            owner_key: owner_key.trim().to_string(),
        };
        match client.mesh_share(&req).await {
            Ok(resp) => {
                self.update_snapshot(|s| {
                    s.mesh_last_generated_line = Some(MeshGeneratedLine {
                        title: "24 小时临时分享".to_string(),
                        line: resp.line,
                        is_server_invite: false,
                    });
                });
                tracing::info!(
                    component = "windows_ui",
                    event = "mesh_share_issued",
                    target_count = req.targets.len(),
                    "issued mesh temporary share"
                );
                self.push_log(LogLevel::Info, "mesh", "已生成 24 小时临时分享链接");
                self.cmd_refresh_mesh_status().await;
            }
            Err(err) => {
                let raw_safe = crate::diagnostics::redact_text(&err.to_string());
                let user_msg = format_mesh_api_error(&err, self.current_language());
                tracing::warn!(
                    component = "windows_ui",
                    event = "mesh_share_failed",
                    err = %raw_safe,
                    "failed to issue mesh share"
                );
                self.push_log(
                    LogLevel::Error,
                    "mesh",
                    format!("生成临时分享失败：{user_msg}"),
                );
                self.set_notice(false, format!("生成临时分享失败：{user_msg}"));
            }
        }
    }

    async fn cmd_mesh_change(
        &mut self,
        who: String,
        name: String,
        can: String,
        behind: Vec<String>,
        owner_key: String,
    ) {
        let Some(client) = self.control_client.clone() else {
            self.set_notice(false, "请先启动连接后再修改设备设置");
            return;
        };
        let trimmed_who = who.trim().to_string();
        let trimmed_name = name.trim().to_string();
        let req = MeshChangeRequest {
            who: trimmed_who.clone(),
            name: trimmed_name.clone(),
            can: can.trim().to_string(),
            behind,
            at: Vec::new(),
            only: Vec::new(),
            owner_key: owner_key.trim().to_string(),
        };
        match client.mesh_change(&req).await {
            Ok(()) => {
                tracing::info!(
                    component = "windows_ui",
                    event = "mesh_node_changed",
                    target = %trimmed_who,
                    new_name = %trimmed_name,
                    behind_count = req.behind.len(),
                    "updated mesh node settings"
                );
                if !trimmed_name.is_empty() && trimmed_name != trimmed_who {
                    let old_for_exits = trimmed_who.clone();
                    let new_for_exits = trimmed_name.clone();
                    let exits_changed = self
                        .current_config()
                        .mesh
                        .exits
                        .iter()
                        .any(|e| e.exit_node == old_for_exits || e.via_node == old_for_exits);
                    if exits_changed {
                        let _ = self
                            .mutate_config_and_reload_checked(
                                move |cfg| {
                                    let _ = rename_mesh_exits_for_node(
                                        &mut cfg.mesh.exits,
                                        &old_for_exits,
                                        &new_for_exits,
                                    );
                                },
                                false,
                            )
                            .await;
                    }
                    self.update_snapshot(|s| {
                        s.mesh_last_renamed = Some((trimmed_who.clone(), trimmed_name.clone()));
                    });
                }
                self.push_log(
                    LogLevel::Info,
                    "mesh",
                    format!("已更新设备设置：{trimmed_who}"),
                );
                self.set_notice(true, "已更新设备权限与子网配置");
                self.cmd_refresh_mesh_status().await;
            }
            Err(err) => {
                let raw_safe = crate::diagnostics::redact_text(&err.to_string());
                let user_msg = format_mesh_api_error(&err, self.current_language());
                tracing::warn!(
                    component = "windows_ui",
                    event = "mesh_node_change_failed",
                    target = %trimmed_who,
                    err = %raw_safe,
                    "failed to update mesh node settings"
                );
                self.push_log(
                    LogLevel::Error,
                    "mesh",
                    format!("更新设备设置失败：{user_msg}"),
                );
                self.set_notice(false, format!("更新设备设置失败：{user_msg}"));
            }
        }
    }

    async fn cmd_mesh_revoke(&mut self, who: String, owner_key: String) {
        let Some(client) = self.control_client.clone() else {
            self.set_notice(false, "请先启动连接后再执行吊销");
            return;
        };
        let req = MeshRevokeRequest {
            who: who.trim().to_string(),
            stay: Vec::new(),
            owner_key: owner_key.trim().to_string(),
            dry_run: false,
        };
        match client.mesh_revoke(&req).await {
            Ok(_) => {
                tracing::warn!(
                    component = "windows_ui",
                    event = "mesh_revoked",
                    target = %who,
                    "revoked mesh peer or invitation"
                );
                self.push_log(LogLevel::Warning, "mesh", format!("已吊销访问权限：{who}"));
                self.set_notice(true, format!("已吊销 {who}"));
                self.cmd_refresh_mesh_status().await;
            }
            Err(err) => {
                let raw_safe = crate::diagnostics::redact_text(&err.to_string());
                let user_msg = format_mesh_api_error(&err, self.current_language());
                tracing::warn!(
                    component = "windows_ui",
                    event = "mesh_revoke_failed",
                    target = %who,
                    err = %raw_safe,
                    "failed to revoke mesh peer"
                );
                self.push_log(LogLevel::Error, "mesh", format!("吊销失败：{user_msg}"));
                self.set_notice(false, format!("吊销失败：{user_msg}"));
            }
        }
    }

    async fn cmd_mesh_leave(&mut self, id: Option<String>) {
        let Some(client) = self.control_client.clone() else {
            self.set_notice(false, "核心服务未运行");
            return;
        };
        let req = MeshLeaveRequest {
            id: id.unwrap_or_default(),
        };
        match client.mesh_leave(&req).await {
            Ok(resp) => {
                tracing::info!(
                    component = "windows_ui",
                    event = "mesh_left",
                    network_id = %resp.id,
                    "left mesh instance"
                );
                self.push_log(
                    LogLevel::Info,
                    "mesh",
                    format!("已退出组网实例：{}", resp.id),
                );
                self.cmd_refresh_mesh_status().await;
                let (no_primary, no_shares) = self.snapshot.read().map_or((true, true), |s| {
                    (
                        s.mesh_status.primary.is_none(),
                        s.mesh_status.shares.is_empty(),
                    )
                });
                let has_local = has_persisted_mesh_state(&self.paths.mesh_state_dir());
                self.update_snapshot(|s| s.mesh_has_local_state = has_local);

                if no_primary && no_shares && !has_local {
                    let mut cfg = self.current_config();
                    if cfg.has_nodes() {
                        let _ = self
                            .mutate_config_and_reload_checked(
                                |c| {
                                    c.mesh.exits.clear();
                                    c.mesh.enabled = false;
                                },
                                false,
                            )
                            .await;
                    } else {
                        cfg.mesh.exits.clear();
                        cfg.mesh.enabled = false;
                        let _ = save_config(&self.paths, &cfg);
                        self.update_snapshot(|s| {
                            s.config.mesh.exits.clear();
                            s.config.mesh.enabled = false;
                            s.mesh_has_local_state = false;
                        });
                        self.stop_core_internal(false).await;
                    }
                } else if no_primary && !self.current_config().mesh.exits.is_empty() {
                    let _ = self
                        .mutate_config_and_reload_checked(|c| c.mesh.exits.clear(), false)
                        .await;
                }
                self.set_notice(true, "已退出所选网络");
            }
            Err(err) => {
                let raw_safe = crate::diagnostics::redact_text(&err.to_string());
                let user_msg = format_mesh_api_error(&err, self.current_language());
                tracing::warn!(
                    component = "windows_ui",
                    event = "mesh_leave_failed",
                    err = %raw_safe,
                    "failed to leave mesh instance"
                );
                self.push_log(LogLevel::Error, "mesh", format!("退出网络失败：{user_msg}"));
                self.set_notice(false, format!("退出网络失败：{user_msg}"));
            }
        }
    }

    async fn cmd_mesh_fetch_node_things(&mut self, node_name: String, network: Option<String>) {
        let Some(client) = self.control_client.clone() else {
            return;
        };
        self.update_snapshot(|s| {
            s.mesh_things_loading = Some(node_name.clone());
        });
        match client
            .get_mesh_node_things(&node_name, network.as_deref())
            .await
        {
            Ok(resp) => {
                let count = resp.things.len();
                tracing::info!(
                    component = "windows_ui",
                    event = "mesh_things_queried",
                    node = %node_name,
                    service_count = count,
                    "queried remote mesh node services"
                );
                self.update_snapshot(|s| {
                    s.mesh_things.insert(node_name.clone(), resp.things);
                    s.mesh_things_loading = None;
                });
            }
            Err(err) => {
                let safe = crate::diagnostics::redact_text(&err.to_string());
                tracing::warn!(
                    component = "windows_ui",
                    event = "mesh_things_query_failed",
                    node = %node_name,
                    err = %safe,
                    "failed to query remote mesh node services"
                );
                self.update_snapshot(|s| {
                    s.mesh_things_loading = None;
                });
                self.push_log(
                    LogLevel::Warning,
                    "mesh",
                    format!("查询远端服务清单失败 ({node_name}): {safe}"),
                );
            }
        }
    }

    async fn cmd_add_mesh_exit(&mut self, tag: String, exit_node: String, via_node: String) {
        let clean_tag = tag.trim().to_string();
        let clean_exit = exit_node.trim().to_string();
        let clean_via = via_node.trim().to_string();
        if clean_tag.is_empty() || clean_exit.is_empty() {
            self.set_notice(false, "出口名称与目标设备不能为空");
            return;
        }
        let exit_for_log = clean_exit.clone();
        let via_for_log = clean_via.clone();
        let tag_for_log = clean_tag.clone();
        self.mutate_config_and_reload(move |cfg| {
            cfg.mesh.enabled = true;
            if let Some(existing) = cfg.mesh.exits.iter_mut().find(|e| e.tag == clean_tag) {
                existing.exit_node = clean_exit;
                existing.via_node = clean_via;
                existing.enabled = true;
            } else {
                cfg.mesh.exits.push(MeshExitConfig {
                    tag: clean_tag.clone(),
                    exit_node: clean_exit,
                    via_node: clean_via,
                    enabled: true,
                });
            }
        })
        .await;
        tracing::info!(
            component = "windows_ui",
            event = "mesh_exit_added",
            tag = %tag_for_log,
            exit_node = %exit_for_log,
            via_node = %via_for_log,
            "configured mesh exit outbound"
        );
        self.set_notice(true, "已添加组网出口，可在「策略」页切换使用");
    }

    async fn cmd_remove_mesh_exit(&mut self, tag: String) {
        let clean_tag = tag.trim().to_string();
        let tag_for_log = clean_tag.clone();
        self.mutate_config_and_reload(move |cfg| {
            cfg.mesh.exits.retain(|e| e.tag != clean_tag);
        })
        .await;
        tracing::info!(
            component = "windows_ui",
            event = "mesh_exit_removed",
            tag = %tag_for_log,
            "removed mesh exit outbound"
        );
        self.set_notice(true, "已移除组网出口");
    }

    #[allow(clippy::too_many_lines)]
    async fn cmd_mesh_fetch_remote_state(&mut self, node_name: String, network: Option<String>) {
        let Some(client) = self.control_client.clone() else {
            self.set_notice(false, "请先启动连接后再查看远端状态");
            return;
        };
        let target = node_name.trim().to_string();
        if target.is_empty() {
            return;
        }
        self.update_snapshot(|s| {
            s.mesh_remote_loading = Some(target.clone());
        });
        let (status_res, proxies_res, conns_res) = tokio::join!(
            client.mesh_remote_status(&target, network.as_deref()),
            client.mesh_remote_proxies(&target, network.as_deref()),
            client.mesh_remote_connections(&target, network.as_deref()),
        );
        match status_res {
            Ok(status) => {
                let groups = match proxies_res {
                    Ok(p) if !p.groups.is_empty() => p.groups,
                    _ => status.groups.clone(),
                };
                let active_connections = match conns_res {
                    Ok(c) => c.total_count.max(c.connections.len()),
                    Err(_) => status.active_connections,
                };
                tracing::info!(
                    component = "windows_ui",
                    event = "mesh_remote_queried",
                    node = %target,
                    groups = groups.len(),
                    active_connections = active_connections,
                    "fetched remote mesh peer operational status"
                );
                self.update_snapshot(|s| {
                    s.mesh_remote_loading = None;
                    s.mesh_remote.insert(
                        target.clone(),
                        MeshRemoteNodeSnapshot {
                            status: Some(status),
                            server_summary: None,
                            groups,
                            active_connections,
                            forbidden: false,
                            error: None,
                        },
                    );
                });
            }
            Err(err) if err.is_not_found() => {
                match client
                    .mesh_remote_server_summary(&target, network.as_deref())
                    .await
                {
                    Ok(summary) => {
                        tracing::info!(
                            component = "windows_ui",
                            event = "mesh_remote_server_queried",
                            node = %target,
                            users = summary.users_count,
                            flows = summary.flows_count,
                            "fetched remote tsubasa-tun server summary via /v1/users and /v1/flows"
                        );
                        self.update_snapshot(|s| {
                            s.mesh_remote_loading = None;
                            s.mesh_remote.insert(
                                target.clone(),
                                MeshRemoteNodeSnapshot {
                                    status: None,
                                    server_summary: Some(summary),
                                    groups: Vec::new(),
                                    active_connections: 0,
                                    forbidden: false,
                                    error: None,
                                },
                            );
                        });
                    }
                    Err(srv_err) => {
                        let forbidden = srv_err.is_forbidden();
                        let raw_safe = redact_text(&srv_err.to_string());
                        let user_msg = format_mesh_api_error(&srv_err, self.current_language());
                        tracing::warn!(
                            component = "windows_ui",
                            event = "mesh_remote_query_failed",
                            node = %target,
                            forbidden = forbidden,
                            err = %raw_safe,
                            "failed to fetch remote mesh peer or server summary"
                        );
                        self.update_snapshot(|s| {
                            s.mesh_remote_loading = None;
                            s.mesh_remote.insert(
                                target.clone(),
                                MeshRemoteNodeSnapshot {
                                    status: None,
                                    server_summary: None,
                                    groups: Vec::new(),
                                    active_connections: 0,
                                    forbidden,
                                    error: Some(if forbidden {
                                        "对方未开启远程管理".to_string()
                                    } else {
                                        user_msg
                                    }),
                                },
                            );
                        });
                    }
                }
            }
            Err(err) => {
                let forbidden = err.is_forbidden();
                let raw_safe = redact_text(&err.to_string());
                let user_msg = format_mesh_api_error(&err, self.current_language());
                tracing::warn!(
                    component = "windows_ui",
                    event = "mesh_remote_query_failed",
                    node = %target,
                    forbidden = forbidden,
                    err = %raw_safe,
                    "failed to fetch remote mesh peer status"
                );
                self.update_snapshot(|s| {
                    s.mesh_remote_loading = None;
                    s.mesh_remote.insert(
                        target.clone(),
                        MeshRemoteNodeSnapshot {
                            status: None,
                            server_summary: None,
                            groups: Vec::new(),
                            active_connections: 0,
                            forbidden,
                            error: Some(if forbidden {
                                "对方未开启远程管理".to_string()
                            } else {
                                user_msg
                            }),
                        },
                    );
                });
            }
        }
    }

    async fn cmd_mesh_remote_switch_outbound(
        &mut self,
        node_name: String,
        network: Option<String>,
        group: String,
        target: String,
    ) {
        let Some(client) = self.control_client.clone() else {
            self.set_notice(false, "请先启动连接后再执行远端切换");
            return;
        };
        let req = MeshRemoteSwitchRequest {
            group: group.clone(),
            target: target.clone(),
            prewarm: true,
            force: false,
            timeout_ms: Some(5000),
        };
        match client
            .mesh_remote_switch(&node_name, network.as_deref(), &req)
            .await
        {
            Ok(resp) if resp.switched => {
                tracing::info!(
                    component = "windows_ui",
                    event = "mesh_remote_switch_succeeded",
                    node = %node_name,
                    group = %group,
                    target = %target,
                    confirmed = resp.confirmed,
                    "switched remote mesh peer outbound"
                );
                self.set_notice(true, format!("已将「{node_name}」切换至 {target}"));
                self.cmd_mesh_fetch_remote_state(node_name, network).await;
            }
            Ok(resp) => {
                let reason = redact_text(&resp.reason);
                tracing::warn!(
                    component = "windows_ui",
                    event = "mesh_remote_switch_failed",
                    node = %node_name,
                    group = %group,
                    target = %target,
                    err = %reason,
                    "remote mesh peer outbound switch rejected or rolled back"
                );
                self.set_notice(
                    false,
                    format!("远端切换未生效（已自动保持/回滚）：{reason}"),
                );
            }
            Err(err) => {
                let raw_safe = redact_text(&err.to_string());
                let msg = if err.is_forbidden() {
                    "对方未开启远程管理".to_string()
                } else {
                    format_mesh_api_error(&err, self.current_language())
                };
                tracing::warn!(
                    component = "windows_ui",
                    event = "mesh_remote_switch_failed",
                    node = %node_name,
                    group = %group,
                    target = %target,
                    forbidden = err.is_forbidden(),
                    err = %raw_safe,
                    "remote mesh peer switch request failed"
                );
                self.set_notice(false, format!("远端切换失败：{msg}"));
            }
        }
    }

    async fn cmd_add_lan_device(&mut self, name: String) {
        let trimmed = name.trim().to_string();
        if trimmed.is_empty() || trimmed.chars().any(char::is_control) {
            self.set_notice(false, "设备名称不能为空且不能包含控制字符");
            return;
        }
        let cfg = self.current_config();
        if cfg
            .settings
            .lan_devices
            .iter()
            .any(|d| d.name.eq_ignore_ascii_case(&trimmed))
        {
            self.set_notice(false, format!("局域网设备名称「{trimmed}」已存在"));
            return;
        }
        let created_at = OffsetDateTime::now_utc()
            .format(&Rfc3339)
            .unwrap_or_default();
        let dev = LanDeviceKey::new(&trimmed, created_at);
        let dev_id = dev.id;
        self.mutate_config_and_reload(move |c| {
            c.settings.lan_devices.push(dev);
        })
        .await;
        tracing::info!(
            component = "windows_ui",
            event = "lan_device_created",
            device_id = %dev_id,
            device_name = %trimmed,
            "issued new lan device proxy key"
        );
        self.set_notice(true, format!("已为「{trimmed}」生成局域网访问密钥"));
    }

    async fn cmd_toggle_lan_device(&mut self, id: Uuid, enabled: bool) {
        self.mutate_config_and_reload(move |c| {
            if let Some(dev) = c.settings.lan_devices.iter_mut().find(|d| d.id == id) {
                dev.enabled = enabled;
            }
        })
        .await;
        tracing::info!(
            component = "windows_ui",
            event = "lan_device_toggled",
            device_id = %id,
            enabled = enabled,
            "toggled lan device proxy key"
        );
    }

    async fn cmd_revoke_lan_device(&mut self, id: Uuid) {
        let name = self
            .current_config()
            .settings
            .lan_devices
            .iter()
            .find(|d| d.id == id)
            .map(|d| d.name.clone())
            .unwrap_or_default();
        self.mutate_config_and_reload(move |c| {
            c.settings.lan_devices.retain(|d| d.id != id);
        })
        .await;
        tracing::warn!(
            component = "windows_ui",
            event = "lan_device_revoked",
            device_id = %id,
            device_name = %name,
            "revoked lan device proxy key"
        );
        self.set_notice(true, format!("已吊销局域网设备「{name}」的访问密钥"));
    }

    async fn check_due_subscriptions(&mut self) {
        if self.last_sub_check.elapsed() < Duration::from_secs(300) {
            return;
        }
        self.last_sub_check = Instant::now();
        let now = OffsetDateTime::now_utc();
        let due_ids: Vec<Uuid> = self
            .current_config()
            .subscriptions
            .iter()
            .filter(|s| s.enabled)
            .filter(|s| {
                let Some(interval) = s.cadence.interval_secs() else {
                    return false;
                };
                let Some(last_str) = s.last_updated_rfc3339.as_deref() else {
                    return true;
                };
                let Ok(last_dt) = OffsetDateTime::parse(last_str, &Rfc3339) else {
                    return true;
                };
                let elapsed = (now - last_dt).whole_seconds();
                elapsed >= 0 && elapsed.unsigned_abs() >= interval
            })
            .map(|s| s.id)
            .collect();

        for id in due_ids {
            self.cmd_refresh_subscription(id).await;
        }
    }
}

async fn run_controller_loop(
    endpoint: Endpoint,
    paths: AppPaths,
    snapshot: Arc<RwLock<RuntimeSnapshot>>,
    ui_visible: Arc<AtomicBool>,
    mut cmd_rx: mpsc::UnboundedReceiver<UiCommand>,
) {
    let mut state = ControllerState {
        ipc_config: ClientConfig::new(endpoint).with_io_timeout(Duration::from_secs(5)),
        ipc_session: None,
        paths,
        snapshot,
        ui_visible,
        log_ring: Arc::new(Mutex::new(LogRingBuffer::default())),
        control_client: None,
        bound_core_identity: None,
        streams: None,
        local_helper_child: None,
        last_sub_check: Instant::now(),
        last_disk_check: Instant::now(),
        hidden_since: None,
        probe_epoch: Arc::new(AtomicU64::new(0)),
        delay_epoch: watch::channel(0_u64).0,
        service_running: false,
        link_health: LinkHealthEvaluator::default(),
        last_conn_poll_at: None,
        windivert_warned: false,
    };

    state.refresh_disk_and_service_state().await;
    state.poll_live_state().await;
    if state.current_config().settings.auto_check_updates {
        state.cmd_check_for_updates(false);
    }

    loop {
        let poll_delay = if state.ui_visible.load(Ordering::Relaxed) {
            Duration::from_secs(2)
        } else {
            Duration::from_secs(12)
        };
        tokio::select! {
            maybe_cmd = cmd_rx.recv() => {
                let Some(cmd) = maybe_cmd else {
                    state.cmd_shutdown().await;
                    break;
                };
                if !state.handle_command(cmd).await {
                    break;
                }
            }
            () = tokio::time::sleep(poll_delay) => {
                state.poll_live_state().await;
                state.check_due_subscriptions().await;
            }
        }
    }
}

fn clear_live_session_state(s: &mut RuntimeSnapshot) {
    if let Some(since) = s.connected_since
        && let Some(summary) = LastSessionSummary::capture(
            since.elapsed(),
            local_month_day_time(),
            s.download_total,
            s.upload_total,
            s.peak_connections,
        )
    {
        s.last_session = Some(summary);
    }
    s.peak_connections = 0;
    s.link_health = LinkHealthStatus::Healthy;
    s.display_loss_rate = 0.0;
    s.current_speed = TrafficTick::default();
    s.peak_up_bps = 0;
    s.mesh_status = MeshStatusResponse::default();
    s.mesh_things.clear();
    s.mesh_things_loading = None;
    s.mesh_remote.clear();
    s.mesh_remote_loading = None;
    s.peak_down_bps = 0;
    s.upload_total = 0;
    s.download_total = 0;
    s.connected_since = None;
    s.traffic_history = empty_traffic_history();
    s.connections.clear();
    s.connection_prev_bytes.clear();
    s.connection_poll_elapsed_ms = 0;
    s.control_api_metrics_url = None;
    s.pending_force_switch = None;
    s.telemetry.clear();
}

fn dir_has_entries(path: &std::path::Path) -> bool {
    std::fs::read_dir(path).is_ok_and(|mut entries| entries.next().is_some())
}

#[must_use]
pub fn has_persisted_mesh_state(mesh_state_dir: &std::path::Path) -> bool {
    let primary = mesh_state_dir.join("primary");
    if primary.join("network").is_file() || dir_has_entries(&primary) {
        return true;
    }
    let shares = mesh_state_dir.join("shares");
    if let Ok(entries) = std::fs::read_dir(shares) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_dir() && dir_has_entries(&path) {
                return true;
            }
        }
    }
    false
}

fn local_month_day_time() -> String {
    let now = OffsetDateTime::now_utc();
    let local = time::UtcOffset::current_local_offset().map_or(now, |offset| now.to_offset(offset));
    format!(
        "{}月{}日 {:02}:{:02}",
        u8::from(local.month()),
        local.day(),
        local.hour(),
        local.minute()
    )
}

/// Swaps a rule with its neighbour; out-of-range moves are ignored like the macOS client.
pub fn move_rule(rules: &mut [UserRule], id: Uuid, offset: isize) {
    let Some(idx) = rules.iter().position(|r| r.id == id) else {
        return;
    };
    let Some(target) = idx.checked_add_signed(offset).filter(|t| *t < rules.len()) else {
        return;
    };
    rules.swap(idx, target);
}

/// Replaces a node by id; an empty password keeps the stored credential.
pub fn apply_node_update(nodes: &mut [TsubasaNode], mut node: TsubasaNode) {
    let Some(slot) = nodes.iter_mut().find(|n| n.id == node.id) else {
        return;
    };
    if node.password.trim().is_empty() {
        node.password.clone_from(&slot.password);
    }
    node.subscription_id = slot.subscription_id;
    *slot = node;
}

/// Replaces a node inside `cfg` and migrates `selected_members` / `user_rules` references when
/// the node's effective name changes after deduplication.
pub fn update_node_in_config(cfg: &mut AppConfig, node: TsubasaNode) {
    let node_id = node.id;
    let old_name = cfg
        .nodes
        .iter()
        .find(|n| n.id == node_id)
        .map(|n| n.name.clone());
    apply_node_update(&mut cfg.nodes, node);
    cfg.deduplicate_node_names();
    let new_name = cfg
        .nodes
        .iter()
        .find(|n| n.id == node_id)
        .map(|n| n.name.clone());
    if let (Some(old), Some(new)) = (old_name, new_name)
        && old != new
    {
        for member in cfg.selected_members.values_mut() {
            if *member == old {
                member.clone_from(&new);
            }
        }
        for rule in &mut cfg.user_rules {
            if !rule.reject && rule.outbound == old {
                rule.outbound.clone_from(&new);
            }
        }
        for group in &mut cfg.custom_groups {
            for member in &mut group.outbounds {
                if *member == old {
                    member.clone_from(&new);
                }
            }
            if group.default_member.as_deref() == Some(old.as_str()) {
                group.default_member = Some(new.clone());
            }
        }
    }
}

pub fn update_custom_group_in_config(cfg: &mut AppConfig, updated: CustomGroupConfig) {
    let old_tag = cfg
        .custom_groups
        .iter()
        .find(|g| g.id == updated.id)
        .map(|g| g.tag.clone());
    let new_tag = updated.tag.clone();
    if let Some(slot) = cfg.custom_groups.iter_mut().find(|g| g.id == updated.id) {
        *slot = updated;
    } else {
        return;
    }
    if let Some(old) = old_tag
        && old != new_tag
    {
        if let Some(sel) = cfg.selected_members.remove(&old) {
            cfg.selected_members.insert(new_tag.clone(), sel);
        }
        for member in cfg.selected_members.values_mut() {
            if *member == old {
                member.clone_from(&new_tag);
            }
        }
        for rule in &mut cfg.user_rules {
            if !rule.reject && rule.outbound == old {
                rule.outbound.clone_from(&new_tag);
            }
        }
        for group in &mut cfg.custom_groups {
            for member in &mut group.outbounds {
                if *member == old {
                    member.clone_from(&new_tag);
                }
            }
            if group.default_member.as_deref() == Some(old.as_str()) {
                group.default_member = Some(new_tag.clone());
            }
        }
    }
}

pub fn delete_custom_group_in_config(cfg: &mut AppConfig, group_id: Uuid) {
    let removed_tag = cfg
        .custom_groups
        .iter()
        .find(|g| g.id == group_id)
        .map(|g| g.tag.clone());
    cfg.custom_groups.retain(|g| g.id != group_id);
    if let Some(tag) = removed_tag {
        cfg.selected_members.remove(&tag);
        for group in &mut cfg.custom_groups {
            group.outbounds.retain(|m| m != &tag);
            if group.default_member.as_deref() == Some(tag.as_str()) {
                group.default_member = group.outbounds.first().cloned();
            }
        }
    }
}

fn resolve_url_test_url(cfg: &AppConfig) -> String {
    let trimmed = cfg.settings.url_test_url.trim();
    if trimmed.is_empty() {
        crate::model::DEFAULT_URL_TEST.to_string()
    } else {
        trimmed.to_string()
    }
}

fn advance_delay_epoch(tx: &watch::Sender<u64>) -> u64 {
    let next = (*tx.borrow()).wrapping_add(1);
    // `send_replace` updates the stored epoch even when there are zero active receivers
    // (unlike `send`, which returns Err and discards the new value when receiver_count == 0).
    tx.send_replace(next);
    next
}

async fn wait_epoch_changed(rx: &mut watch::Receiver<u64>, expected: u64) {
    while *rx.borrow() == expected {
        if rx.changed().await.is_err() {
            return;
        }
    }
}

struct TestingNodesGuard {
    snap: Arc<RwLock<RuntimeSnapshot>>,
    names: Vec<String>,
    epoch_rx: watch::Receiver<u64>,
    expected_epoch: u64,
    armed: bool,
}

impl TestingNodesGuard {
    const fn new(
        snap: Arc<RwLock<RuntimeSnapshot>>,
        names: Vec<String>,
        epoch_rx: watch::Receiver<u64>,
        expected_epoch: u64,
    ) -> Self {
        Self {
            snap,
            names,
            epoch_rx,
            expected_epoch,
            armed: true,
        }
    }

    const fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for TestingNodesGuard {
    fn drop(&mut self) {
        if !self.armed || *self.epoch_rx.borrow() != self.expected_epoch {
            return;
        }
        if let Ok(mut guard) = self.snap.write() {
            let mut removed = false;
            for name in &self.names {
                removed |= guard.testing_nodes.remove(name);
            }
            if removed {
                guard.revision = guard.revision.wrapping_add(1);
            }
        }
    }
}

struct AbortOnDrop<T>(Option<tokio::task::JoinHandle<T>>);

impl<T> Drop for AbortOnDrop<T> {
    fn drop(&mut self) {
        if let Some(handle) = self.0.take() {
            handle.abort();
        }
    }
}

fn apply_node_delay_update(guard: &mut RuntimeSnapshot, name: String, delay: Option<u16>) {
    for g in &mut guard.groups {
        if let Some(ms) = delay {
            if g.all.iter().any(|m| m == &name) {
                g.delays.insert(name.clone(), ms);
            }
        } else {
            g.delays.remove(&name);
        }
    }
    guard.node_delays.insert(name, delay);
}

#[allow(clippy::too_many_arguments)]
async fn run_delay_probe_with_timeout(
    client_opt: Option<ControlApiClient>,
    cfg: &AppConfig,
    names: &[String],
    url: &str,
    epoch_rx: watch::Receiver<u64>,
    expected_epoch: u64,
    total_timeout: Duration,
    timeout_msg: &str,
) -> Option<Result<BTreeMap<String, Option<u16>>, String>> {
    let mode = if client_opt.is_some() {
        "online"
    } else {
        "offline"
    };
    let started = Instant::now();
    tracing::info!(
        event = "delay_probe_started",
        mode,
        epoch = expected_epoch,
        node_count = names.len(),
        url = %url,
        "starting node delay probe"
    );

    let outcome = if let Some(client) = client_opt {
        let mut cancel_rx = epoch_rx;
        tokio::select! {
            () = wait_epoch_changed(&mut cancel_rx, expected_epoch) => None,
            timed = tokio::time::timeout(
                total_timeout,
                client.test_nodes_concurrently(names, url, 5000),
            ) => Some(timed.map_err(|_| timeout_msg.to_string())),
        }
    } else {
        // Directly await offline probe so cancellation/timeout stays inside the
        // helper and always runs ordered child kill, stderr abort, and temp cleanup.
        Some(
            run_ephemeral_delay_probe(cfg, names, url, epoch_rx, expected_epoch, total_timeout)
                .await,
        )
    };

    match &outcome {
        None => tracing::info!(
            event = "delay_probe_cancelled",
            mode,
            epoch = expected_epoch,
            elapsed_ms = started.elapsed().as_millis(),
            "delay probe cancelled by epoch change"
        ),
        Some(Ok(results)) => {
            let ok_count = results.values().filter(|v| v.is_some()).count();
            tracing::info!(
                event = "delay_probe_finished",
                mode,
                epoch = expected_epoch,
                ok_count,
                total = names.len(),
                elapsed_ms = started.elapsed().as_millis(),
                "delay probe finished"
            );
        }
        Some(Err(err)) => tracing::warn!(
            event = "delay_probe_failed",
            mode,
            epoch = expected_epoch,
            elapsed_ms = started.elapsed().as_millis(),
            error = %err,
            "delay probe failed"
        ),
    }

    outcome
}

static EPHEMERAL_PROBE_LOCK: std::sync::OnceLock<tokio::sync::Mutex<()>> =
    std::sync::OnceLock::new();

#[allow(clippy::too_many_lines)]
async fn run_ephemeral_delay_probe(
    cfg: &AppConfig,
    names: &[String],
    url: &str,
    mut epoch_rx: watch::Receiver<u64>,
    expected_epoch: u64,
    total_timeout: Duration,
) -> Result<BTreeMap<String, Option<u16>>, String> {
    use std::io::Write as _;
    use tokio::io::AsyncReadExt as _;

    // Serialize ephemeral tsubasax-core processes so rapid offline single-node clicks
    // do not spawn overlapping cores or contend on ports.
    let lock = EPHEMERAL_PROBE_LOCK.get_or_init(|| tokio::sync::Mutex::new(()));
    let _probe_guard = tokio::select! {
        guard = lock.lock() => guard,
        () = wait_epoch_changed(&mut epoch_rx, expected_epoch) => return Ok(BTreeMap::new()),
    };
    if *epoch_rx.borrow() != expected_epoch {
        return Ok(BTreeMap::new());
    }

    // Start the probe budget after acquiring the lock so queued single-node probes
    // do not expire while waiting behind an earlier offline probe.
    let total_deadline = tokio::time::Instant::now() + total_timeout;

    let core_bin = discover_sibling_binary("tsubasax-core")
        .ok_or_else(|| "未找到 tsubasax-core，无法执行离线测速".to_string())?;
    let listener = std::net::TcpListener::bind("127.0.0.1:0")
        .map_err(|err| format!("分配临时测速端口失败: {err}"))?;
    let control_addr = listener
        .local_addr()
        .map_err(|err| format!("读取临时端口失败: {err}"))?
        .to_string();
    drop(listener);

    let bearer_token = Uuid::new_v4().simple().to_string();
    let profile_json = tokio::select! {
        () = wait_epoch_changed(&mut epoch_rx, expected_epoch) => return Ok(BTreeMap::new()),
        timed = tokio::time::timeout_at(
            total_deadline,
            build_delay_probe_json_prefer_ssot_async(
                cfg,
                names,
                &control_addr,
                &bearer_token,
                Some(core_bin.as_path()),
            ),
        ) => {
            match timed {
                Ok(res) => res?,
                Err(_) => return Err("生成离线测速配置超时，请稍后重试".to_string()),
            }
        }
    };
    if *epoch_rx.borrow() != expected_epoch {
        return Ok(BTreeMap::new());
    }

    let mut temp_cfg =
        tempfile::NamedTempFile::new().map_err(|err| format!("创建临时测速配置失败: {err}"))?;
    temp_cfg
        .write_all(profile_json.as_bytes())
        .and_then(|()| temp_cfg.flush())
        .map_err(|err| format!("写入临时测速配置失败: {err}"))?;
    // Close the write handle before spawning tsubasax-core on Windows while retaining
    // automatic deletion on drop via TempPath.
    let temp_path = temp_cfg.into_temp_path();

    let mut cmd = tokio::process::Command::new(&core_bin);
    cmd.arg("run")
        .arg("-c")
        .arg(&temp_path)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true);
    #[cfg(windows)]
    {
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }

    let mut child = cmd
        .spawn()
        .map_err(|err| format!("启动临时测速核心失败: {err}"))?;
    // Continuously drain stderr into a bounded buffer so Windows's 4 KiB pipe buffer
    // can never block tsubasax-core while running delay probes.
    let mut stderr_task = AbortOnDrop(child.stderr.take().map(|mut stderr| {
        tokio::spawn(async move {
            let mut captured = Vec::with_capacity(2048);
            let mut buf = [0_u8; 1024];
            loop {
                match stderr.read(&mut buf).await {
                    Ok(0) | Err(_) => break,
                    Ok(n) => {
                        if captured.len() < 4096 {
                            let take = n.min(4096 - captured.len());
                            captured.extend_from_slice(&buf[..take]);
                        }
                    }
                }
            }
            captured
        })
    }));

    let client = ControlApiClient::from_addr_and_token(&control_addr, &bearer_token)
        .map_err(|err| err.to_string())?;

    let ready_deadline = total_deadline.min(tokio::time::Instant::now() + Duration::from_secs(3));
    let mut ready = false;
    let mut exited_early: Option<Option<i32>> = None;
    while tokio::time::Instant::now() < ready_deadline {
        if *epoch_rx.borrow() != expected_epoch {
            break;
        }
        if let Ok(Some(status)) = child.try_wait() {
            exited_early = Some(status.code());
            break;
        }
        let check = tokio::select! {
            res = tokio::time::timeout_at(ready_deadline, client.get_groups()) => Some(res),
            () = wait_epoch_changed(&mut epoch_rx, expected_epoch) => None,
        };
        let Some(res) = check else {
            break;
        };
        if matches!(res, Ok(Ok(_))) {
            ready = true;
            break;
        }
        tokio::select! {
            () = tokio::time::sleep(Duration::from_millis(80)) => {}
            () = wait_epoch_changed(&mut epoch_rx, expected_epoch) => break,
        }
    }

    let outcome = if *epoch_rx.borrow() != expected_epoch {
        Ok(BTreeMap::new())
    } else if ready {
        tokio::select! {
            timed = tokio::time::timeout_at(
                total_deadline,
                client.test_nodes_concurrently(names, url, 5000),
            ) => {
                timed.map_err(|_| "离线测速超时，请稍后重试".to_string())
            }
            () = wait_epoch_changed(&mut epoch_rx, expected_epoch) => Ok(BTreeMap::new()),
        }
    } else if let Some(code) = exited_early {
        let err_buf = if let Some(handle) = stderr_task.0.as_mut() {
            tokio::time::timeout(Duration::from_millis(200), handle)
                .await
                .ok()
                .and_then(Result::ok)
                .unwrap_or_default()
        } else {
            Vec::new()
        };
        let detail = String::from_utf8_lossy(&err_buf);
        let detail_trimmed = detail.trim();
        tracing::warn!(
            event = "ephemeral_delay_core_exited",
            exit_code = ?code,
            stderr = %crate::diagnostics::redact_text(detail_trimmed),
            "ephemeral tsubasax-core exited before ready"
        );
        Err(format!("临时测速核心提前退出 (exit={code:?})"))
    } else {
        tracing::warn!(
            event = "ephemeral_delay_core_timeout",
            control_addr = %control_addr,
            "ephemeral tsubasax-core readiness timed out"
        );
        Err("临时测速核心启动超时".to_string())
    };

    let _ = child.start_kill();
    let _ = tokio::time::timeout(Duration::from_secs(2), child.wait()).await;
    drop(stderr_task);
    drop(temp_path);
    outcome
}

fn relabel_traffic_history(history: &mut VecDeque<TrafficSample>) {
    let len = history.len();
    for (idx, sample) in history.iter_mut().enumerate() {
        let ago = len.saturating_sub(idx + 1);
        sample.label = if ago == 0 {
            "现在".to_string()
        } else {
            format!("-{ago}s")
        };
    }
}

/// Hydrates the 60-second traffic ring from Core's `/tsubasax/traffic-history` response,
/// left-padding with zero samples when fewer than 60 completed buckets exist, and returns
/// `(peak_up_bps, peak_down_bps)` observed across the hydrated samples.
pub fn backfill_traffic_history(
    history: &mut VecDeque<TrafficSample>,
    snapshot: &crate::control_api::TrafficHistoryResponse,
) -> (u64, u64) {
    let total = snapshot.sample_count();
    if total == 0 {
        return (0, 0);
    }
    let take = total.min(TRAFFIC_HISTORY_LEN);
    let start = total - take;
    let pad = TRAFFIC_HISTORY_LEN - take;

    history.clear();
    history.reserve(TRAFFIC_HISTORY_LEN);
    for _ in 0..pad {
        history.push_back(TrafficSample {
            label: String::new(),
            up_bps: 0,
            down_bps: 0,
        });
    }
    let mut peak_up = 0_u64;
    let mut peak_down = 0_u64;
    for i in start..total {
        let up = u64::try_from(snapshot.up[i]).unwrap_or(0);
        let down = u64::try_from(snapshot.down[i]).unwrap_or(0);
        peak_up = peak_up.max(up);
        peak_down = peak_down.max(down);
        history.push_back(TrafficSample {
            label: String::new(),
            up_bps: up,
            down_bps: down,
        });
    }
    relabel_traffic_history(history);
    (peak_up, peak_down)
}

fn empty_traffic_history() -> VecDeque<TrafficSample> {
    let mut history = VecDeque::with_capacity(TRAFFIC_HISTORY_LEN);
    for _ in 0..TRAFFIC_HISTORY_LEN {
        history.push_back(TrafficSample {
            label: String::new(),
            up_bps: 0,
            down_bps: 0,
        });
    }
    relabel_traffic_history(&mut history);
    history
}

fn build_ipc_inbound(cfg: &AppConfig) -> InboundMode {
    match cfg.settings.inbound_mode {
        UiInboundMode::SystemProxy => InboundMode::SystemProxy {
            listen_addr: format!("127.0.0.1:{}", cfg.settings.mixed_port),
            bypass_list: cfg.settings.system_proxy_bypass.clone(),
        },
        UiInboundMode::Tun => InboundMode::Tun {
            interface_name: cfg.settings.tun.interface_name.clone(),
            mtu: u16::try_from(cfg.settings.tun.mtu).unwrap_or(1500),
            strict_route: cfg.settings.tun.strict_route,
            ipv6: cfg.settings.dns.enable_ipv6,
        },
    }
}

#[must_use]
pub fn discover_sibling_binary(base_name: &str) -> Option<PathBuf> {
    let file_name = if cfg!(windows) {
        format!("{base_name}.exe")
    } else {
        base_name.to_string()
    };
    let exe = std::env::current_exe().ok()?;
    let dir = exe.parent()?;
    let direct = dir.join(&file_name);
    if direct.is_file() {
        return Some(direct);
    }
    None
}

fn is_recoverable_stale_ipc_error(err: &tsubasax_ipc::IpcError, had_cached_session: bool) -> bool {
    match err {
        tsubasax_ipc::IpcError::Io(_)
        | tsubasax_ipc::IpcError::ConnectionClosed
        | tsubasax_ipc::IpcError::TruncatedFrame => true,
        tsubasax_ipc::IpcError::Timeout => had_cached_session,
        _ => false,
    }
}

fn is_core_already_stopped_protocol_error(err: &tsubasax_ipc::ProtocolError) -> bool {
    err.code == tsubasax_ipc::ErrorCode::InvalidState
        && err.message.to_ascii_lowercase().contains("already stopped")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recoverable_stale_ipc_error_excludes_protocol_failures() {
        assert!(is_recoverable_stale_ipc_error(
            &tsubasax_ipc::IpcError::ConnectionClosed,
            false
        ));
        assert!(is_recoverable_stale_ipc_error(
            &tsubasax_ipc::IpcError::Timeout,
            true
        ));
        assert!(!is_recoverable_stale_ipc_error(
            &tsubasax_ipc::IpcError::Timeout,
            false
        ));
        assert!(is_recoverable_stale_ipc_error(
            &tsubasax_ipc::IpcError::TruncatedFrame,
            false
        ));
        assert!(is_recoverable_stale_ipc_error(
            &tsubasax_ipc::IpcError::Io(std::io::Error::new(
                std::io::ErrorKind::BrokenPipe,
                "pipe ended"
            )),
            false
        ));
        assert!(!is_recoverable_stale_ipc_error(
            &tsubasax_ipc::IpcError::InvalidPayload("bad config".to_string()),
            true
        ));
    }

    #[tokio::test]
    async fn advance_delay_epoch_updates_stored_value_with_zero_receivers() {
        let tx = watch::channel(0_u64).0;
        let epoch1 = advance_delay_epoch(&tx);
        assert_eq!(epoch1, 1);

        let mut rx = tx.subscribe();
        assert_eq!(*rx.borrow(), epoch1);

        let still_pending = tokio::time::timeout(
            Duration::from_millis(30),
            wait_epoch_changed(&mut rx, epoch1),
        )
        .await;
        assert!(
            still_pending.is_err(),
            "wait_epoch_changed must remain pending until epoch actually advances"
        );

        let epoch2 = advance_delay_epoch(&tx);
        assert_eq!(epoch2, 2);
        let cancelled = tokio::time::timeout(
            Duration::from_millis(100),
            wait_epoch_changed(&mut rx, epoch1),
        )
        .await;
        assert!(
            cancelled.is_ok(),
            "wait_epoch_changed must wake immediately when epoch advances"
        );
    }
}
