use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use tokio::io::AsyncWriteExt;
use tokio::sync::watch;
use tsubasax_ipc::codec::{decode_payload, encode_frame};
use tsubasax_ipc::transport::connect_client;
use tsubasax_ipc::{
    ClientConfig, ControlApiCredentials, CoreLifecycleAck, CoreState, Endpoint, ErrorCode,
    FnAuthorizer, FrameConfig, FramedTransport, HandlerFuture, HandshakeAck, HelperStatus,
    InboundMode, IpcClient, IpcError, IpcServer, ModeState, NetworkSnapshotInfo, OutboundMode,
    PROTOCOL_VERSION, PeerIdentity, ProtocolError, RecoveryItem, RecoveryReport, Request,
    RequestEnvelope, RequestHandler, Response, ResponseEnvelope, ResponseResult, ServerConfig,
};

struct TestEndpointGuard {
    endpoint: Endpoint,
    #[cfg(unix)]
    _temp_dir: tempfile::TempDir,
}

fn allocate_test_endpoint(label: &str) -> TestEndpointGuard {
    #[cfg(unix)]
    {
        let Ok(temp_dir) = tempfile::tempdir() else {
            panic!("failed to create temp dir for unix ipc test");
        };
        let endpoint = Endpoint::unix(temp_dir.path().join(format!("{label}.sock")));
        TestEndpointGuard {
            endpoint,
            _temp_dir: temp_dir,
        }
    }
    #[cfg(windows)]
    {
        use std::sync::atomic::AtomicU64;

        static SEQ: AtomicU64 = AtomicU64::new(1);
        let seq = SEQ.fetch_add(1, Ordering::Relaxed);
        let endpoint = Endpoint::named_pipe(format!(
            r"\\.\pipe\tsubasax-ipc-contract-{label}-{}-{seq}",
            std::process::id()
        ));
        TestEndpointGuard { endpoint }
    }
}

struct EchoHandler {
    delay: Duration,
}

impl Default for EchoHandler {
    fn default() -> Self {
        Self {
            delay: Duration::ZERO,
        }
    }
}

impl RequestHandler for EchoHandler {
    fn handle<'a>(&'a self, peer: &'a PeerIdentity, request: Request) -> HandlerFuture<'a> {
        let delay = self.delay;
        Box::pin(async move {
            if !delay.is_zero() {
                tokio::time::sleep(delay).await;
            }
            match request {
                Request::Handshake { .. } => Ok(Response::HandshakeAck(HandshakeAck {
                    helper_version: "0.1.0-test".to_string(),
                    protocol_version: PROTOCOL_VERSION,
                    platform: std::env::consts::OS.to_string(),
                    capabilities: vec!["lifecycle".to_string(), "recovery".to_string()],
                })),
                Request::Ping => Ok(Response::Pong {
                    server_time_ms: 1_700_000_000_000,
                }),
                Request::GetStatus => Ok(Response::Status(HelperStatus {
                    helper_version: "0.1.0-test".to_string(),
                    helper_pid: peer.pid.unwrap_or_default(),
                    uptime_secs: 5,
                    core_state: CoreState::Running,
                    core_pid: Some(4242),
                    active_config_path: Some("/etc/tsubasax/config.json".to_string()),
                    inbound_mode: InboundMode::Off,
                    outbound_mode: OutboundMode::Rule,
                    network_snapshot_present: true,
                    last_error: None,
                    resolved_mixed_addr: Some("127.0.0.1:7890".to_string()),
                    control_api_addr: Some("127.0.0.1:9090".to_string()),
                    last_recovery_summary: None,
                })),
                Request::StartCore { .. }
                | Request::RestartCore { .. }
                | Request::ReloadConfig { .. } => Ok(Response::CoreLifecycle(CoreLifecycleAck {
                    state: CoreState::Running,
                    core_pid: Some(4242),
                    started_at_ms: Some(1_700_000_000_000),
                })),
                Request::StopCore { .. } => Ok(Response::CoreLifecycle(CoreLifecycleAck {
                    state: CoreState::Stopped,
                    core_pid: None,
                    started_at_ms: None,
                })),
                Request::SetInboundMode { mode } => Ok(Response::ModeState(ModeState {
                    inbound_mode: mode,
                    outbound_mode: OutboundMode::Rule,
                })),
                Request::SetOutboundMode { mode } => Ok(Response::ModeState(ModeState {
                    inbound_mode: InboundMode::Off,
                    outbound_mode: mode,
                })),
                Request::CaptureNetworkSnapshot => {
                    Ok(Response::NetworkSnapshot(NetworkSnapshotInfo {
                        snapshot_id: "snap-1".to_string(),
                        captured_at_ms: 1_700_000_000_000,
                        has_system_proxy: true,
                        has_dns: true,
                        has_routes: true,
                    }))
                }
                Request::RecoverNetwork { .. } => Ok(Response::Recovery(RecoveryReport {
                    recovered: true,
                    restored_items: vec![RecoveryItem::SystemProxy, RecoveryItem::Routes],
                    warnings: Vec::new(),
                })),
                Request::GetControlApiCredentials => {
                    Ok(Response::ControlApiCredentials(ControlApiCredentials {
                        addr: "127.0.0.1:9090".to_string(),
                        bearer_token: "secret-token-value".to_string(),
                    }))
                }
            }
        })
    }
}

fn invalid_envelope_cases() -> Vec<RequestEnvelope> {
    vec![
        RequestEnvelope {
            version: 0,
            id: 1,
            payload: Request::Ping,
        },
        RequestEnvelope {
            version: PROTOCOL_VERSION + 1,
            id: 1,
            payload: Request::Ping,
        },
        RequestEnvelope::new(0, Request::Ping),
        RequestEnvelope::new(
            1,
            Request::Handshake {
                client_name: "   ".to_string(),
                client_version: "0.1.0".to_string(),
            },
        ),
        RequestEnvelope::new(
            2,
            Request::Handshake {
                client_name: "ui\n".to_string(),
                client_version: "0.1.0".to_string(),
            },
        ),
        RequestEnvelope::new(
            3,
            Request::StartCore {
                config_path: String::new(),
                working_dir: None,
                temp_dir: None,
                inbound_mode: InboundMode::Off,
                outbound_mode: OutboundMode::Rule,
            },
        ),
        RequestEnvelope::new(
            4,
            Request::StartCore {
                config_path: "/etc/tsubasax/config.json\0".to_string(),
                working_dir: None,
                temp_dir: None,
                inbound_mode: InboundMode::Off,
                outbound_mode: OutboundMode::Rule,
            },
        ),
        RequestEnvelope::new(
            5,
            Request::StopCore {
                graceful_timeout_ms: 0,
            },
        ),
        RequestEnvelope::new(
            6,
            Request::SetInboundMode {
                mode: InboundMode::Tun {
                    interface_name: "utun0".to_string(),
                    mtu: 575,
                    strict_route: true,
                    ipv6: false,
                },
            },
        ),
        RequestEnvelope::new(
            7,
            Request::SetInboundMode {
                mode: InboundMode::Tun {
                    interface_name: "bad name".to_string(),
                    mtu: 1500,
                    strict_route: true,
                    ipv6: false,
                },
            },
        ),
        RequestEnvelope::new(
            8,
            Request::SetInboundMode {
                mode: InboundMode::SystemProxy {
                    listen_addr: "127.0.0.1:7890 extra".to_string(),
                    bypass_list: Vec::new(),
                },
            },
        ),
        RequestEnvelope::new(
            9,
            Request::StartCore {
                config_path: "/etc/tsubasax/../shadow".to_string(),
                working_dir: None,
                temp_dir: None,
                inbound_mode: InboundMode::Off,
                outbound_mode: OutboundMode::Rule,
            },
        ),
        RequestEnvelope::new(
            10,
            Request::ReloadConfig {
                config_path: r"C:\ProgramData\TsubasaX\..\Windows\win.ini".to_string(),
            },
        ),
    ]
}

#[test]
fn protocol_validation_rejects_boundary_and_malformed_inputs() {
    for env in invalid_envelope_cases() {
        assert!(
            env.validate().is_err(),
            "expected validation failure for {env:?}"
        );
    }

    let valid_tun_min_mtu = RequestEnvelope::new(
        9,
        Request::SetInboundMode {
            mode: InboundMode::Tun {
                interface_name: "tsubasax-tun_0".to_string(),
                mtu: 576,
                strict_route: true,
                ipv6: true,
            },
        },
    );
    assert!(valid_tun_min_mtu.validate().is_ok());

    let ok_zero_id = ResponseEnvelope::ok(0, Response::Pong { server_time_ms: 1 });
    assert!(ok_zero_id.validate().is_err());

    let err_zero_id = ResponseEnvelope::err(
        0,
        ProtocolError::new(ErrorCode::InvalidRequest, "bad id", false),
    );
    assert!(err_zero_id.validate().is_ok());
}

#[test]
fn protocol_rejects_unknown_json_fields() {
    let raw = br#"{"version":1,"id":1,"payload":{"method":"ping"},"extra":"rejected"}"#;
    let decoded: Result<RequestEnvelope, IpcError> = decode_payload(raw, 4096);
    assert!(matches!(decoded, Err(IpcError::Serialization(_))));
}

#[test]
fn endpoint_validation_rejects_malformed_names() {
    assert!(matches!(
        Endpoint::from_raw(""),
        Err(IpcError::InvalidEndpoint(_))
    ));
    #[cfg(windows)]
    {
        for bad in [
            r"C:\tmp\not-a-pipe",
            r"\\.\pipe\",
            r"\\.\pipe\nested\name",
            &format!(r"\\.\pipe\{}", "a".repeat(260)),
        ] {
            assert!(
                matches!(Endpoint::from_raw(bad), Err(IpcError::InvalidEndpoint(_))),
                "expected invalid windows pipe: {bad}"
            );
        }
    }
}

#[tokio::test]
async fn framed_transport_rejects_empty_and_oversized_frames() {
    let cfg = FrameConfig { max_frame_len: 128 };

    assert!(matches!(
        encode_frame(&RequestEnvelope::new(1, Request::Ping), 0),
        Err(IpcError::InvalidPayload(_))
    ));
    assert!(matches!(
        encode_frame(
            &RequestEnvelope::new(
                1,
                Request::ReloadConfig {
                    config_path: "a".repeat(200),
                }
            ),
            128
        ),
        Err(IpcError::FrameTooLarge { .. })
    ));

    let (mut writer, reader) = tokio::io::duplex(256);
    let Ok(mut transport) = FramedTransport::new(reader, cfg) else {
        panic!("failed to create framed transport");
    };
    assert!(writer.write_all(&0u32.to_be_bytes()).await.is_ok());
    assert!(matches!(
        transport.recv_message::<RequestEnvelope>().await,
        Err(IpcError::EmptyFrame)
    ));

    let (mut writer, reader) = tokio::io::duplex(256);
    let Ok(mut transport) = FramedTransport::new(reader, cfg) else {
        panic!("failed to create framed transport");
    };
    assert!(writer.write_all(&512u32.to_be_bytes()).await.is_ok());
    assert!(writer.write_all(&[b'x'; 32]).await.is_ok());
    assert!(matches!(
        transport.recv_message::<RequestEnvelope>().await,
        Err(IpcError::FrameTooLarge { limit: 128, .. })
    ));
}

#[tokio::test]
async fn framed_transport_rejects_truncated_non_utf8_and_malformed_json() {
    let cfg = FrameConfig { max_frame_len: 128 };

    let (mut writer, reader) = tokio::io::duplex(256);
    let Ok(mut transport) = FramedTransport::new(reader, cfg) else {
        panic!("failed to create framed transport");
    };
    assert!(writer.write_all(&50u32.to_be_bytes()).await.is_ok());
    assert!(writer.write_all(b"partial").await.is_ok());
    drop(writer);
    assert!(matches!(
        transport.recv_message::<RequestEnvelope>().await,
        Err(IpcError::TruncatedFrame)
    ));

    let (mut writer, reader) = tokio::io::duplex(256);
    let Ok(mut transport) = FramedTransport::new(reader, cfg) else {
        panic!("failed to create framed transport");
    };
    let bad_utf8 = [0xff_u8, 0xfe, 0xfd];
    assert!(writer.write_all(&3u32.to_be_bytes()).await.is_ok());
    assert!(writer.write_all(&bad_utf8).await.is_ok());
    assert!(matches!(
        transport.recv_message::<RequestEnvelope>().await,
        Err(IpcError::InvalidUtf8(_))
    ));

    let (mut writer, reader) = tokio::io::duplex(256);
    let Ok(mut transport) = FramedTransport::new(reader, cfg) else {
        panic!("failed to create framed transport");
    };
    let bad_json = b"{not-json";
    let len = u32::try_from(bad_json.len()).unwrap_or_default();
    assert!(writer.write_all(&len.to_be_bytes()).await.is_ok());
    assert!(writer.write_all(bad_json).await.is_ok());
    assert!(matches!(
        transport.recv_message::<RequestEnvelope>().await,
        Err(IpcError::Serialization(_))
    ));
}

#[tokio::test]
async fn live_ipc_roundtrip_version_error_and_corrupt_frame_isolation() {
    let guard = allocate_test_endpoint("roundtrip");
    let server_cfg = ServerConfig::new(guard.endpoint.clone())
        .with_frame_config(FrameConfig {
            max_frame_len: 4096,
        })
        .with_io_timeout(Duration::from_secs(5));
    let Ok(server) = IpcServer::bind(server_cfg) else {
        panic!("failed to bind ipc server");
    };

    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let server_task = tokio::spawn(async move {
        server
            .serve(Arc::new(EchoHandler::default()), shutdown_rx)
            .await
    });

    let client_cfg = ClientConfig::new(guard.endpoint.clone())
        .with_frame_config(FrameConfig {
            max_frame_len: 4096,
        })
        .with_io_timeout(Duration::from_secs(5));

    let Ok(mut raw_stream) = connect_client(&client_cfg).await else {
        panic!("failed to connect raw client");
    };
    assert!(
        raw_stream
            .write_all(&999_999u32.to_be_bytes())
            .await
            .is_ok()
    );
    assert!(raw_stream.write_all(b"junk").await.is_ok());
    drop(raw_stream);

    let Ok(mut client) = IpcClient::connect(&client_cfg).await else {
        panic!("failed to connect typed ipc client");
    };

    let Ok(ack) = client.handshake("tsubasax-windows-ui", "0.1.0").await else {
        panic!("handshake failed");
    };
    assert_eq!(ack.protocol_version, PROTOCOL_VERSION);

    let Ok(status) = client.get_status().await else {
        panic!("get_status failed");
    };
    assert_eq!(status.helper_pid, std::process::id());

    let Ok(mode) = client
        .set_inbound_mode(InboundMode::SystemProxy {
            listen_addr: "127.0.0.1:7890".to_string(),
            bypass_list: vec!["localhost".to_string()],
        })
        .await
    else {
        panic!("set_inbound_mode failed");
    };
    assert!(matches!(mode.inbound_mode, InboundMode::SystemProxy { .. }));

    let Ok(recovery) = client.recover_network(true).await else {
        panic!("recover_network failed");
    };
    assert!(recovery.recovered);

    let Ok(creds) = client.get_control_api_credentials().await else {
        panic!("get_control_api_credentials failed");
    };
    assert_eq!(creds.addr, "127.0.0.1:9090");
    assert_eq!(creds.bearer_token, "secret-token-value");
    let debug_str = format!("{creds:?}");
    assert!(debug_str.contains("[REDACTED]"));
    assert!(!debug_str.contains("secret-token-value"));

    let bad_ver = RequestEnvelope {
        version: 99,
        id: 777,
        payload: Request::Ping,
    };
    let Ok(ResponseEnvelope {
        result: ResponseResult::Err(ProtocolError { code, .. }),
        ..
    }) = client.send_envelope(&bad_ver).await
    else {
        panic!("expected UnsupportedVersion protocol error");
    };
    assert_eq!(code, ErrorCode::UnsupportedVersion);

    let zero_id_req = RequestEnvelope::new(0, Request::Ping);
    let Ok(ResponseEnvelope {
        result: ResponseResult::Err(ProtocolError { code, .. }),
        ..
    }) = client.send_envelope(&zero_id_req).await
    else {
        panic!("expected InvalidRequest protocol error for id=0");
    };
    assert_eq!(code, ErrorCode::InvalidRequest);

    assert!(shutdown_tx.send(true).is_ok());
    assert!(matches!(server_task.await, Ok(Ok(()))));
}

#[tokio::test]
async fn live_ipc_supports_concurrent_clients_and_poisons_client_on_timeout() {
    let guard = allocate_test_endpoint("concurrent");
    let server_cfg =
        ServerConfig::new(guard.endpoint.clone()).with_io_timeout(Duration::from_secs(5));
    let Ok(server) = IpcServer::bind(server_cfg) else {
        panic!("failed to bind ipc server");
    };

    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let server_task = tokio::spawn(async move {
        server
            .serve(
                Arc::new(EchoHandler {
                    delay: Duration::from_millis(200),
                }),
                shutdown_rx,
            )
            .await
    });

    let mut handles = Vec::new();
    for _ in 0..4 {
        let cfg = ClientConfig::new(guard.endpoint.clone()).with_io_timeout(Duration::from_secs(5));
        handles.push(tokio::spawn(async move {
            let mut client = IpcClient::connect(&cfg).await?;
            client.ping().await
        }));
    }
    for handle in handles {
        assert!(matches!(handle.await, Ok(Ok(_))));
    }

    let short_cfg =
        ClientConfig::new(guard.endpoint.clone()).with_io_timeout(Duration::from_millis(50));
    let Ok(mut timed_out_client) = IpcClient::connect(&short_cfg).await else {
        panic!("failed to connect short-timeout client");
    };
    assert!(matches!(
        timed_out_client.ping().await,
        Err(IpcError::Timeout)
    ));
    assert!(matches!(
        timed_out_client.ping().await,
        Err(IpcError::ConnectionClosed)
    ));

    assert!(shutdown_tx.send(true).is_ok());
    assert!(matches!(server_task.await, Ok(Ok(()))));
}

#[tokio::test]
async fn live_ipc_authorizer_denial_drops_peer_without_killing_server() {
    let guard = allocate_test_endpoint("auth-deny");
    let allow_flag = Arc::new(AtomicBool::new(false));
    let flag_for_auth = Arc::clone(&allow_flag);

    let server_cfg = ServerConfig::new(guard.endpoint.clone())
        .with_io_timeout(Duration::from_secs(2))
        .with_authorizer(Arc::new(FnAuthorizer(move |_peer: &PeerIdentity| {
            if flag_for_auth.load(Ordering::SeqCst) {
                Ok(())
            } else {
                Err("denied by test authorizer".to_string())
            }
        })));
    let Ok(server) = IpcServer::bind(server_cfg) else {
        panic!("failed to bind server with custom authorizer");
    };

    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let server_task = tokio::spawn(async move {
        server
            .serve(Arc::new(EchoHandler::default()), shutdown_rx)
            .await
    });

    let client_cfg =
        ClientConfig::new(guard.endpoint.clone()).with_io_timeout(Duration::from_secs(2));
    if let Ok(mut denied_client) = IpcClient::connect(&client_cfg).await {
        let res = denied_client.ping().await;
        assert!(res.is_err(), "denied peer must not receive a pong response");
    }

    allow_flag.store(true, Ordering::SeqCst);
    let Ok(mut allowed_client) = IpcClient::connect(&client_cfg).await else {
        panic!("authorized client failed to connect after prior denial");
    };
    assert!(allowed_client.ping().await.is_ok());

    assert!(shutdown_tx.send(true).is_ok());
    assert!(matches!(server_task.await, Ok(Ok(()))));
}
