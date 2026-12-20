use std::sync::Arc;
use std::time::Duration;

use oro_helper::{HelperConfig, HelperRuntime, bind_server};
use oro_ipc::{CoreState, Endpoint, InboundMode, OutboundMode};
use oro_windows_ui::{HelperBridge, UiConnectionState, format_status_summary};
use tokio::sync::watch;

struct UiTestEndpointGuard {
    endpoint: Endpoint,
    #[cfg(unix)]
    _temp_dir: tempfile::TempDir,
}

fn allocate_ui_test_endpoint(label: &str) -> UiTestEndpointGuard {
    #[cfg(unix)]
    {
        let Ok(temp_dir) = tempfile::tempdir() else {
            panic!("failed to create temp dir");
        };
        let endpoint = Endpoint::unix(temp_dir.path().join(format!("{label}.sock")));
        UiTestEndpointGuard {
            endpoint,
            _temp_dir: temp_dir,
        }
    }
    #[cfg(windows)]
    {
        use std::sync::atomic::{AtomicU64, Ordering};

        static SEQ: AtomicU64 = AtomicU64::new(1);
        let seq = SEQ.fetch_add(1, Ordering::Relaxed);
        let endpoint = Endpoint::named_pipe(format!(
            r"\\.\pipe\oro-ui-bridge-test-{label}-{}-{seq}",
            std::process::id()
        ));
        UiTestEndpointGuard { endpoint }
    }
}

#[tokio::test]
async fn ui_helper_bridge_probes_live_helper_status_and_recovers_network() {
    let guard = allocate_ui_test_endpoint("probe");
    let config = HelperConfig {
        endpoint: guard.endpoint.clone(),
        io_timeout: Duration::from_secs(5),
        ..HelperConfig::default()
    };
    let runtime = Arc::new(HelperRuntime::new());
    let (shutdown_tx, shutdown_rx) = watch::channel(false);

    let Ok(server) = bind_server(config) else {
        panic!("failed to bind helper server");
    };
    let server_task = tokio::spawn(async move { server.serve(runtime, shutdown_rx).await });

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
