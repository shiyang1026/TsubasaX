use std::sync::Arc;
use std::time::Duration;

use oro_helper::{HelperConfig, HelperRuntime, bind_server};
use oro_ipc::{
    ClientConfig, CoreState, Endpoint, ErrorCode, InboundMode, IpcClient, IpcError, OutboundMode,
    ProtocolError, RecoveryItem,
};
use tokio::sync::watch;

struct HelperEndpointGuard {
    endpoint: Endpoint,
    #[cfg(unix)]
    _temp_dir: tempfile::TempDir,
}

fn allocate_helper_endpoint(label: &str) -> HelperEndpointGuard {
    #[cfg(unix)]
    {
        let Ok(temp_dir) = tempfile::tempdir() else {
            panic!("failed to create temp dir");
        };
        let endpoint = Endpoint::unix(temp_dir.path().join(format!("{label}.sock")));
        HelperEndpointGuard {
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
            r"\\.\pipe\oro-helper-test-{label}-{}-{seq}",
            std::process::id()
        ));
        HelperEndpointGuard { endpoint }
    }
}

async fn spawn_helper(
    label: &str,
) -> (
    HelperEndpointGuard,
    IpcClient,
    watch::Sender<bool>,
    tokio::task::JoinHandle<Result<(), IpcError>>,
) {
    let guard = allocate_helper_endpoint(label);
    let config = HelperConfig {
        endpoint: guard.endpoint.clone(),
        io_timeout: Duration::from_secs(5),
        ..HelperConfig::default()
    };
    let runtime = Arc::new(HelperRuntime::new());
    let (shutdown_tx, shutdown_rx) = watch::channel(false);

    let Ok(server) = bind_server(config) else {
        panic!("failed to bind oro-helper server");
    };
    let server_task = tokio::spawn(async move { server.serve(runtime, shutdown_rx).await });

    let client_cfg =
        ClientConfig::new(guard.endpoint.clone()).with_io_timeout(Duration::from_secs(5));
    let Ok(client) = IpcClient::connect(&client_cfg).await else {
        panic!("failed to connect to oro-helper");
    };
    (guard, client, shutdown_tx, server_task)
}

#[tokio::test]
async fn helper_runtime_enforces_core_lifecycle_transitions() {
    let (_guard, mut client, shutdown_tx, server_task) = spawn_helper("lifecycle").await;

    for invalid_call in [
        client.stop_core(1_000).await,
        client.reload_config("/tmp/oro.json").await,
        client
            .restart_core("/tmp/oro.json", None, None, 1_000)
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

    let Ok(started) = client
        .start_core(
            "/etc/oro/config.json",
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

    assert!(matches!(
        client
            .start_core(
                "/etc/oro/config.json",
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
        .restart_core("/etc/oro/v2.json", None, None, 1_500)
        .await
    else {
        panic!("restart_core failed");
    };
    assert_eq!(restarted.state, CoreState::Running);

    let Ok(status) = client.get_status().await else {
        panic!("get_status failed");
    };
    assert_eq!(
        status.active_config_path.as_deref(),
        Some("/etc/oro/v2.json")
    );

    let Ok(stopped) = client.stop_core(2_000).await else {
        panic!("stop_core failed");
    };
    assert_eq!(stopped.state, CoreState::Stopped);

    assert!(shutdown_tx.send(true).is_ok());
    assert!(matches!(server_task.await, Ok(Ok(()))));
}

#[tokio::test]
async fn helper_runtime_keeps_inbound_and_outbound_modes_orthogonal() {
    let (_guard, mut client, shutdown_tx, server_task) = spawn_helper("modes").await;

    let Ok(modes) = client
        .set_inbound_mode(InboundMode::Tun {
            interface_name: "oro0".to_string(),
            mtu: 1500,
            strict_route: true,
            ipv6: false,
        })
        .await
    else {
        panic!("set_inbound_mode failed");
    };
    assert!(matches!(modes.inbound_mode, InboundMode::Tun { .. }));
    assert_eq!(modes.outbound_mode, OutboundMode::Rule);

    let Ok(modes) = client.set_outbound_mode(OutboundMode::Global).await else {
        panic!("set_outbound_mode failed");
    };
    assert_eq!(modes.outbound_mode, OutboundMode::Global);
    assert!(matches!(modes.inbound_mode, InboundMode::Tun { .. }));

    let Ok(status) = client.get_status().await else {
        panic!("get_status failed");
    };
    assert!(status.network_snapshot_present);

    assert!(shutdown_tx.send(true).is_ok());
    assert!(matches!(server_task.await, Ok(Ok(()))));
}

#[tokio::test]
async fn helper_runtime_handles_snapshot_backed_and_forced_network_recovery() {
    let (_guard, mut client, shutdown_tx, server_task) = spawn_helper("recovery").await;

    let Ok(skipped) = client.recover_network(false).await else {
        panic!("recover_network(false) failed");
    };
    assert!(!skipped.recovered);
    assert!(
        !skipped.warnings.is_empty(),
        "expected warning when recovering without a captured snapshot"
    );

    let Ok(snapshot) = client.capture_network_snapshot().await else {
        panic!("capture_network_snapshot failed");
    };
    assert!(snapshot.has_system_proxy && snapshot.has_dns && snapshot.has_routes);

    let Ok(_) = client
        .set_inbound_mode(InboundMode::Tun {
            interface_name: "oro0".to_string(),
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

    assert!(shutdown_tx.send(true).is_ok());
    assert!(matches!(server_task.await, Ok(Ok(()))));
}
