use std::fs;
use std::net::{IpAddr, SocketAddr};
use std::path::{Path, PathBuf};
#[cfg(windows)]
use std::sync::atomic::AtomicU32;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex as StdMutex};
use std::time::Duration;

use tokio::sync::{oneshot, watch};
use tsubasax_helper::core_supervisor::BoxFuture;
use tsubasax_helper::{
    BackoffPolicy, BinaryVerifier, CoreExitStatus, CoreLaunchSpec, CoreSupervisorBackend,
    HelperConfig, HelperError, HelperRuntime, HostEvent, ManagedCoreProcess, PathPolicy,
    PersistedNetworkSnapshot, PlatformBackends, PortAllocator, PortExclusionProvider, PortProbe,
    PortRange, ProcessInspector, RuntimeConfig, RuntimeIpcAdapter, SNAPSHOT_SCHEMA_VERSION,
    SnapshotStore, SpawnedCore, SystemProxyBackend, SystemProxySnapshot, TunNetworkBackend,
    TunNetworkSnapshot, TunPrepareSpec, TunRollbackReport, UiCrashPolicy, UserContext, bind_server,
};
use tsubasax_ipc::{
    ClientConfig, CoreState, Endpoint, ErrorCode, InboundMode, IpcClient, IpcError, OutboundMode,
    ProtocolError, RecoveryItem,
};
use tsubasax_logging::Secret;

#[derive(Default)]
struct FakeNetworkState {
    events: Vec<String>,
    applied_proxy_addr: Option<String>,
    proxy_restores: u32,
    proxy_blind_clears: u32,
    tun_prepares: u32,
    tun_rollbacks: u32,
    fail_next_tun_prepare: bool,
    fail_next_proxy_restore: bool,
}

struct FakeProxyBackend(Arc<StdMutex<FakeNetworkState>>);

impl SystemProxyBackend for FakeProxyBackend {
    fn capture(&self, user: &UserContext) -> Result<SystemProxySnapshot, HelperError> {
        let mut st = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        st.events.push("proxy.capture".to_string());
        Ok(SystemProxySnapshot {
            captured: true,
            platform: "test".to_string(),
            user_sid: user.user_sid.clone(),
            proxy_enable: Some(0),
            ..SystemProxySnapshot::default()
        })
    }

    fn apply(
        &self,
        listen_addr: &str,
        _bypass_list: &[String],
        _user: &UserContext,
    ) -> Result<(), HelperError> {
        let mut st = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        st.applied_proxy_addr = Some(listen_addr.to_string());
        st.events.push(format!("proxy.apply:{listen_addr}"));
        Ok(())
    }

    fn restore(&self, _snapshot: &SystemProxySnapshot) -> Result<(), HelperError> {
        let mut st = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if st.fail_next_proxy_restore {
            st.fail_next_proxy_restore = false;
            return Err(HelperError::Network(
                "injected proxy restore error".to_string(),
            ));
        }
        st.applied_proxy_addr = None;
        st.proxy_restores += 1;
        st.events.push("proxy.restore".to_string());
        Ok(())
    }

    fn clear_blind(&self, _user: &UserContext) -> Result<(), HelperError> {
        let mut st = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        st.applied_proxy_addr = None;
        st.proxy_blind_clears += 1;
        st.events.push("proxy.clear_blind".to_string());
        Ok(())
    }
}

struct FakeTunBackend(Arc<StdMutex<FakeNetworkState>>);

impl TunNetworkBackend for FakeTunBackend {
    fn capture(&self) -> Result<TunNetworkSnapshot, HelperError> {
        let mut st = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        st.events.push("tun.capture".to_string());
        Ok(TunNetworkSnapshot {
            has_dns: true,
            has_routes: true,
            default_gateway: Some("192.168.1.1".to_string()),
            firewall_rule_names: vec!["TsubasaX-Helper-Core-In".to_string()],
            ..TunNetworkSnapshot::default()
        })
    }

    fn prepare(&self, spec: &TunPrepareSpec) -> Result<Vec<String>, HelperError> {
        let mut st = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if st.fail_next_tun_prepare {
            st.fail_next_tun_prepare = false;
            return Err(HelperError::Network(
                "injected tun prepare failure".to_string(),
            ));
        }
        st.tun_prepares += 1;
        st.events
            .push(format!("tun.prepare:{}", spec.interface_name));
        Ok(vec![
            "TsubasaX-Helper-Core-In".to_string(),
            "TsubasaX-Helper-Core-Out".to_string(),
        ])
    }

    fn rollback(
        &self,
        snapshot: Option<&TunNetworkSnapshot>,
        force: bool,
    ) -> Result<TunRollbackReport, HelperError> {
        let mut st = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        st.tun_rollbacks += 1;
        let kind = if snapshot.is_some() { "snap" } else { "blind" };
        st.events.push(format!("tun.rollback:{kind}:force={force}"));
        Ok(TunRollbackReport {
            restored_dns: true,
            restored_routes: true,
            removed_firewall: true,
            removed_tun: true,
            warnings: Vec::new(),
        })
    }
}

struct FakeInspectorState {
    alive_pids: Vec<u32>,
    binary_names: std::collections::HashMap<u32, String>,
    terminated_pids: Vec<u32>,
}

struct FakeInspector(Arc<StdMutex<FakeInspectorState>>);

impl ProcessInspector for FakeInspector {
    fn is_process_alive(&self, pid: u32) -> bool {
        let st = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        st.alive_pids.contains(&pid)
    }

    fn matches_binary_name(&self, pid: u32, expected_name: &str) -> bool {
        let st = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        st.binary_names
            .get(&pid)
            .is_some_and(|name| name.eq_ignore_ascii_case(expected_name))
    }

    fn terminate_process(&self, pid: u32) -> Result<(), HelperError> {
        let mut st = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        st.terminated_pids.push(pid);
        st.alive_pids.retain(|&p| p != pid);
        Ok(())
    }
}

struct FakeCoreState {
    spawn_count: u32,
    check_count: u32,
    patched_modes: Vec<OutboundMode>,
    last_rendered_config: Option<PathBuf>,
    exit_triggers: Vec<oneshot::Sender<CoreExitStatus>>,
    fail_next_ready: bool,
    next_pid: u32,
    events: Arc<StdMutex<FakeNetworkState>>,
}

struct FakeManagedProc {
    pid: u32,
    stopped: AtomicBool,
}

impl ManagedCoreProcess for FakeManagedProc {
    fn pid(&self) -> Option<u32> {
        Some(self.pid)
    }

    fn stop(&self, _graceful_timeout: Duration) -> BoxFuture<'_, Result<(), HelperError>> {
        self.stopped.store(true, Ordering::SeqCst);
        Box::pin(async { Ok(()) })
    }
}

struct FakeCoreBackend(Arc<StdMutex<FakeCoreState>>);

impl CoreSupervisorBackend for FakeCoreBackend {
    fn check_config<'a>(
        &'a self,
        _spec: &'a CoreLaunchSpec,
    ) -> BoxFuture<'a, Result<(), HelperError>> {
        let mut st = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        st.check_count += 1;
        Box::pin(async { Ok(()) })
    }

    fn spawn<'a>(
        &'a self,
        spec: &'a CoreLaunchSpec,
    ) -> BoxFuture<'a, Result<SpawnedCore, HelperError>> {
        let mut st = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        st.spawn_count += 1;
        st.next_pid += 1;
        let pid = st.next_pid;
        st.last_rendered_config = Some(spec.config_path.clone());
        {
            let mut net = st
                .events
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            net.events.push(format!("core.spawn:{pid}"));
        }
        let (tx, rx) = oneshot::channel();
        st.exit_triggers.push(tx);
        Box::pin(async move {
            Ok(SpawnedCore {
                process: Box::new(FakeManagedProc {
                    pid,
                    stopped: AtomicBool::new(false),
                }),
                exit_rx: rx,
            })
        })
    }

    fn wait_ready<'a>(
        &'a self,
        _addr: SocketAddr,
        _token: &'a Secret<String>,
        _timeout: Duration,
    ) -> BoxFuture<'a, Result<(), HelperError>> {
        let fail = {
            let mut st = self
                .0
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let fail = st.fail_next_ready;
            st.fail_next_ready = false;
            if !fail {
                let mut net = st
                    .events
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                net.events.push("core.ready".to_string());
            }
            fail
        };
        Box::pin(async move {
            if fail {
                Err(HelperError::Timeout(
                    "injected wait_ready timeout".to_string(),
                ))
            } else {
                Ok(())
            }
        })
    }

    fn set_outbound_mode<'a>(
        &'a self,
        _addr: SocketAddr,
        _token: &'a Secret<String>,
        mode: OutboundMode,
    ) -> BoxFuture<'a, Result<(), HelperError>> {
        let mut st = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        st.patched_modes.push(mode);
        Box::pin(async { Ok(()) })
    }
}

struct AllowAllBinaryVerifier;
impl BinaryVerifier for AllowAllBinaryVerifier {
    fn verify(&self, _canonical_binary: &Path) -> Result<(), HelperError> {
        Ok(())
    }
}

struct StaticExclusions {
    tcp: Vec<PortRange>,
    udp: Vec<PortRange>,
}

impl PortExclusionProvider for StaticExclusions {
    fn excluded_tcp_ranges(&self) -> Vec<PortRange> {
        self.tcp.clone()
    }

    fn excluded_udp_ranges(&self) -> Vec<PortRange> {
        self.udp.clone()
    }
}

struct AlwaysFreeProbe;
impl PortProbe for AlwaysFreeProbe {
    fn can_bind_tcp(&self, _ip: IpAddr, _port: u16) -> bool {
        true
    }

    fn can_bind_udp(&self, _ip: IpAddr, _port: u16) -> bool {
        true
    }
}

struct TestHarness {
    _temp_dir: tempfile::TempDir,
    endpoint: Endpoint,
    config_file: PathBuf,
    config_file_v2: PathBuf,
    state_dir: PathBuf,
    net_state: Arc<StdMutex<FakeNetworkState>>,
    core_state: Arc<StdMutex<FakeCoreState>>,
    inspector_state: Arc<StdMutex<FakeInspectorState>>,
    runtime: Arc<HelperRuntime>,
    shutdown_tx: watch::Sender<bool>,
    server_task: tokio::task::JoinHandle<Result<(), IpcError>>,
}

impl TestHarness {
    fn new(
        label: &str,
        exclusions: Vec<PortRange>,
        ui_crash_policy: UiCrashPolicy,
        backoff: BackoffPolicy,
    ) -> Self {
        let Ok(temp_dir) = tempfile::tempdir() else {
            panic!("failed to create temp dir");
        };
        let state_dir = temp_dir.path().join("state");
        let cfg_dir = temp_dir.path().join("configs");
        assert!(fs::create_dir_all(&cfg_dir).is_ok());

        let fake_bin = temp_dir.path().join("tsubasax-core.exe");
        assert!(fs::write(&fake_bin, b"fake-core-binary").is_ok());

        let config_file = cfg_dir.join("config.json");
        let config_file_v2 = cfg_dir.join("v2.json");
        let sample_cfg = r#"{"inbounds":[{"type":"mixed","tag":"mixed-in","listen":"127.0.0.1","listen_port":7890}],"outbounds":[{"type":"direct","tag":"direct"}]}"#;
        assert!(fs::write(&config_file, sample_cfg).is_ok());
        assert!(fs::write(&config_file_v2, sample_cfg).is_ok());

        let endpoint = allocate_helper_endpoint(label, temp_dir.path());
        let net_state = Arc::new(StdMutex::new(FakeNetworkState::default()));
        let core_state = Arc::new(StdMutex::new(FakeCoreState {
            spawn_count: 0,
            check_count: 0,
            patched_modes: Vec::new(),
            last_rendered_config: None,
            exit_triggers: Vec::new(),
            fail_next_ready: false,
            next_pid: 4000,
            events: Arc::clone(&net_state),
        }));
        let inspector_state = Arc::new(StdMutex::new(FakeInspectorState {
            alive_pids: vec![std::process::id()],
            binary_names: std::collections::HashMap::new(),
            terminated_pids: Vec::new(),
        }));

        let excl_provider = Arc::new(StaticExclusions {
            tcp: exclusions,
            udp: Vec::new(),
        });
        let backends = PlatformBackends {
            system_proxy: Arc::new(FakeProxyBackend(Arc::clone(&net_state))),
            tun_network: Arc::new(FakeTunBackend(Arc::clone(&net_state))),
            port_exclusions: Arc::clone(&excl_provider) as Arc<dyn PortExclusionProvider>,
            process_inspector: Arc::new(FakeInspector(Arc::clone(&inspector_state))),
        };
        let port_allocator = Arc::new(PortAllocator::new(excl_provider, Arc::new(AlwaysFreeProbe)));

        let runtime_cfg = RuntimeConfig {
            core_binary_path: fake_bin,
            state_dir: state_dir.clone(),
            path_policy: PathPolicy::with_allowed_roots(vec![cfg_dir, state_dir.clone()]),
            backoff,
            ready_timeout: Duration::from_secs(2),
            ui_crash_policy,
            default_mixed_port: 7890,
            default_control_port: 9090,
        };
        let runtime = HelperRuntime::with_components(
            runtime_cfg,
            backends,
            Arc::new(FakeCoreBackend(Arc::clone(&core_state))),
            port_allocator,
            Arc::new(AllowAllBinaryVerifier),
        );

        let helper_cfg = HelperConfig {
            endpoint: endpoint.clone(),
            io_timeout: Duration::from_secs(5),
            ..HelperConfig::default()
        };
        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        let Ok(server) = bind_server(helper_cfg) else {
            panic!("failed to bind helper IPC server");
        };
        let adapter = Arc::new(RuntimeIpcAdapter(Arc::clone(&runtime)));
        let server_task = tokio::spawn(async move { server.serve(adapter, shutdown_rx).await });

        Self {
            _temp_dir: temp_dir,
            endpoint,
            config_file,
            config_file_v2,
            state_dir,
            net_state,
            core_state,
            inspector_state,
            runtime,
            shutdown_tx,
            server_task,
        }
    }

    async fn connect(&self) -> IpcClient {
        let cfg = ClientConfig::new(self.endpoint.clone()).with_io_timeout(Duration::from_secs(5));
        let Ok(client) = IpcClient::connect(&cfg).await else {
            panic!("failed to connect test IPC client");
        };
        client
    }

    async fn finish(self) {
        assert!(self.shutdown_tx.send(true).is_ok());
        assert!(matches!(self.server_task.await, Ok(Ok(()))));
    }
}

#[cfg(windows)]
static HELPER_TEST_PIPE_SEQ: AtomicU32 = AtomicU32::new(1);

fn allocate_helper_endpoint(label: &str, dir: &Path) -> Endpoint {
    #[cfg(unix)]
    {
        Endpoint::unix(dir.join(format!("{label}.sock")))
    }
    #[cfg(windows)]
    {
        let _ = dir;
        let seq = HELPER_TEST_PIPE_SEQ.fetch_add(1, Ordering::Relaxed);
        Endpoint::named_pipe(format!(
            r"\\.\pipe\tsubasax-helper-test-{label}-{}-{seq}",
            std::process::id()
        ))
    }
}

#[tokio::test]
#[allow(clippy::too_many_lines)]
async fn helper_runtime_enforces_lifecycle_security_and_control_credentials() {
    let harness = TestHarness::new(
        "lifecycle",
        Vec::new(),
        UiCrashPolicy::KeepCoreAlive,
        BackoffPolicy::default(),
    );
    let mut client = harness.connect().await;

    for invalid_call in [
        client.stop_core(1_000).await,
        client
            .reload_config(harness.config_file.to_string_lossy().as_ref())
            .await,
        client
            .restart_core(
                harness.config_file.to_string_lossy().as_ref(),
                None,
                None,
                1_000,
            )
            .await,
    ] {
        assert!(matches!(
            invalid_call,
            Err(IpcError::Protocol(ProtocolError {
                code: ErrorCode::InvalidState,
                ..
            }))
        ));
    }

    // Outside allowed root must be rejected with Unauthorized (security policy violation).
    let Ok(outside_dir) = tempfile::tempdir() else {
        panic!("failed to create outside dir");
    };
    let outside_cfg = outside_dir.path().join("evil.json");
    assert!(fs::write(&outside_cfg, b"{}").is_ok());
    assert!(matches!(
        client
            .start_core(
                outside_cfg.to_string_lossy().as_ref(),
                None,
                None,
                InboundMode::Off,
                OutboundMode::Rule,
            )
            .await,
        Err(IpcError::Protocol(ProtocolError {
            code: ErrorCode::Unauthorized,
            ..
        }))
    ));

    let Ok(started) = client
        .start_core(
            harness.config_file.to_string_lossy().as_ref(),
            None,
            None,
            InboundMode::Off,
            OutboundMode::Rule,
        )
        .await
    else {
        panic!("start_core failed");
    };
    assert_eq!(started.state, CoreState::Running);
    assert!(started.core_pid.is_some());

    let Ok(creds) = client.get_control_api_credentials().await else {
        panic!("get_control_api_credentials failed");
    };
    assert_eq!(creds.addr, "127.0.0.1:9090");
    assert_eq!(creds.bearer_token.len(), 64);

    assert!(matches!(
        client
            .start_core(
                harness.config_file.to_string_lossy().as_ref(),
                None,
                None,
                InboundMode::Off,
                OutboundMode::Rule,
            )
            .await,
        Err(IpcError::Protocol(ProtocolError {
            code: ErrorCode::InvalidState,
            ..
        }))
    ));

    let Ok(restarted) = client
        .restart_core(
            harness.config_file_v2.to_string_lossy().as_ref(),
            None,
            None,
            1_500,
        )
        .await
    else {
        panic!("restart_core failed");
    };
    assert_eq!(restarted.state, CoreState::Running);

    let Ok(status) = client.get_status().await else {
        panic!("get_status failed");
    };
    assert!(
        status
            .active_config_path
            .as_deref()
            .is_some_and(|p| p.ends_with("v2.json"))
    );

    let Ok(stopped) = client.stop_core(2_000).await else {
        panic!("stop_core failed");
    };
    assert_eq!(stopped.state, CoreState::Stopped);
    assert!(matches!(
        client.get_control_api_credentials().await,
        Err(IpcError::Protocol(ProtocolError {
            code: ErrorCode::InvalidState,
            ..
        }))
    ));

    harness.finish().await;
}

#[tokio::test]
#[allow(clippy::too_many_lines)]
async fn helper_runtime_performs_seamless_dual_mode_switching_and_rollback_on_tun_failure() {
    let harness = TestHarness::new(
        "dualmode",
        Vec::new(),
        UiCrashPolicy::KeepCoreAlive,
        BackoffPolicy::default(),
    );
    let mut client = harness.connect().await;

    let Ok(_) = client
        .start_core(
            harness.config_file.to_string_lossy().as_ref(),
            None,
            None,
            InboundMode::SystemProxy {
                listen_addr: "127.0.0.1:7890".to_string(),
                bypass_list: vec!["localhost".to_string()],
            },
            OutboundMode::Rule,
        )
        .await
    else {
        panic!("start_core in SystemProxy failed");
    };

    // Outbound mode switches live via Control API without spawning a new core process.
    let spawns_before = harness
        .core_state
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .spawn_count;
    let Ok(modes) = client.set_outbound_mode(OutboundMode::Global).await else {
        panic!("set_outbound_mode failed");
    };
    assert_eq!(modes.outbound_mode, OutboundMode::Global);
    assert_eq!(
        harness
            .core_state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .spawn_count,
        spawns_before
    );
    assert_eq!(
        harness
            .core_state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .patched_modes,
        vec![OutboundMode::Global]
    );

    // Switch SystemProxy -> Tun and verify system proxy is restored ONLY AFTER core.ready.
    let Ok(tun_modes) = client
        .set_inbound_mode(InboundMode::Tun {
            interface_name: "tsubasax0".to_string(),
            mtu: 1500,
            strict_route: true,
            ipv6: false,
        })
        .await
    else {
        panic!("switch SystemProxy -> Tun failed");
    };
    assert!(matches!(tun_modes.inbound_mode, InboundMode::Tun { .. }));
    assert_eq!(tun_modes.outbound_mode, OutboundMode::Global);

    {
        let events = &harness
            .net_state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .events;
        let ready_pos = events.iter().rposition(|e| e == "core.ready");
        let restore_pos = events.iter().rposition(|e| e == "proxy.restore");
        assert!(
            ready_pos.is_some() && restore_pos.is_some() && ready_pos < restore_pos,
            "expected core.ready before proxy.restore in events: {events:?}"
        );
    }

    // Switch Tun -> SystemProxy cleanly.
    let Ok(sp_modes) = client
        .set_inbound_mode(InboundMode::SystemProxy {
            listen_addr: "127.0.0.1:7890".to_string(),
            bypass_list: vec!["localhost".to_string()],
        })
        .await
    else {
        panic!("switch Tun -> SystemProxy failed");
    };
    assert!(matches!(
        sp_modes.inbound_mode,
        InboundMode::SystemProxy { .. }
    ));

    // Inject TUN prepare failure during SystemProxy -> Tun and verify automatic rollback to SystemProxy.
    harness
        .net_state
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .fail_next_tun_prepare = true;
    let err = client
        .set_inbound_mode(InboundMode::Tun {
            interface_name: "tsubasax0".to_string(),
            mtu: 1500,
            strict_route: true,
            ipv6: false,
        })
        .await;
    assert!(err.is_err());

    let Ok(status) = client.get_status().await else {
        panic!("get_status failed after rollback");
    };
    assert_eq!(status.core_state, CoreState::Running);
    assert!(matches!(
        status.inbound_mode,
        InboundMode::SystemProxy { .. }
    ));

    harness.finish().await;
}

#[tokio::test]
async fn helper_runtime_falls_back_from_windows_excluded_ports_and_syncs_proxy() {
    let exclusions = vec![PortRange::new(7890, 7893), PortRange::new(9090, 9091)];
    let harness = TestHarness::new(
        "ports",
        exclusions,
        UiCrashPolicy::KeepCoreAlive,
        BackoffPolicy::default(),
    );
    let mut client = harness.connect().await;

    let Ok(_) = client
        .start_core(
            harness.config_file.to_string_lossy().as_ref(),
            None,
            None,
            InboundMode::SystemProxy {
                listen_addr: "127.0.0.1:7890".to_string(),
                bypass_list: vec!["localhost".to_string()],
            },
            OutboundMode::Rule,
        )
        .await
    else {
        panic!("start_core with excluded ports failed");
    };

    let Ok(status) = client.get_status().await else {
        panic!("get_status failed");
    };
    assert_eq!(
        status.resolved_mixed_addr.as_deref(),
        Some("127.0.0.1:7894")
    );
    assert_eq!(status.control_api_addr.as_deref(), Some("127.0.0.1:9092"));
    assert_eq!(
        harness
            .net_state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .applied_proxy_addr
            .as_deref(),
        Some("127.0.0.1:7894")
    );

    harness.finish().await;
}

#[tokio::test]
async fn helper_runtime_self_heals_dirty_persisted_snapshot_and_orphan_core_on_startup() {
    let harness = TestHarness::new(
        "startup-heal",
        Vec::new(),
        UiCrashPolicy::KeepCoreAlive,
        BackoffPolicy::default(),
    );

    let store = SnapshotStore::new(harness.state_dir.join("network-snapshot.json"));
    let dirty = PersistedNetworkSnapshot {
        schema_version: SNAPSHOT_SCHEMA_VERSION,
        snapshot_id: "snap-dirty-boot".to_string(),
        captured_at_ms: 1_700_000_000_000,
        helper_pid: 9999,
        core_pid: Some(7777),
        core_binary_name: Some("tsubasax-core.exe".to_string()),
        target_user_sid: Some("S-1-5-21-1-2-3-1001".to_string()),
        active_inbound_mode: InboundMode::Tun {
            interface_name: "tsubasax0".to_string(),
            mtu: 1500,
            strict_route: true,
            ipv6: false,
        },
        system_proxy: SystemProxySnapshot {
            captured: true,
            platform: "test".to_string(),
            ..SystemProxySnapshot::default()
        },
        tun_network: TunNetworkSnapshot {
            has_dns: true,
            has_routes: true,
            tun_interface_name: Some("tsubasax0".to_string()),
            firewall_rule_names: vec!["TsubasaX-Helper-Core-In".to_string()],
            ..TunNetworkSnapshot::default()
        },
    };
    assert!(store.save_atomic(&dirty).is_ok());

    {
        let mut insp = harness
            .inspector_state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        insp.alive_pids.push(7777);
        insp.binary_names
            .insert(7777, "tsubasax-core.exe".to_string());
    }

    let Ok(Some(report)) = harness.runtime.initialize().await else {
        panic!("expected startup self-healing report");
    };
    assert!(report.recovered);
    assert!(report.restored_items.contains(&RecoveryItem::SystemProxy));
    assert!(report.restored_items.contains(&RecoveryItem::TunInterface));
    assert!(store.load().ok().flatten().is_none());
    assert_eq!(
        harness
            .inspector_state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .terminated_pids,
        vec![7777]
    );

    let mut client = harness.connect().await;
    let Ok(status) = client.get_status().await else {
        panic!("get_status failed");
    };
    assert!(
        status
            .last_recovery_summary
            .as_deref()
            .is_some_and(|s| s.contains("startup_self_heal"))
    );

    harness.finish().await;
}

#[tokio::test]
async fn helper_runtime_rolls_back_network_after_core_crash_budget_exhausted() {
    let fast_backoff = BackoffPolicy {
        initial_delay: Duration::from_millis(15),
        max_delay: Duration::from_millis(30),
        max_consecutive_crashes: 1,
        stability_window: Duration::from_secs(60),
    };
    let harness = TestHarness::new(
        "crash-backoff",
        Vec::new(),
        UiCrashPolicy::KeepCoreAlive,
        fast_backoff,
    );
    let mut client = harness.connect().await;

    let Ok(_) = client
        .start_core(
            harness.config_file.to_string_lossy().as_ref(),
            None,
            None,
            InboundMode::SystemProxy {
                listen_addr: "127.0.0.1:7890".to_string(),
                bypass_list: Vec::new(),
            },
            OutboundMode::Rule,
        )
        .await
    else {
        panic!("start_core failed");
    };

    // First unexpected crash triggers automatic backoff restart.
    let trigger1 = harness
        .core_state
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .exit_triggers
        .pop();
    if let Some(tx) = trigger1 {
        let _ = tx.send(CoreExitStatus {
            code: Some(137),
            detail: "killed".to_string(),
        });
    }

    tokio::time::sleep(Duration::from_millis(120)).await;
    assert_eq!(
        harness
            .core_state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .spawn_count,
        2
    );

    // Second rapid crash exhausts budget and forces automatic network rollback.
    let trigger2 = harness
        .core_state
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .exit_triggers
        .pop();
    if let Some(tx) = trigger2 {
        let _ = tx.send(CoreExitStatus {
            code: Some(139),
            detail: "segfault".to_string(),
        });
    }

    tokio::time::sleep(Duration::from_millis(120)).await;
    let Ok(status) = client.get_status().await else {
        panic!("get_status after crash rollback failed");
    };
    assert_eq!(status.core_state, CoreState::Failed);
    assert_eq!(status.inbound_mode, InboundMode::Off);
    assert!(!status.network_snapshot_present);
    assert!(
        harness
            .net_state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .proxy_restores
            >= 1
    );

    harness.finish().await;
}

#[tokio::test]
async fn helper_runtime_rolls_back_on_ui_crash_and_preshutdown_events() {
    let harness = TestHarness::new(
        "ui-crash",
        Vec::new(),
        UiCrashPolicy::RollbackAfterGrace(Duration::from_millis(50)),
        BackoffPolicy::default(),
    );

    let mut ui_client = harness.connect().await;
    assert!(
        ui_client
            .handshake("tsubasax-windows-ui", "0.1.0")
            .await
            .is_ok()
    );
    assert!(
        ui_client
            .start_core(
                harness.config_file.to_string_lossy().as_ref(),
                None,
                None,
                InboundMode::SystemProxy {
                    listen_addr: "127.0.0.1:7890".to_string(),
                    bypass_list: Vec::new(),
                },
                OutboundMode::Rule,
            )
            .await
            .is_ok()
    );

    // Simulate UI process dying abruptly without calling stop_core.
    harness
        .inspector_state
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .alive_pids
        .clear();
    drop(ui_client);

    tokio::time::sleep(Duration::from_millis(180)).await;
    let mut observer = harness.connect().await;
    let Ok(status) = observer.get_status().await else {
        panic!("observer get_status failed");
    };
    assert_eq!(status.core_state, CoreState::Stopped);
    assert_eq!(status.inbound_mode, InboundMode::Off);
    assert!(!status.network_snapshot_present);

    // Also verify Preshutdown host event cleanly stops core and rolls back snapshot.
    assert!(
        observer
            .start_core(
                harness.config_file.to_string_lossy().as_ref(),
                None,
                None,
                InboundMode::SystemProxy {
                    listen_addr: "127.0.0.1:7890".to_string(),
                    bypass_list: Vec::new(),
                },
                OutboundMode::Rule,
            )
            .await
            .is_ok()
    );
    harness
        .runtime
        .handle_host_event(HostEvent::Preshutdown)
        .await;
    let Ok(after_preshutdown) = observer.get_status().await else {
        panic!("get_status after preshutdown failed");
    };
    assert_eq!(after_preshutdown.core_state, CoreState::Stopped);
    assert_eq!(after_preshutdown.inbound_mode, InboundMode::Off);

    harness.finish().await;
}

#[tokio::test]
async fn helper_runtime_handles_snapshot_backed_and_forced_network_recovery() {
    let harness = TestHarness::new(
        "recovery",
        Vec::new(),
        UiCrashPolicy::KeepCoreAlive,
        BackoffPolicy::default(),
    );
    let mut client = harness.connect().await;

    let Ok(skipped) = client.recover_network(false).await else {
        panic!("recover_network(false) failed");
    };
    assert!(!skipped.recovered);
    assert!(!skipped.warnings.is_empty(), "expected warning message");

    let Ok(snapshot) = client.capture_network_snapshot().await else {
        panic!("capture_network_snapshot failed");
    };
    assert!(snapshot.has_system_proxy && snapshot.has_dns && snapshot.has_routes);

    let Ok(_) = client
        .set_inbound_mode(InboundMode::Tun {
            interface_name: "tsubasax0".to_string(),
            mtu: 1500,
            strict_route: true,
            ipv6: false,
        })
        .await
    else {
        panic!("set_inbound_mode failed");
    };

    let Ok(report) = client.recover_network(false).await else {
        panic!("recover_network failed");
    };
    assert!(report.recovered);
    assert!(report.restored_items.contains(&RecoveryItem::TunInterface));
    assert!(report.restored_items.contains(&RecoveryItem::SystemProxy));

    let Ok(status) = client.get_status().await else {
        panic!("post-recovery get_status failed");
    };
    assert_eq!(status.inbound_mode, InboundMode::Off);
    assert!(!status.network_snapshot_present);

    let Ok(forced) = client.recover_network(true).await else {
        panic!("forced recover_network failed");
    };
    assert!(forced.recovered);

    harness.finish().await;
}

#[tokio::test]
#[allow(clippy::too_many_lines)]
async fn helper_runtime_rolls_back_on_restart_failure_and_handles_suspend_during_backoff() {
    let fast_backoff = BackoffPolicy {
        initial_delay: Duration::from_millis(80),
        max_delay: Duration::from_millis(160),
        max_consecutive_crashes: 2,
        stability_window: Duration::from_secs(60),
    };
    let harness = TestHarness::new(
        "edge-rollback",
        Vec::new(),
        UiCrashPolicy::KeepCoreAlive,
        fast_backoff,
    );
    let mut client = harness.connect().await;

    assert!(
        client
            .start_core(
                harness.config_file.to_string_lossy().as_ref(),
                None,
                None,
                InboundMode::SystemProxy {
                    listen_addr: "127.0.0.1:7890".to_string(),
                    bypass_list: Vec::new(),
                },
                OutboundMode::Rule,
            )
            .await
            .is_ok()
    );

    // Inject wait_ready failure during restart_core: state must become Failed and network rolled back.
    harness
        .core_state
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .fail_next_ready = true;
    assert!(
        client
            .restart_core(
                harness.config_file_v2.to_string_lossy().as_ref(),
                None,
                None,
                1_000,
            )
            .await
            .is_err()
    );
    let Ok(after_failed_restart) = client.get_status().await else {
        panic!("get_status after failed restart failed");
    };
    assert_eq!(after_failed_restart.core_state, CoreState::Failed);
    assert_eq!(after_failed_restart.inbound_mode, InboundMode::Off);
    assert!(!after_failed_restart.network_snapshot_present);

    // Restart cleanly, then crash core and enter PowerSuspend mid-backoff; PowerResume must reconcile.
    assert!(
        client
            .start_core(
                harness.config_file.to_string_lossy().as_ref(),
                None,
                None,
                InboundMode::SystemProxy {
                    listen_addr: "127.0.0.1:7890".to_string(),
                    bypass_list: Vec::new(),
                },
                OutboundMode::Rule,
            )
            .await
            .is_ok()
    );
    let trigger = harness
        .core_state
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .exit_triggers
        .pop();
    if let Some(tx) = trigger {
        let _ = tx.send(CoreExitStatus {
            code: Some(1),
            detail: "crash before suspend".to_string(),
        });
    }
    tokio::time::sleep(Duration::from_millis(20)).await;
    harness
        .runtime
        .handle_host_event(HostEvent::PowerSuspend)
        .await;
    tokio::time::sleep(Duration::from_millis(120)).await;
    harness
        .runtime
        .handle_host_event(HostEvent::PowerResume)
        .await;

    let Ok(after_resume) = client.get_status().await else {
        panic!("get_status after resume failed");
    };
    assert_eq!(after_resume.core_state, CoreState::Failed);
    assert_eq!(after_resume.inbound_mode, InboundMode::Off);

    // Verify partial recovery failure reports recovered=false and preserves dirty snapshot for retry.
    assert!(client.capture_network_snapshot().await.is_ok());
    harness
        .net_state
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .fail_next_proxy_restore = true;
    let Ok(partial) = client.recover_network(false).await else {
        panic!("recover_network partial failure call failed");
    };
    assert!(!partial.recovered);
    assert!(
        !partial.warnings.is_empty(),
        "expected warning on partial failure"
    );
    let Ok(status_after_partial) = client.get_status().await else {
        panic!("get_status after partial recovery failed");
    };
    assert!(status_after_partial.network_snapshot_present);

    harness.finish().await;
}

#[tokio::test]
#[allow(clippy::too_many_lines)]
async fn helper_runtime_scopes_snapshot_capture_and_rollback_by_inbound_mode() {
    let fast_backoff = BackoffPolicy {
        initial_delay: Duration::from_millis(10),
        max_delay: Duration::from_millis(20),
        max_consecutive_crashes: 1,
        stability_window: Duration::from_secs(60),
    };
    let harness = TestHarness::new(
        "scoped-snapshot",
        Vec::new(),
        UiCrashPolicy::KeepCoreAlive,
        fast_backoff,
    );
    let mut client = harness.connect().await;

    // 1. SystemProxy start/stop must not capture or roll back TUN state.
    assert!(
        client
            .start_core(
                harness.config_file.to_string_lossy().as_ref(),
                None,
                None,
                InboundMode::SystemProxy {
                    listen_addr: "127.0.0.1:7890".to_string(),
                    bypass_list: Vec::new(),
                },
                OutboundMode::Rule,
            )
            .await
            .is_ok()
    );
    assert!(client.stop_core(1_000).await.is_ok());
    {
        let st = harness
            .net_state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        assert_eq!(st.tun_rollbacks, 0);
        assert!(!st.events.iter().any(|e| e == "tun.capture"));
        assert_eq!(st.proxy_restores, 1);
        assert_eq!(st.proxy_blind_clears, 0);
    }

    // 2. Proxy-only snapshot + explicit recover_network(force: true) must pass None to tun.rollback.
    assert!(
        client
            .start_core(
                harness.config_file.to_string_lossy().as_ref(),
                None,
                None,
                InboundMode::SystemProxy {
                    listen_addr: "127.0.0.1:7890".to_string(),
                    bypass_list: Vec::new(),
                },
                OutboundMode::Rule,
            )
            .await
            .is_ok()
    );
    let Ok(forced) = client.recover_network(true).await else {
        panic!("recover_network(true) failed");
    };
    assert!(forced.recovered);
    assert!(client.stop_core(1_000).await.is_ok());
    {
        let st = harness
            .net_state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        assert!(
            st.events
                .iter()
                .any(|e| e == "tun.rollback:blind:force=true"),
            "expected blind TUN rollback on forced recovery, got {:?}",
            st.events
        );
    }

    // 3. Pure-TUN crash recovery must NOT blind-clear user system proxy.
    let blind_before = harness
        .net_state
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .proxy_blind_clears;
    assert!(
        client
            .start_core(
                harness.config_file.to_string_lossy().as_ref(),
                None,
                None,
                InboundMode::Tun {
                    interface_name: "tsubasax0".to_string(),
                    mtu: 1500,
                    strict_route: true,
                    ipv6: false,
                },
                OutboundMode::Rule,
            )
            .await
            .is_ok()
    );
    for _ in 0..2 {
        let trigger = harness
            .core_state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .exit_triggers
            .pop();
        if let Some(tx) = trigger {
            let _ = tx.send(CoreExitStatus {
                code: Some(1),
                detail: "tun crash".to_string(),
            });
        }
        tokio::time::sleep(Duration::from_millis(40)).await;
    }
    let Ok(after_crash) = client.get_status().await else {
        panic!("get_status after tun crash failed");
    };
    assert_eq!(after_crash.core_state, CoreState::Failed);
    {
        let st = harness
            .net_state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        assert_eq!(
            st.proxy_blind_clears, blind_before,
            "pure-TUN crash recovery must not blind-clear user system proxy"
        );
        assert!(
            st.events
                .iter()
                .any(|e| e == "tun.rollback:snap:force=true"),
            "expected snapshot-backed forced TUN rollback, got {:?}",
            st.events
        );
    }

    harness.finish().await;
}

#[tokio::test]
#[allow(clippy::too_many_lines)]
async fn helper_runtime_caches_config_check_fingerprint_and_rechecks_on_change_or_reload() {
    let harness = TestHarness::new(
        "check-cache",
        Vec::new(),
        UiCrashPolicy::KeepCoreAlive,
        BackoffPolicy::default(),
    );
    let mut client = harness.connect().await;
    assert!(client.handshake("test-ui", "0.1.0").await.is_ok());

    let check_count = || {
        harness
            .core_state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .check_count
    };

    let cfg_path = harness.config_file.to_string_lossy().to_string();
    let mode = InboundMode::SystemProxy {
        listen_addr: "127.0.0.1:7890".to_string(),
        bypass_list: vec!["localhost".to_string()],
    };

    // 1. Initial start must run check_config once and cache its fingerprint.
    assert!(
        client
            .start_core(&cfg_path, None, None, mode.clone(), OutboundMode::Rule)
            .await
            .is_ok()
    );
    assert_eq!(check_count(), 1);
    assert!(client.stop_core(2000).await.is_ok());

    // 2. Restarting with identical binary, workdir, and rendered config skips duplicate check_config.
    assert!(
        client
            .start_core(&cfg_path, None, None, mode.clone(), OutboundMode::Rule)
            .await
            .is_ok()
    );
    assert_eq!(
        check_count(),
        1,
        "identical start_core should reuse cached validation fingerprint"
    );
    assert!(client.stop_core(2000).await.is_ok());

    // 3. Changing rendered config content invalidates cache and runs full check_config.
    assert!(
        fs::write(
            &harness.config_file,
            r#"{"inbounds":[{"type":"mixed","tag":"mixed-in","listen":"127.0.0.1","listen_port":7890}],"outbounds":[{"type":"direct","tag":"direct"},{"type":"block","tag":"block"}]}"#,
        )
        .is_ok()
    );
    assert!(
        client
            .start_core(&cfg_path, None, None, mode.clone(), OutboundMode::Rule)
            .await
            .is_ok()
    );
    assert_eq!(
        check_count(),
        2,
        "modified config content must trigger check_config"
    );
    assert!(client.stop_core(2000).await.is_ok());

    // 4. Changing working_dir invalidates cache and runs full check_config.
    let alt_workdir = harness.state_dir.join("alt-workdir");
    assert!(fs::create_dir_all(&alt_workdir).is_ok());
    let alt_workdir_str = alt_workdir.to_string_lossy().to_string();
    assert!(
        client
            .start_core(
                &cfg_path,
                Some(alt_workdir_str.clone()),
                None,
                mode.clone(),
                OutboundMode::Rule,
            )
            .await
            .is_ok()
    );
    assert_eq!(
        check_count(),
        3,
        "changed working_dir must trigger check_config"
    );
    assert!(client.stop_core(2000).await.is_ok());

    // 5. Updating core binary length/mtime invalidates cache and runs full check_config.
    let Some(root_dir) = harness.state_dir.parent() else {
        panic!("missing harness root dir");
    };
    let core_binary = root_dir.join("tsubasax-core.exe");
    assert!(fs::write(&core_binary, b"fake-core-binary-v2").is_ok());
    assert!(
        client
            .start_core(
                &cfg_path,
                Some(alt_workdir_str),
                None,
                mode,
                OutboundMode::Rule,
            )
            .await
            .is_ok()
    );
    assert_eq!(
        check_count(),
        4,
        "updated core binary metadata must trigger check_config"
    );

    // 6. reload_config always runs check_config even when config content did not change.
    assert!(client.reload_config(&cfg_path).await.is_ok());
    assert_eq!(
        check_count(),
        5,
        "reload_config must always execute check_config"
    );

    harness.finish().await;
}
