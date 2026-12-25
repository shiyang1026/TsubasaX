use std::sync::Arc;
use std::time::Duration;

use tokio::sync::watch;
use tsubasax_helper::{
    CoreLaunchSpec, CoreSupervisorBackend, DefaultBinaryVerifier, EmptyExclusionProvider,
    HelperConfig, HelperError, HelperRuntime, PlatformBackends, PortAllocator, ProcessInspector,
    RuntimeConfig, RuntimeIpcAdapter, SpawnedCore, SystemPortProbe, SystemProxyBackend,
    SystemProxySnapshot, TunNetworkBackend, TunNetworkSnapshot, TunPrepareSpec, TunRollbackReport,
    UiCrashPolicy, UserContext, bind_server,
};
use tsubasax_ipc::{CoreState, Endpoint, InboundMode, OutboundMode};
use tsubasax_logging::Secret;
use tsubasax_windows_ui::{HelperBridge, UiConnectionState, format_status_summary};

struct NoopProxyBackend;
impl SystemProxyBackend for NoopProxyBackend {
    fn capture(&self, _user: &UserContext) -> Result<SystemProxySnapshot, HelperError> {
        Ok(SystemProxySnapshot {
            captured: true,
            platform: std::env::consts::OS.to_string(),
            ..SystemProxySnapshot::default()
        })
    }
    fn apply(
        &self,
        _addr: &str,
        _bypass: &[String],
        _user: &UserContext,
    ) -> Result<(), HelperError> {
        Ok(())
    }
    fn restore(&self, _snapshot: &SystemProxySnapshot) -> Result<(), HelperError> {
        Ok(())
    }
    fn clear_blind(&self, _user: &UserContext) -> Result<(), HelperError> {
        Ok(())
    }
}

struct NoopTunBackend;
impl TunNetworkBackend for NoopTunBackend {
    fn capture(&self) -> Result<TunNetworkSnapshot, HelperError> {
        Ok(TunNetworkSnapshot {
            has_dns: true,
            has_routes: true,
            ..TunNetworkSnapshot::default()
        })
    }
    fn prepare(&self, _spec: &TunPrepareSpec) -> Result<Vec<String>, HelperError> {
        Ok(Vec::new())
    }
    fn rollback(
        &self,
        _snapshot: Option<&TunNetworkSnapshot>,
        _force: bool,
    ) -> Result<TunRollbackReport, HelperError> {
        Ok(TunRollbackReport {
            restored_dns: true,
            restored_routes: true,
            removed_firewall: true,
            removed_tun: true,
            warnings: Vec::new(),
        })
    }
}

struct NoopInspector;
impl ProcessInspector for NoopInspector {
    fn is_process_alive(&self, _pid: u32) -> bool {
        true
    }
    fn matches_binary_name(&self, _pid: u32, _expected_name: &str) -> bool {
        false
    }
    fn terminate_process(&self, _pid: u32) -> Result<(), HelperError> {
        Ok(())
    }
}

struct NoopCoreBackend;
impl CoreSupervisorBackend for NoopCoreBackend {
    fn check_config<'a>(
        &'a self,
        _spec: &'a CoreLaunchSpec,
    ) -> tsubasax_helper::core_supervisor::BoxFuture<'a, Result<(), HelperError>> {
        Box::pin(async { Ok(()) })
    }
    fn spawn<'a>(
        &'a self,
        _spec: &'a CoreLaunchSpec,
    ) -> tsubasax_helper::core_supervisor::BoxFuture<'a, Result<SpawnedCore, HelperError>> {
        Box::pin(async { Err(HelperError::Core("unused in bridge probe test".to_string())) })
    }
    fn wait_ready<'a>(
        &'a self,
        _addr: std::net::SocketAddr,
        _token: &'a Secret<String>,
        _timeout: Duration,
    ) -> tsubasax_helper::core_supervisor::BoxFuture<'a, Result<(), HelperError>> {
        Box::pin(async { Ok(()) })
    }
    fn set_outbound_mode<'a>(
        &'a self,
        _addr: std::net::SocketAddr,
        _token: &'a Secret<String>,
        _mode: OutboundMode,
    ) -> tsubasax_helper::core_supervisor::BoxFuture<'a, Result<(), HelperError>> {
        Box::pin(async { Ok(()) })
    }
}

struct UiTestEndpointGuard {
    endpoint: Endpoint,
    temp_dir: tempfile::TempDir,
}

fn allocate_ui_test_endpoint(label: &str) -> UiTestEndpointGuard {
    let Ok(temp_dir) = tempfile::tempdir() else {
        panic!("failed to create temp dir");
    };
    #[cfg(unix)]
    let endpoint = Endpoint::unix(temp_dir.path().join(format!("{label}.sock")));
    #[cfg(windows)]
    let endpoint = {
        use std::sync::atomic::{AtomicU64, Ordering};

        static SEQ: AtomicU64 = AtomicU64::new(1);
        let seq = SEQ.fetch_add(1, Ordering::Relaxed);
        Endpoint::named_pipe(format!(
            r"\\.\pipe\tsubasax-ui-bridge-test-{label}-{}-{seq}",
            std::process::id()
        ))
    };
    UiTestEndpointGuard { endpoint, temp_dir }
}

#[tokio::test]
async fn ui_helper_bridge_probes_live_helper_status_and_recovers_network() {
    let guard = allocate_ui_test_endpoint("probe");
    let config = HelperConfig {
        endpoint: guard.endpoint.clone(),
        io_timeout: Duration::from_secs(5),
        ..HelperConfig::default()
    };
    let runtime_cfg = RuntimeConfig {
        state_dir: guard.temp_dir.path().join("state"),
        ui_crash_policy: UiCrashPolicy::KeepCoreAlive,
        ..RuntimeConfig::default()
    };
    let backends = PlatformBackends {
        system_proxy: Arc::new(NoopProxyBackend),
        tun_network: Arc::new(NoopTunBackend),
        port_exclusions: Arc::new(EmptyExclusionProvider),
        process_inspector: Arc::new(NoopInspector),
    };
    let port_allocator = Arc::new(PortAllocator::new(
        Arc::new(EmptyExclusionProvider),
        Arc::new(SystemPortProbe),
    ));
    let runtime = HelperRuntime::with_components(
        runtime_cfg,
        backends,
        Arc::new(NoopCoreBackend),
        port_allocator,
        Arc::new(DefaultBinaryVerifier),
    );
    let (shutdown_tx, shutdown_rx) = watch::channel(false);

    let Ok(server) = bind_server(config) else {
        panic!("failed to bind helper server");
    };
    let server_task = tokio::spawn(async move {
        server
            .serve(Arc::new(RuntimeIpcAdapter(runtime)), shutdown_rx)
            .await
    });

    let bridge = HelperBridge::new(guard.endpoint.clone()).with_io_timeout(Duration::from_secs(5));
    let Ok(status) = bridge.probe_status().await else {
        panic!("bridge failed to probe helper status");
    };

    assert_eq!(status.core_state, CoreState::Stopped);
    assert_eq!(status.inbound_mode, InboundMode::Off);
    assert_eq!(status.outbound_mode, OutboundMode::Rule);

    let summary = format_status_summary(&UiConnectionState::Connected(status));
    assert!(summary.contains("core=stopped"));
    assert!(summary.contains("inbound=off"));
    assert!(summary.contains("outbound=rule"));

    let Ok(recovery) = bridge.recover_network(true).await else {
        panic!("bridge recover_network failed");
    };
    assert!(recovery.recovered);
    assert!(bridge.get_control_api_credentials().await.is_err());

    assert!(shutdown_tx.send(true).is_ok());
    assert!(matches!(server_task.await, Ok(Ok(()))));
}

#[tokio::test]
async fn ui_helper_bridge_reports_error_when_helper_is_offline() {
    let guard = allocate_ui_test_endpoint("offline");
    let bridge =
        HelperBridge::new(guard.endpoint.clone()).with_io_timeout(Duration::from_millis(200));
    let res = bridge.probe_status().await;
    assert!(res.is_err());

    assert_eq!(
        format_status_summary(&UiConnectionState::Disconnected),
        "Helper: disconnected"
    );
    assert_eq!(
        format_status_summary(&UiConnectionState::Error("pipe unavailable".to_string())),
        "Helper error: pipe unavailable"
    );
}
