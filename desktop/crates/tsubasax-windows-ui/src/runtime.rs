use std::collections::{BTreeMap, BTreeSet, VecDeque};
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
    DnsDecisionsSnapshot, GroupInfo, OutboundTelemetry, RuleTryResult, RulesetSyncPayload,
    RulesetUpdateOutcome, RulesetsSnapshot, SubscriptionFetchOutcome, TrafficTick,
    fetch_subscription,
};
use crate::core_ssot::{
    BackupImportMode, ConfigBackup, CoreSsotClient, apply_backup_to_app_config,
    build_delay_probe_json_prefer_ssot_async, build_profile_json_prefer_ssot,
};
use crate::diagnostics::{
    LogEntry, LogLevel, LogRingBuffer, enforce_log_retention, export_redacted_bundle,
};
use crate::ipc_bridge::{
    UI_CLIENT_NAME, UI_CLIENT_VERSION, UiConnectionState, format_status_summary,
};
use crate::model::{
    AppConfig, AppSettings, CustomGroupConfig, CustomRuleSetConfig, GROUP_DEFAULT,
    SubscriptionSource, SubscriptionUserInfo, TsubasaNode, UiInboundMode, UiOutboundMode, UserRule,
};
use crate::presentation::{
    LastSessionSummary, LinkHealthEvaluator, LinkHealthStatus, SUB_OUTBOUND_SUFFIX_ANYTLS,
    normalize_logical_node_tag, resolve_leaf_outbound, resolve_raw_leaf_outbound,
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

#[derive(Debug, Clone)]
pub struct TrafficSample {
    pub label: String,
    pub up_kbps: f64,
    pub down_kbps: f64,
}

#[derive(Debug, Clone)]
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
    pub logs: Vec<LogEntry>,
    pub log_dir_bytes: u64,
    pub ruleset_dir_bytes: u64,
    pub peak_connections: usize,
    pub last_session: Option<LastSessionSummary>,
    pub link_health: LinkHealthStatus,
    pub display_loss_rate: f64,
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
            logs: Vec::new(),
            log_dir_bytes: 0,
            ruleset_dir_bytes: 0,
            peak_connections: 0,
            last_session: None,
            link_health: LinkHealthStatus::Healthy,
            display_loss_rate: 0.0,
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
    DisconnectAllConnections,
    RepairNetwork,
    InstallHelperService {
        switch_to_tun: bool,
    },
    UninstallHelperService,
    ClearLogs,
    ExportDiagnostics(PathBuf),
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
        if let Ok(status) = self.ipc_get_status().await {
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
                    self.control_client = Some(client.clone());
                    self.bound_core_identity = Some(new_identity);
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
            loop {
                if *cancel_rx_traffic.borrow() {
                    break;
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
                                #[allow(clippy::cast_precision_loss)]
                                guard.traffic_history.push_back(TrafficSample {
                                    label: String::new(),
                                    up_kbps: tick.up as f64 / 1024.0,
                                    down_kbps: tick.down as f64 / 1024.0,
                                });
                                let len = guard.traffic_history.len();
                                for (idx, sample) in guard.traffic_history.iter_mut().enumerate() {
                                    let ago = len.saturating_sub(idx + 1);
                                    sample.label = if ago == 0 {
                                        "现在".to_string()
                                    } else {
                                        format!("-{ago}s")
                                    };
                                }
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

        let (groups_res, telemetry_res, rulesets_res, conns_res) = tokio::join!(
            client.get_groups(),
            client.get_tsubasa_telemetry(None),
            client.get_rulesets(),
            client.get_connections(),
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
                s.upload_total = conns.upload_total;
                s.download_total = conns.download_total;
                s.connections = conns.connections;
                s.peak_connections = s.peak_connections.max(s.connections.len());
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
        let res = tokio::task::spawn_blocking(move || {
            let log_b = dir_size_bytes(&log_dir);
            let rs_b = dir_size_bytes(&rs_dir);
            #[cfg(target_os = "windows")]
            let svc_running = crate::platform_win::is_helper_service_running();
            #[cfg(not(target_os = "windows"))]
            let svc_running = false;
            (log_b, rs_b, svc_running)
        })
        .await;

        if let Ok((log_b, rs_b, svc_running)) = res {
            self.service_running = svc_running;
            self.update_snapshot(|s| {
                s.log_dir_bytes = log_b;
                s.ruleset_dir_bytes = rs_b;
                s.helper_service_running = svc_running;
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
                self.cmd_select_group_member(group, member).await;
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
                self.push_log(LogLevel::Error, "storage", format!("保存配置失败: {err}"));
                self.set_notice(false, format!("保存配置失败: {err}"));
                return;
            }
        };
        if let Err(err) = save_config(&self.paths, &cfg) {
            self.push_log(LogLevel::Error, "storage", format!("保存配置失败: {err}"));
            self.set_notice(false, format!("保存配置失败: {err}"));
            return;
        }
        self.update_snapshot(|s| s.config = cfg);
        if disabled_rules > 0 {
            let msg = format!("已自动禁用 {disabled_rules} 条引用已移除节点的自定义规则");
            self.push_log(LogLevel::Warning, "rules", msg.clone());
            self.set_notice(true, msg);
        }

        let profile_changed = prev_rendered.as_deref() != Some(next_rendered.as_str());
        let inbound_changed = prev_inbound != next_inbound;
        if !profile_changed && !inbound_changed {
            return;
        }

        let mut written_profile: Option<PathBuf> = None;
        if profile_changed {
            self.invalidate_delay_tests();
            match self.write_rendered_profile(&next_rendered) {
                Ok(path) => written_profile = Some(path),
                Err(err) => {
                    self.push_log(
                        LogLevel::Error,
                        "storage",
                        format!("写入核心配置失败: {err}"),
                    );
                    self.set_notice(false, format!("写入核心配置失败: {err}"));
                    return;
                }
            }
        }

        let running = self.snapshot.read().is_ok_and(|g| g.proxy_running);
        if !running {
            return;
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
                    self.push_log(
                        LogLevel::Warning,
                        "inbound",
                        format!("同步入站参数失败: {err}"),
                    );
                    self.set_notice(false, format!("同步网络设置失败: {err}"));
                    return;
                }
            }
        }

        if let Some(profile_path) = written_profile {
            self.reload_rendered_profile(profile_path).await;
        } else {
            self.poll_live_state().await;
        }
    }

    async fn reload_rendered_profile(&mut self, profile_path: PathBuf) {
        let running = self.snapshot.read().is_ok_and(|g| g.proxy_running);
        if !running {
            return;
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
            }
            Err(err) => {
                self.drop_ipc_session();
                self.push_log(
                    LogLevel::Warning,
                    "core",
                    format!("重载核心配置失败: {err}"),
                );
                self.set_notice(false, format!("重载配置失败: {err}"));
            }
        }
    }

    async fn cmd_start_proxy(&mut self) {
        self.invalidate_delay_tests();
        self.set_busy(Some("正在启动代理核心..."));
        let cfg = self.current_config();
        let profile_path = match self.persist_and_render_profile(&cfg) {
            Ok(p) => p,
            Err(err) => {
                self.push_log(LogLevel::Error, "profile", format!("配置渲染失败: {err}"));
                self.set_notice(false, format!("配置生成失败: {err}"));
                self.set_busy(None);
                return;
            }
        };
        if let Err(err) = self.ensure_helper_available().await {
            self.push_log(LogLevel::Error, "helper", err.clone());
            self.set_notice(false, err);
            self.set_busy(None);
            return;
        }
        let inbound = build_ipc_inbound(&cfg);
        let outbound: OutboundMode = cfg.settings.outbound_mode.into();
        let path_str = profile_path.to_string_lossy().into_owned();
        let res = match self.ensure_ipc_session().await {
            Ok(client) => match client
                .start_core(path_str, None, None, inbound, outbound)
                .await
            {
                Ok(_) => client.get_status().await,
                Err(err) => Err(err),
            },
            Err(err) => Err(err),
        };
        match res {
            Ok(status) => {
                self.invalidate_control_client();
                self.apply_helper_status(status).await;
                self.push_log(LogLevel::Info, "core", "代理核心已启动");
                self.set_notice(true, "代理已开启");
                self.poll_live_state().await;
            }
            Err(err) => {
                self.drop_ipc_session();
                self.push_log(LogLevel::Error, "core", format!("启动代理失败: {err}"));
                self.set_notice(false, format!("启动失败: {err}"));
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

    async fn cmd_select_group_member(&mut self, group: String, member: String) {
        if let Some(client) = self.control_client.clone()
            && let Err(err) = client.select_group_member(&group, &member).await
        {
            if err.is_unauthorized() {
                self.invalidate_control_client();
            }
            self.push_log(LogLevel::Error, "group", format!("策略组切换失败: {err}"));
            self.set_notice(false, format!("切换失败: {err}"));
            return;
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
    s.peak_down_bps = 0;
    s.upload_total = 0;
    s.download_total = 0;
    s.connected_since = None;
    s.traffic_history = empty_traffic_history();
    s.connections.clear();
    s.telemetry.clear();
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

fn empty_traffic_history() -> VecDeque<TrafficSample> {
    let mut history = VecDeque::with_capacity(TRAFFIC_HISTORY_LEN);
    for i in 0..TRAFFIC_HISTORY_LEN {
        let ago = TRAFFIC_HISTORY_LEN.saturating_sub(i + 1);
        history.push_back(TrafficSample {
            label: if ago == 0 {
                "现在".to_string()
            } else {
                format!("-{ago}s")
            },
            up_kbps: 0.0,
            down_kbps: 0.0,
        });
    }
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

#[cfg(test)]
mod tests {
    use super::*;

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
