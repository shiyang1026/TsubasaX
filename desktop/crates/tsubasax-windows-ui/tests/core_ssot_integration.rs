use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::OnceLock;

use base64::Engine as _;
use serde_json::Value;
use tsubasax_windows_ui::core_ssot::{
    AppProfileRequest, CoreSsotClient, CoreSsotError, DelayProbeProfileRequest,
};
use tsubasax_windows_ui::model::{
    AppConfig, CustomGroupConfig, CustomGroupType, DirectDnsProtocol, GROUP_AI, GROUP_DEFAULT,
    OUTBOUND_DIRECT, RuleMatcherKind, TsubasaNode, UiInboundMode, UiOutboundMode, UserRule,
};
use tsubasax_windows_ui::profile_gen::{
    DEFAULT_FAKEIP_TTL, DNS_SERVER_FAKEIP, DNS_SERVER_LOCAL, LOCAL_DOMAIN_SUFFIXES,
    ProfileRenderPaths,
};

const SAMPLE_PIN: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

static COMPILED_CORE_BIN: OnceLock<PathBuf> = OnceLock::new();

fn build_real_tsubasax_core_binary() -> &'static Path {
    COMPILED_CORE_BIN.get_or_init(|| {
        if let Some(prebuilt) = std::env::var_os("TSUBASAX_TEST_CORE_BINARY") {
            let path = PathBuf::from(prebuilt);
            if !path.as_os_str().is_empty() {
                assert!(
                    path.is_file(),
                    "TSUBASAX_TEST_CORE_BINARY does not exist: {}",
                    path.display()
                );
                return path;
            }
        }

        let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
        let Some(repo_root) = manifest_dir.ancestors().nth(3) else {
            panic!("failed to resolve repository root from CARGO_MANIFEST_DIR");
        };
        let core_dir = repo_root.join("core");
        assert!(
            core_dir.join("cmd").join("tsubasax-core").is_dir(),
            "core/cmd/tsubasax-core directory missing at {}",
            core_dir.display()
        );

        let out_dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join("core-ssot-e2e");
        assert!(std::fs::create_dir_all(&out_dir).is_ok());
        // Scope fallback output by PID so parallel `cargo nextest` test processes never race on one file.
        let pid = std::process::id();
        let bin_name = if cfg!(windows) {
            format!("tsubasax-core-e2e-{pid}.exe")
        } else {
            format!("tsubasax-core-e2e-{pid}")
        };
        let bin_path = out_dir.join(bin_name);

        let output = match Command::new("go")
            .current_dir(&core_dir)
            .args([
                "build",
                "-tags",
                "with_tsubasa,with_clash_api,with_gvisor,with_quic",
                "-o",
            ])
            .arg(&bin_path)
            .arg("./cmd/tsubasax-core")
            .output()
        {
            Ok(out) => out,
            Err(err) => panic!("failed to invoke go build for tsubasax-core: {err}"),
        };
        assert!(
            output.status.success(),
            "go build tsubasax-core failed (status={:?}):\nstdout={}\nstderr={}",
            output.status.code(),
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        bin_path
    })
}

fn assert_core_check_passes(core_bin: &Path, config_json: &str) {
    let base = PathBuf::from(env!("CARGO_TARGET_TMPDIR"));
    let _ = std::fs::create_dir_all(&base);
    let Ok(temp) = tempfile::tempdir_in(&base) else {
        panic!("failed to create tempdir for core check");
    };
    let cfg_path = temp.path().join("config.json");
    assert!(std::fs::write(&cfg_path, config_json).is_ok());
    let work_dir = temp.path().join("work");
    let tmp_dir = temp.path().join("tmp");
    assert!(std::fs::create_dir_all(&work_dir).is_ok());
    assert!(std::fs::create_dir_all(&tmp_dir).is_ok());

    let output = match Command::new(core_bin)
        .args(["check", "-c"])
        .arg(&cfg_path)
        .arg("-D")
        .arg(&work_dir)
        .arg("-T")
        .arg(&tmp_dir)
        .output()
    {
        Ok(out) => out,
        Err(err) => panic!("failed to invoke tsubasax-core check: {err}"),
    };
    assert!(
        output.status.success(),
        "tsubasax-core check rejected SSOT config:\nstderr={}\nconfig={config_json}",
        String::from_utf8_lossy(&output.stderr)
    );
}

fn build_rich_test_config() -> AppConfig {
    let mut cfg = AppConfig::default();
    cfg.settings.inbound_mode = UiInboundMode::Tun;
    cfg.settings.outbound_mode = UiOutboundMode::Rule;
    cfg.settings.mixed_port = 7891;
    cfg.settings.dns.bootstrap_server = "223.5.5.5".to_string();
    cfg.settings.dns.direct_protocol = DirectDnsProtocol::Doh;
    cfg.settings.dns.enable_ipv6 = true;
    cfg.settings.dns.disable_fakeip = false;

    let mut auto_node = TsubasaNode::new(
        "Edge-Auto".to_string(),
        "198.51.100.10:443".to_string(),
        "auto-secret".to_string(),
    );
    auto_node.transport = "auto".to_string();
    auto_node.sni = "edge.example.com".to_string();
    auto_node.pin = SAMPLE_PIN.to_string();
    cfg.nodes.push(auto_node);

    let mut tcp_node = TsubasaNode::new(
        "Edge-TCP".to_string(),
        "[2001:db8::1]:443".to_string(),
        "tcp-secret".to_string(),
    );
    tcp_node.transport = "tcp".to_string();
    tcp_node.sni = "tcp.example.com".to_string();
    tcp_node.pin = SAMPLE_PIN.to_string();
    cfg.nodes.push(tcp_node);

    let mut udp_node = TsubasaNode::new(
        "Edge-UDP".to_string(),
        "udp.example.com:8443".to_string(),
        "udp-secret".to_string(),
    );
    udp_node.transport = "udp".to_string();
    udp_node.obfs = true;
    udp_node.obfs_prefix = "tls".to_string();
    udp_node.via = "hop-secret".to_string();
    cfg.nodes.push(udp_node);

    let mut disabled_node = TsubasaNode::new(
        "Disabled-Node".to_string(),
        "198.51.100.99:443".to_string(),
        "ignored".to_string(),
    );
    disabled_node.enabled = false;
    cfg.nodes.push(disabled_node);

    cfg.selected_members
        .insert(GROUP_DEFAULT.to_string(), "Edge-Auto".to_string());
    cfg.custom_groups.push(CustomGroupConfig {
        id: uuid::Uuid::new_v4(),
        tag: "Custom-LB".to_string(),
        group_type: CustomGroupType::Loadbalance,
        outbounds: vec!["Edge-Auto".to_string(), "Edge-TCP".to_string()],
        default_member: None,
        url: Some("https://www.gstatic.com/generate_204".to_string()),
        interval: Some("3m".to_string()),
        tolerance_ms: None,
        strategy: Some("round-robin".to_string()),
        interrupt_exist_connections: true,
    });

    cfg.user_rules.push(UserRule::new(
        RuleMatcherKind::ProcessName,
        "chrome.exe".to_string(),
        GROUP_DEFAULT.to_string(),
        false,
    ));
    cfg.user_rules.push(UserRule::new(
        RuleMatcherKind::DomainSuffix,
        "corp.internal".to_string(),
        OUTBOUND_DIRECT.to_string(),
        false,
    ));
    cfg.user_rules.push(UserRule::new(
        RuleMatcherKind::DomainSuffix,
        "vpn.internal".to_string(),
        GROUP_AI.to_string(),
        false,
    ));
    cfg.user_rules.push(UserRule::new(
        RuleMatcherKind::Domain,
        "ads.example.com".to_string(),
        OUTBOUND_DIRECT.to_string(),
        true,
    ));
    cfg
}

#[tokio::test]
#[allow(clippy::too_many_lines)]
async fn ssot_build_profile_matches_windows_contract_and_passes_core_check() {
    let core_bin = build_real_tsubasax_core_binary();
    let client = CoreSsotClient::new(core_bin.to_path_buf());
    let cfg = build_rich_test_config();
    let paths = ProfileRenderPaths {
        cache_file_path: None,
        ruleset_dir: None,
    };
    let req = AppProfileRequest::from_app_config(&cfg, &paths);

    let Ok(sync_resp) = client.build_profile(&req) else {
        panic!("sync build_profile failed");
    };
    let Ok(async_resp) = client.build_profile_async(&req).await else {
        panic!("async build_profile_async failed");
    };
    assert_eq!(sync_resp, async_resp);
    assert_eq!(
        sync_resp.server_hosts,
        vec![
            "198.51.100.10".to_string(),
            "2001:db8::1".to_string(),
            "udp.example.com".to_string()
        ]
    );

    let Ok(doc) = serde_json::from_str::<Value>(&sync_resp.config_json) else {
        panic!("SSOT build-profile emitted invalid JSON");
    };

    let Some(inbounds) = doc["inbounds"].as_array() else {
        panic!("inbounds missing");
    };
    assert_eq!(inbounds.len(), 2);
    assert_eq!(inbounds[0]["type"], "mixed");
    assert_eq!(inbounds[0]["listen_port"], 7891);
    assert_eq!(inbounds[0]["set_system_proxy"], false);
    assert_eq!(inbounds[1]["type"], "tun");
    assert_eq!(inbounds[1]["dns_mode"], "hijack");
    assert_eq!(inbounds[1]["address"].as_array().map(Vec::len), Some(2));

    let Some(outbounds) = doc["outbounds"].as_array() else {
        panic!("outbounds missing");
    };
    let find_ob = |tag: &str| {
        outbounds
            .iter()
            .find(|o| o["tag"] == tag)
            .unwrap_or_else(|| panic!("missing outbound {tag}"))
    };
    assert!(outbounds.iter().all(|o| o["tag"] != "Disabled-Node"));

    let want_pin_b64 = base64::engine::general_purpose::STANDARD
        .encode(hex::decode(SAMPLE_PIN).unwrap_or_default());

    let primary = find_ob("Edge-Auto::tsubasa");
    assert_eq!(primary["type"], "tsubasa");
    assert_eq!(primary["transport"], "udp");
    assert!(primary.get("tls_pin").is_none());

    let auto_anytls = find_ob("Edge-Auto::anytls");
    assert_eq!(auto_anytls["type"], "anytls");
    assert_eq!(auto_anytls["server"], "198.51.100.10");
    assert_eq!(auto_anytls["server_port"], 443);
    assert_eq!(auto_anytls["password"], "auto-secret");
    assert_eq!(auto_anytls["tls"]["enabled"], true);
    assert_eq!(auto_anytls["tls"]["server_name"], "edge.example.com");
    assert_eq!(
        auto_anytls["tls"]["certificate_public_key_sha256"],
        serde_json::json!([want_pin_b64])
    );

    let auto_fb = find_ob("Edge-Auto");
    assert_eq!(auto_fb["type"], "fallback");
    assert_eq!(
        auto_fb["outbounds"],
        serde_json::json!(["Edge-Auto::tsubasa", "Edge-Auto::anytls"])
    );

    let tcp_ob = find_ob("Edge-TCP");
    assert_eq!(tcp_ob["type"], "anytls");
    assert_eq!(tcp_ob["server"], "2001:db8::1");
    assert_eq!(tcp_ob["server_port"], 443);
    assert_eq!(
        tcp_ob["tls"]["certificate_public_key_sha256"],
        serde_json::json!([want_pin_b64])
    );

    let udp_ob = find_ob("Edge-UDP");
    assert_eq!(udp_ob["type"], "tsubasa");
    assert_eq!(udp_ob["obfs"], true);
    assert_eq!(udp_ob["obfs_prefix"], "tls");
    assert_eq!(udp_ob["via_password"], "hop-secret");

    assert_eq!(find_ob(GROUP_DEFAULT)["default"], "Edge-Auto");
    let custom_lb = find_ob("Custom-LB");
    assert_eq!(custom_lb["type"], "loadbalance");
    assert_eq!(custom_lb["strategy"], "round-robin");
    assert_eq!(custom_lb["interrupt_exist_connections"], true);

    let Some(dns_servers) = doc["dns"]["servers"].as_array() else {
        panic!("dns.servers missing");
    };
    assert!(
        dns_servers
            .iter()
            .any(|s| s["tag"] == DNS_SERVER_LOCAL && s["type"] == "local")
    );
    assert!(
        dns_servers
            .iter()
            .any(|s| s["tag"] == DNS_SERVER_FAKEIP && s["type"] == "fakeip")
    );

    let Some(dns_rules) = doc["dns"]["rules"].as_array() else {
        panic!("dns.rules missing");
    };
    let fakeip_rules: Vec<_> = dns_rules
        .iter()
        .filter(|r| r["server"] == DNS_SERVER_FAKEIP)
        .collect();
    assert_eq!(fakeip_rules.len(), 3);
    for rule in fakeip_rules {
        assert_eq!(rule["rewrite_ttl"], DEFAULT_FAKEIP_TTL);
        assert_eq!(rule["query_type"], serde_json::json!(["A", "AAAA"]));
    }

    let want_suffixes = serde_json::json!(LOCAL_DOMAIN_SUFFIXES);
    assert!(
        dns_rules
            .iter()
            .any(|r| r["server"] == DNS_SERVER_LOCAL && r["domain_suffix"] == want_suffixes)
    );

    let Some(route_rules) = doc["route"]["rules"].as_array() else {
        panic!("route.rules missing");
    };
    assert!(route_rules.iter().any(|r| {
        r["action"] == "resolve"
            && r["server"] == DNS_SERVER_LOCAL
            && r["domain_suffix"] == want_suffixes
    }));
    assert!(
        route_rules
            .iter()
            .any(|r| r["outbound"] == OUTBOUND_DIRECT && r["domain_suffix"] == want_suffixes)
    );
    assert_eq!(doc["experimental"]["cache_file"]["store_fakeip"], true);

    assert_core_check_passes(core_bin, &sync_resp.config_json);
}

#[test]
fn ssot_build_profile_propagates_tag_collision_errors() {
    let core_bin = build_real_tsubasax_core_binary();
    let client = CoreSsotClient::new(core_bin.to_path_buf());

    let mut cfg = AppConfig::default();
    let mut a = TsubasaNode::new(
        "Edge::tsubasa".to_string(),
        "198.51.100.10:443".to_string(),
        "secret-a".to_string(),
    );
    a.transport = "udp".to_string();
    let mut b = TsubasaNode::new(
        "Edge".to_string(),
        "198.51.100.11:443".to_string(),
        "secret-b".to_string(),
    );
    b.transport = "auto".to_string();
    cfg.nodes.push(a);
    cfg.nodes.push(b);

    let req = AppProfileRequest::from_app_config(
        &cfg,
        &ProfileRenderPaths {
            cache_file_path: None,
            ruleset_dir: None,
        },
    );
    let err = client.build_profile(&req);
    assert!(matches!(
        err,
        Err(CoreSsotError::CommandFailed {
            command: "build-profile",
            ..
        })
    ));
    if let Err(e) = err {
        assert!(!e.should_fallback_to_local());
    }
}

#[tokio::test]
async fn ssot_build_delay_probe_omits_fallback_and_passes_core_check() {
    let core_bin = build_real_tsubasax_core_binary();
    let client = CoreSsotClient::new(core_bin.to_path_buf());
    let cfg = build_rich_test_config();
    let req = DelayProbeProfileRequest::from_app_config(
        &cfg,
        &["Edge-Auto".to_string(), "Edge-TCP".to_string()],
        "127.0.0.1:19998",
        "probe-secret",
    );

    let Ok(sync_resp) = client.build_delay_probe(&req) else {
        panic!("sync build_delay_probe failed");
    };
    let Ok(async_resp) = client.build_delay_probe_async(&req).await else {
        panic!("async build_delay_probe_async failed");
    };
    assert_eq!(sync_resp, async_resp);

    let Ok(doc) = serde_json::from_str::<Value>(&sync_resp.config_json) else {
        panic!("SSOT build-delay-probe emitted invalid JSON");
    };
    assert_eq!(doc["inbounds"].as_array().map(Vec::len), Some(0));
    assert_eq!(
        doc["experimental"]["clash_api"]["external_controller"],
        "127.0.0.1:19998"
    );
    assert_eq!(doc["experimental"]["clash_api"]["secret"], "probe-secret");

    let Some(outbounds) = doc["outbounds"].as_array() else {
        panic!("outbounds missing");
    };
    assert!(
        !outbounds
            .iter()
            .any(|o| matches!(o["tag"].as_str(), Some("自动选择" | "故障转移")))
    );
    assert!(outbounds.iter().any(|o| o["tag"] == "Edge-Auto::tsubasa"
        && o["type"] == "tsubasa"
        && o["transport"] == "udp"));
    assert!(
        outbounds
            .iter()
            .any(|o| o["tag"] == "Edge-Auto::anytls" && o["type"] == "anytls")
    );
    assert!(
        outbounds
            .iter()
            .any(|o| o["tag"] == "Edge-Auto" && o["type"] == "fallback")
    );
    assert!(
        outbounds
            .iter()
            .any(|o| o["tag"] == "Edge-TCP" && o["type"] == "anytls")
    );
    assert!(outbounds.iter().all(|o| o["tag"] != "Edge-UDP"));

    assert_core_check_passes(core_bin, &sync_resp.config_json);
}

#[tokio::test]
async fn ssot_uri_subscription_validate_and_format_roundtrip() {
    let core_bin = build_real_tsubasax_core_binary();
    let client = CoreSsotClient::new(core_bin.to_path_buf());

    let raw_uri = format!(
        "tsubasa://my-secret@edge.example.com:8443?transport=auto&obfs=tls&sni=cdn.example.com&pin=SHA256:{SAMPLE_PIN}#%E4%B8%9C%E4%BA%AC01"
    );
    let Ok(node) = client.parse_uri(&raw_uri) else {
        panic!("parse_uri failed");
    };
    assert_eq!(node.name, "东京01");
    assert_eq!(node.server, "edge.example.com:8443");
    assert_eq!(node.password, "my-secret");
    assert_eq!(node.transport, "auto");
    assert!(node.obfs);
    assert_eq!(node.obfs_prefix, "tls");
    assert_eq!(node.sni, "cdn.example.com");
    assert_eq!(node.pin, SAMPLE_PIN);

    let Ok(formatted) = client.format_uri(&node) else {
        panic!("format_uri failed");
    };
    let Ok(reparsed) = client.parse_uri_async(&formatted).await else {
        panic!("parse_uri_async roundtrip failed for {formatted}");
    };
    assert_eq!(reparsed.name, node.name);
    assert_eq!(reparsed.server, node.server);
    assert_eq!(reparsed.password, node.password);
    assert_eq!(reparsed.pin, node.pin);

    let Ok(validated) = client.validate_node(&node) else {
        panic!("validate_node failed");
    };
    assert_eq!(validated.id, node.id);
    assert_eq!(validated.pin, SAMPLE_PIN);

    let mut invalid_look = TsubasaNode::new(
        "BadLook".to_string(),
        "edge.example.com:443".to_string(),
        "secret".to_string(),
    );
    invalid_look.transport = "tcp".to_string();
    invalid_look.look = "tls".to_string();
    invalid_look.sni = "edge.example.com".to_string();
    assert!(matches!(
        client.validate_node(&invalid_look),
        Err(CoreSsotError::CommandFailed {
            command: "validate-node",
            ..
        })
    ));

    let plain_sub = "# comment\ntsubasa://p1@1.1.1.1:443#NodeA\ntsubasa://p2@2.2.2.2:8443?transport=tcp#NodeB\n";
    let b64_sub = base64::engine::general_purpose::STANDARD.encode(plain_sub);
    let Ok(plain_nodes) = client.parse_subscription(plain_sub.as_bytes()) else {
        panic!("parse_subscription plain failed");
    };
    let Ok(b64_nodes) = client.parse_subscription_async(b64_sub.as_bytes()).await else {
        panic!("parse_subscription_async base64 failed");
    };
    assert_eq!(plain_nodes.len(), 2);
    assert_eq!(b64_nodes.len(), 2);
    assert_eq!(b64_nodes[0].name, "NodeA");
    assert_eq!(b64_nodes[1].transport, "tcp");
}

#[test]
fn ssot_missing_binary_signals_local_fallback() {
    let missing = CoreSsotClient::new(PathBuf::from(
        "nonexistent-tsubasax-core-binary-for-fallback-test.exe",
    ));
    let err = missing.parse_uri("tsubasa://pw@1.1.1.1:443#N1");
    assert!(matches!(err, Err(CoreSsotError::BinaryNotFound)));
    if let Err(e) = err {
        assert!(e.should_fallback_to_local());
    }
}

#[tokio::test]
async fn real_core_control_api_delay_probe_returns_promptly_for_fallback_group() {
    use tsubasax_windows_ui::control_api::ControlApiClient;

    let core_bin = build_real_tsubasax_core_binary();

    let Ok(ctrl_listener) = std::net::TcpListener::bind("127.0.0.1:0") else {
        panic!("bind control port failed");
    };
    let Ok(ctrl_addr) = ctrl_listener.local_addr() else {
        panic!("read control addr failed");
    };
    drop(ctrl_listener);

    let secret = "e2e-delay-secret";
    // Use `block` leaf outbounds so the fallback group fails immediately without external network I/O,
    // verifying ControlApiClient::test_nodes_concurrently returns promptly instead of hanging.
    let cfg = serde_json::json!({
        "log": { "level": "warn" },
        "experimental": {
            "clash_api": {
                "external_controller": ctrl_addr.to_string(),
                "secret": secret,
                "default_mode": "Rule"
            }
        },
        "outbounds": [
            { "type": "block", "tag": "Edge::tsubasa" },
            { "type": "block", "tag": "Edge::anytls" },
            {
                "type": "fallback",
                "tag": "Edge",
                "outbounds": ["Edge::tsubasa", "Edge::anytls"],
                "url": "https://www.gstatic.com/generate_204",
                "interval": "3m"
            },
            { "type": "direct", "tag": "direct" }
        ]
    });

    let Ok(temp) = tempfile::tempdir() else {
        panic!("tempdir failed");
    };
    let cfg_path = temp.path().join("delay-e2e.json");
    assert!(std::fs::write(&cfg_path, cfg.to_string()).is_ok());

    let mut child = match tokio::process::Command::new(core_bin)
        .arg("run")
        .arg("-c")
        .arg(&cfg_path)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true)
        .spawn()
    {
        Ok(c) => c,
        Err(err) => panic!("spawn tsubasax-core failed: {err}"),
    };

    let Ok(client) = ControlApiClient::from_addr_and_token(&ctrl_addr.to_string(), secret) else {
        panic!("ControlApiClient init failed");
    };

    let ready_deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
    let mut ready = false;
    while tokio::time::Instant::now() < ready_deadline {
        if client.get_groups().await.is_ok() {
            ready = true;
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(80)).await;
    }
    assert!(ready, "tsubasax-core control api did not become ready");

    let started = std::time::Instant::now();
    let results = client
        .test_nodes_concurrently(
            &["Edge".to_string()],
            "https://www.gstatic.com/generate_204",
            5000,
        )
        .await;
    let elapsed = started.elapsed();

    let _ = child.start_kill();
    let _ = child.wait().await;

    assert!(
        elapsed < std::time::Duration::from_secs(3),
        "delay probe took too long: {elapsed:?}, results={results:?}"
    );
    assert_eq!(results.get("Edge"), Some(&None));
}
