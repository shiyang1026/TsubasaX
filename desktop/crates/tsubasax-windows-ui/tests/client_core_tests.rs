use std::fmt::Write as _;
use std::fs::{self, File};
use std::io::Read as _;
use std::time::Duration;

use base64::Engine as _;
use futures_util::{SinkExt as _, StreamExt as _};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::TcpListener;
use tokio::sync::mpsc;
use tokio_tungstenite::tungstenite::Message;
use tsubasax_windows_ui::control_api::{
    ControlApiClient, RulesetUpdateOutcome, SubscriptionFetchOutcome, fetch_subscription,
};
use tsubasax_windows_ui::diagnostics::{
    LogLevel, LogRingBuffer, export_redacted_bundle, redact_config, redact_text,
};
use tsubasax_windows_ui::model::{
    AppConfig, DirectDnsProtocol, GROUP_AI, GROUP_DEFAULT, LatencyTier,
    MAX_DIAGNOSTIC_BUNDLE_BYTES, OUTBOUND_DIRECT, RuleMatcherKind, SubscriptionSource, TsubasaNode,
    UiInboundMode, UiOutboundMode, UserRule, classify_latency,
};
use tsubasax_windows_ui::profile_gen::{
    DEFAULT_FAKEIP_TTL, DNS_SERVER_BOOTSTRAP, DNS_SERVER_DIRECT, DNS_SERVER_FAKEIP,
    DNS_SERVER_LOCAL, LOCAL_DOMAIN_SUFFIXES, ProfileRenderPaths, build_core_profile_value,
};
use tsubasax_windows_ui::storage::{AppPaths, enforce_dir_budget, load_config, save_config};
use tsubasax_windows_ui::tsubasa_uri::{
    MAX_SUBSCRIPTION_BODY, MAX_SUBSCRIPTION_NODES, TsubasaUriError, format_tsubasa_uri,
    normalize_tls_pin, parse_subscription_body, parse_tsubasa_uri,
};

const SAMPLE_PIN: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

#[test]
fn tsubasa_uri_parse_format_and_validation_boundaries() {
    let raw = format!(
        "tsubasa://my-secret@edge.example.com:8443?transport=auto&obfs=tls&sni=cdn.example.com&pin=SHA256:{SAMPLE_PIN}#Tokyo%2001"
    );
    let Ok(node) = parse_tsubasa_uri(&raw) else {
        panic!("expected valid tsubasa URI to parse");
    };
    assert_eq!(node.name, "Tokyo 01");
    assert_eq!(node.server, "edge.example.com:8443");
    assert_eq!(node.password, "my-secret");
    assert_eq!(node.transport, "auto");
    assert!(node.obfs);
    assert_eq!(node.obfs_prefix, "tls");
    assert_eq!(node.sni, "cdn.example.com");
    assert_eq!(node.pin, SAMPLE_PIN);

    let formatted = format_tsubasa_uri(&node);
    let Ok(reparsed) = parse_tsubasa_uri(&formatted) else {
        panic!("expected formatted URI to re-parse: {formatted}");
    };
    assert_eq!(reparsed.server, node.server);
    assert_eq!(reparsed.password, node.password);
    assert_eq!(reparsed.pin, node.pin);
    assert_eq!(reparsed.name, node.name);

    // IPv6 host + via relay on datagram transport
    let ipv6_uri = "tsubasa://pass:word@[2001:db8::1]:443?transport=udp&via=hop-secret#V6";
    let Ok(v6) = parse_tsubasa_uri(ipv6_uri) else {
        panic!("expected IPv6 tsubasa URI to parse");
    };
    assert_eq!(v6.server, "[2001:db8::1]:443");
    assert_eq!(v6.password, "pass:word");
    assert_eq!(v6.via, "hop-secret");

    // Yamabiko share link compatibility (obfs=quic/dtls + hop port range + percent-encoded CJK name)
    let yamabiko_uri = "tsubasa://secret-key@198.51.100.30:15300?obfs=quic&hop=15000-15999#%E6%97%A5%E6%9C%AC%E4%B8%9C%E4%BA%AC2";
    let Ok(yb) = parse_tsubasa_uri(yamabiko_uri) else {
        panic!("expected yamabiko obfs=quic URI to parse");
    };
    assert_eq!(yb.name, "日本东京2");
    assert_eq!(yb.server, "198.51.100.30:15300");
    assert!(yb.obfs);
    assert_eq!(yb.obfs_prefix, "tls");

    let Ok(dtls) = parse_tsubasa_uri("tsubasa://secret-key@198.51.100.31:15300?obfs=dtls#DTLS")
    else {
        panic!("expected yamabiko obfs=dtls URI to parse");
    };
    assert!(dtls.obfs);
    assert_eq!(dtls.obfs_prefix, "tls");

    // Boundary rejections
    assert_eq!(parse_tsubasa_uri(""), Err(TsubasaUriError::Empty));
    assert!(matches!(
        parse_tsubasa_uri("tsubasa://pass@host:443?sni=a\nb"),
        Err(TsubasaUriError::ControlChars)
    ));
    assert!(matches!(
        parse_tsubasa_uri("https://pass@host:443"),
        Err(TsubasaUriError::UnsupportedScheme(_))
    ));
    assert!(matches!(
        parse_tsubasa_uri("tsubasa://host:443"),
        Err(TsubasaUriError::MissingPassword)
    ));
    assert!(matches!(
        parse_tsubasa_uri("tsubasa://pass@host:443?transport=tcp&via=hop"),
        Err(TsubasaUriError::IncompatibleVia(_))
    ));
    assert!(matches!(
        parse_tsubasa_uri("tsubasa://pass@host:443?look=quic"),
        Err(TsubasaUriError::LookRequiresSni(_))
    ));
    assert!(matches!(
        parse_tsubasa_uri("tsubasa://pass@host:443?look=quic&sni=a.com&obfs=tls"),
        Err(TsubasaUriError::LookIncompatibleObfs(_))
    ));
    assert!(matches!(
        parse_tsubasa_uri(&format!(
            "tsubasa://pass@host:443?look=quic&sni=a.com&pin={SAMPLE_PIN}"
        )),
        Err(TsubasaUriError::LookIncompatiblePin(_))
    ));
    assert!(matches!(
        parse_tsubasa_uri("tsubasa://pass@host:443?transport=tcp&look=tls&sni=a.com"),
        Err(TsubasaUriError::LookIncompatibleTransport(_, _))
    ));
    assert!(
        parse_tsubasa_uri("tsubasa://pass@host:443?transport=faketcp&look=tls&sni=a.com").is_ok()
    );
    assert!(matches!(
        normalize_tls_pin("not-a-sha256"),
        Err(TsubasaUriError::InvalidTlsPin)
    ));
}

#[test]
fn subscription_parser_supports_plain_and_base64_and_enforces_limits() {
    let plain = "# comment\ntsubasa://p1@1.1.1.1:443#NodeA\ntsubasa://p2@2.2.2.2:8443?transport=auto#NodeB\n";
    let Ok(nodes) = parse_subscription_body(plain.as_bytes()) else {
        panic!("plain subscription should parse");
    };
    assert_eq!(nodes.len(), 2);
    assert_eq!(nodes[0].name, "NodeA");
    assert_eq!(nodes[1].transport, "auto");

    let encoded = base64::engine::general_purpose::STANDARD.encode(plain);
    let Ok(decoded_nodes) = parse_subscription_body(encoded.as_bytes()) else {
        panic!("base64 subscription should parse");
    };
    assert_eq!(decoded_nodes.len(), 2);

    let oversized = vec![b'a'; MAX_SUBSCRIPTION_BODY + 1];
    assert_eq!(
        parse_subscription_body(&oversized),
        Err(TsubasaUriError::SubscriptionTooLarge)
    );

    let mut too_many = String::new();
    for i in 0..=MAX_SUBSCRIPTION_NODES {
        let _ = writeln!(too_many, "tsubasa://p@1.1.1.1:443#N{i}");
    }
    assert_eq!(
        parse_subscription_body(too_many.as_bytes()),
        Err(TsubasaUriError::TooManyNodes)
    );
}

#[test]
fn profile_generator_orders_user_rules_before_private_and_rulesets() {
    let Ok(temp) = tempfile::tempdir() else {
        panic!("tempdir failed");
    };
    let rs_dir = temp.path().join("rulesets");
    assert!(fs::create_dir_all(&rs_dir).is_ok());
    assert!(fs::write(rs_dir.join("geosite-cn.srs"), b"SRS").is_ok());
    assert!(fs::write(rs_dir.join("geoip-cn.srs"), b"SRS").is_ok());
    assert!(fs::write(rs_dir.join("geosite-ai.srs"), b"SRS").is_ok());

    let mut cfg = AppConfig::default();
    cfg.settings.inbound_mode = UiInboundMode::Tun;
    cfg.settings.outbound_mode = UiOutboundMode::Rule;
    cfg.settings.dns.enable_ipv6 = true;

    let mut node = TsubasaNode::new(
        "HK-01".to_string(),
        "hk.example.com:443".to_string(),
        "secret-pw".to_string(),
    );
    node.pin = SAMPLE_PIN.to_string();
    node.sni = "hk.example.com".to_string();
    cfg.nodes.push(node);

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

    let paths = ProfileRenderPaths {
        cache_file_path: Some(temp.path().join("cache.db").to_string_lossy().into_owned()),
        ruleset_dir: Some(rs_dir.to_string_lossy().into_owned()),
    };

    let Ok(doc) = build_core_profile_value(&cfg, &paths) else {
        panic!("profile generation should succeed");
    };

    let inbounds = doc["inbounds"].as_array();
    assert_eq!(inbounds.map(Vec::len), Some(2));
    assert_eq!(doc["inbounds"][0]["set_system_proxy"], false);
    assert_eq!(doc["inbounds"][1]["type"], "tun");

    let rules = doc["route"]["rules"].as_array();
    let Some(rules) = rules else {
        panic!("route.rules missing");
    };
    let Some(proc_idx) = rules.iter().position(|r| r.get("process_name").is_some()) else {
        panic!("process_name route rule missing");
    };
    let Some(priv_idx) = rules
        .iter()
        .position(|r| r.get("clash_mode").is_none() && r.get("ip_is_private").is_some())
    else {
        panic!("rule-mode ip_is_private rule missing");
    };
    let Some(ai_idx) = rules.iter().position(|r| r["outbound"] == GROUP_AI) else {
        panic!("geosite-ai route rule missing");
    };
    assert!(proc_idx < priv_idx);
    assert!(priv_idx < ai_idx);
    assert_eq!(doc["dns"]["strategy"], "prefer_ipv4");
    assert_eq!(doc["outbounds"][0]["tls_pin"], SAMPLE_PIN);
}

#[test]
fn profile_generator_expands_auto_and_tcp_nodes_to_anytls() {
    let mut cfg = AppConfig::default();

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

    let paths = ProfileRenderPaths {
        cache_file_path: None,
        ruleset_dir: None,
    };
    let Ok(doc) = build_core_profile_value(&cfg, &paths) else {
        panic!("profile generation should succeed");
    };
    let Some(outbounds) = doc["outbounds"].as_array() else {
        panic!("outbounds array missing");
    };
    let find = |tag: &str| {
        outbounds
            .iter()
            .find(|ob| ob["tag"] == tag)
            .unwrap_or_else(|| panic!("missing outbound {tag}"))
    };

    let want_pin_b64 = base64::engine::general_purpose::STANDARD
        .encode(hex::decode(SAMPLE_PIN).unwrap_or_default());

    let primary = find("Edge-Auto::tsubasa");
    assert_eq!(primary["type"], "tsubasa");
    assert_eq!(primary["transport"], "udp");
    assert!(primary.get("tls_pin").is_none());

    let anytls = find("Edge-Auto::anytls");
    assert_eq!(anytls["type"], "anytls");
    assert_eq!(anytls["server"], "198.51.100.10");
    assert_eq!(anytls["server_port"], 443);
    assert_eq!(anytls["password"], "auto-secret");
    assert_eq!(anytls["min_idle_session"], 1);
    assert_eq!(anytls["tls"]["enabled"], true);
    assert_eq!(anytls["tls"]["server_name"], "edge.example.com");
    assert_eq!(
        anytls["tls"]["certificate_public_key_sha256"],
        serde_json::json!([want_pin_b64])
    );

    let fb = find("Edge-Auto");
    assert_eq!(fb["type"], "fallback");
    assert_eq!(
        fb["outbounds"],
        serde_json::json!(["Edge-Auto::tsubasa", "Edge-Auto::anytls"])
    );

    let direct_tcp = find("Edge-TCP");
    assert_eq!(direct_tcp["type"], "anytls");
    assert_eq!(direct_tcp["server"], "2001:db8::1");
    assert_eq!(direct_tcp["server_port"], 443);
    assert_eq!(direct_tcp["password"], "tcp-secret");
}

#[test]
fn profile_generator_rejects_auto_sub_outbound_tag_collisions() {
    use tsubasax_windows_ui::profile_gen::{ProfileGenError, generate_delay_probe_profile_json};

    let paths = ProfileRenderPaths {
        cache_file_path: None,
        ruleset_dir: None,
    };

    for (first_name, first_transport, second_name, second_transport) in [
        ("Edge", "auto", "Edge::tsubasa", "udp"),
        ("Edge::tsubasa", "udp", "Edge", "auto"),
        ("Edge::anytls", "udp", "Edge", "auto"),
    ] {
        let mut cfg = AppConfig::default();
        let mut a = TsubasaNode::new(
            first_name.to_string(),
            "198.51.100.10:443".to_string(),
            "secret-a".to_string(),
        );
        a.transport = first_transport.to_string();
        let mut b = TsubasaNode::new(
            second_name.to_string(),
            "198.51.100.11:443".to_string(),
            "secret-b".to_string(),
        );
        b.transport = second_transport.to_string();
        cfg.nodes.push(a);
        cfg.nodes.push(b);

        let err = build_core_profile_value(&cfg, &paths);
        assert!(
            matches!(err, Err(ProfileGenError::InvalidNodeTag(_))),
            "expected InvalidNodeTag collision for ({first_name}, {second_name}), got {err:?}"
        );
    }

    let mut dup_cfg = AppConfig::default();
    dup_cfg.nodes.push(TsubasaNode::new(
        "DupNode".to_string(),
        "198.51.100.10:443".to_string(),
        "secret-1".to_string(),
    ));
    dup_cfg.nodes.push(TsubasaNode::new(
        "DupNode".to_string(),
        "198.51.100.11:443".to_string(),
        "secret-2".to_string(),
    ));
    let probe_err = generate_delay_probe_profile_json(&dup_cfg, &[], "127.0.0.1:19999", "tok");
    assert!(matches!(probe_err, Err(ProfileGenError::InvalidNodeTag(_))));
}

#[test]
fn delay_probe_profile_omits_fallback_for_auto_and_keeps_anytls_for_tcp() {
    use tsubasax_windows_ui::profile_gen::generate_delay_probe_profile_json;

    let mut cfg = AppConfig::default();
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
        "198.51.100.11:443".to_string(),
        "tcp-secret".to_string(),
    );
    tcp_node.transport = "tcp".to_string();
    tcp_node.sni = "tcp.example.com".to_string();
    cfg.nodes.push(tcp_node);

    let Ok(raw) =
        generate_delay_probe_profile_json(&cfg, &[], "127.0.0.1:19999", "ephemeral-secret")
    else {
        panic!("delay probe profile generation should succeed");
    };
    let Ok(parsed) = serde_json::from_str::<serde_json::Value>(&raw) else {
        panic!("invalid JSON");
    };
    let Some(outbounds) = parsed["outbounds"].as_array() else {
        panic!("outbounds array missing");
    };
    assert!(
        !outbounds
            .iter()
            .any(|o| matches!(o["type"].as_str(), Some("urltest" | "fallback"))),
        "delay probe must not emit urltest/fallback groups for auto nodes"
    );
    let auto_ob = outbounds
        .iter()
        .find(|o| o["tag"] == "Edge-Auto")
        .unwrap_or_else(|| panic!("Edge-Auto outbound missing"));
    assert_eq!(auto_ob["type"], "tsubasa");
    assert_eq!(auto_ob["transport"], "udp");
    assert!(auto_ob.get("tls_pin").is_none());
    assert!(outbounds.iter().all(|o| o["tag"] != "Edge-Auto::tsubasa"));
    assert!(outbounds.iter().all(|o| o["tag"] != "Edge-Auto::anytls"));

    let tcp_ob = outbounds
        .iter()
        .find(|o| o["tag"] == "Edge-TCP")
        .unwrap_or_else(|| panic!("Edge-TCP outbound missing"));
    assert_eq!(tcp_ob["type"], "anytls");
}

#[test]
fn runtime_snapshot_matches_sub_outbound_telemetry_and_anytls_state() {
    use tsubasax_windows_ui::control_api::{GroupInfo, OutboundTelemetry};
    use tsubasax_windows_ui::model::GROUP_AUTO;
    use tsubasax_windows_ui::runtime::RuntimeSnapshot;

    let mut cfg = AppConfig::default();
    let mut auto_node = TsubasaNode::new(
        "Edge-Auto".to_string(),
        "198.51.100.10:443".to_string(),
        "auto-secret".to_string(),
    );
    auto_node.transport = "auto".to_string();
    let mut tcp_node = TsubasaNode::new(
        "Edge-TCP".to_string(),
        "198.51.100.11:443".to_string(),
        "tcp-secret".to_string(),
    );
    tcp_node.transport = "tcp".to_string();
    cfg.nodes.push(auto_node);
    cfg.nodes.push(tcp_node);

    let mut snap = RuntimeSnapshot::initial(cfg);
    snap.groups = vec![
        GroupInfo {
            tag: GROUP_DEFAULT.to_string(),
            now: GROUP_AUTO.to_string(),
            ..GroupInfo::default()
        },
        GroupInfo {
            tag: GROUP_AUTO.to_string(),
            now: "Edge-Auto".to_string(),
            ..GroupInfo::default()
        },
        GroupInfo {
            tag: "Edge-Auto".to_string(),
            now: "Edge-Auto::tsubasa".to_string(),
            ..GroupInfo::default()
        },
    ];
    snap.telemetry = vec![OutboundTelemetry {
        tag: "Edge-Auto::tsubasa".to_string(),
        active_transport: "udp".to_string(),
        rtt_ms: 28.0,
        ..OutboundTelemetry::default()
    }];

    assert!(!snap.is_active_anytls());
    let Some(tele) = snap.active_telemetry() else {
        panic!("expected ::tsubasa telemetry to match logical Edge-Auto node");
    };
    assert_eq!(tele.tag, "Edge-Auto::tsubasa");

    // When fallback switches to ::anytls without an anytls telemetry entry, active_telemetry
    // must not return stale ::tsubasa telemetry and is_active_anytls must report true.
    snap.groups[2].now = "Edge-Auto::anytls".to_string();
    assert!(snap.is_active_anytls());
    assert!(snap.active_telemetry().is_none());

    // Pure TCP/AnyTLS node also reports is_active_anytls() == true.
    snap.groups[0].now = "Edge-TCP".to_string();
    assert!(snap.is_active_anytls());
    assert!(snap.active_telemetry().is_none());
}

fn build_fakeip_test_profile(configure: impl FnOnce(&mut AppConfig)) -> serde_json::Value {
    let mut cfg = AppConfig::default();
    cfg.settings.dns.bootstrap_server = "223.5.5.5".to_string();
    cfg.nodes.push(TsubasaNode::new(
        "JP-01".to_string(),
        "jp.example.com:443".to_string(),
        "secret-pw".to_string(),
    ));
    cfg.user_rules.push(UserRule::new(
        RuleMatcherKind::DomainSuffix,
        "vpn.internal".to_string(),
        GROUP_AI.to_string(),
        false,
    ));
    configure(&mut cfg);
    let paths = ProfileRenderPaths {
        cache_file_path: None,
        ruleset_dir: None,
    };
    let Ok(doc) = build_core_profile_value(&cfg, &paths) else {
        panic!("profile generation should succeed");
    };
    doc
}

fn find_rule_index(
    rules: &[serde_json::Value],
    pred: impl Fn(&serde_json::Value) -> bool,
    label: &str,
) -> usize {
    let Some(idx) = rules.iter().position(pred) else {
        panic!("{label} missing");
    };
    idx
}

#[test]
fn profile_generator_fakeip_ttl_and_local_domain_bypass() {
    let doc = build_fakeip_test_profile(|cfg| {
        cfg.settings.dns.enable_ipv6 = true;
    });
    let want_suffixes = serde_json::json!(LOCAL_DOMAIN_SUFFIXES);
    let Some(servers) = doc["dns"]["servers"].as_array() else {
        panic!("dns.servers missing");
    };
    assert!(
        servers
            .iter()
            .any(|s| s["tag"] == DNS_SERVER_LOCAL && s["type"] == "local")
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

    let is_local_dns = |r: &serde_json::Value, mode: Option<&str>| {
        r.get("clash_mode").and_then(serde_json::Value::as_str) == mode
            && r["server"] == DNS_SERVER_LOCAL
            && r["domain_suffix"] == want_suffixes
    };
    let direct_local_idx = find_rule_index(
        dns_rules,
        |r| is_local_dns(r, Some("Direct")),
        "Direct local DNS rule",
    );
    let direct_all_idx = find_rule_index(
        dns_rules,
        |r| {
            r["clash_mode"] == "Direct"
                && r["server"] == DNS_SERVER_DIRECT
                && r.get("domain_suffix").is_none()
        },
        "Direct catch-all DNS rule",
    );
    let global_local_idx = find_rule_index(
        dns_rules,
        |r| is_local_dns(r, Some("Global")),
        "Global local DNS rule",
    );
    let global_proxy_idx = find_rule_index(
        dns_rules,
        |r| r["clash_mode"] == "Global" && r.get("domain_suffix").is_none(),
        "Global proxy DNS rule",
    );
    let user_dns_idx = find_rule_index(
        dns_rules,
        |r| r["domain_suffix"] == serde_json::json!(["vpn.internal"]),
        "user proxy DNS rule",
    );
    let local_dns_idx = find_rule_index(
        dns_rules,
        |r| is_local_dns(r, None),
        "rule-mode local DNS rule",
    );
    let fallback_fakeip_idx = find_rule_index(
        dns_rules,
        |r| {
            r.get("clash_mode").is_none()
                && r.get("domain_suffix").is_none()
                && r["server"] == DNS_SERVER_FAKEIP
        },
        "fallback FakeIP DNS rule",
    );
    assert!(direct_local_idx < direct_all_idx);
    assert!(global_local_idx < global_proxy_idx);
    assert!(user_dns_idx < local_dns_idx);
    assert!(local_dns_idx < fallback_fakeip_idx);
}

#[test]
fn profile_generator_local_route_resolve_rules() {
    let doc = build_fakeip_test_profile(|_| {});
    let want_suffixes = serde_json::json!(LOCAL_DOMAIN_SUFFIXES);
    let Some(rules) = doc["route"]["rules"].as_array() else {
        panic!("route.rules missing");
    };
    let is_local_resolve = |r: &serde_json::Value, mode: Option<&str>| {
        r.get("clash_mode").and_then(serde_json::Value::as_str) == mode
            && r["action"] == "resolve"
            && r["server"] == DNS_SERVER_LOCAL
            && r["domain_suffix"] == want_suffixes
    };
    let direct_resolve_idx = find_rule_index(
        rules,
        |r| is_local_resolve(r, Some("Direct")),
        "Direct local resolve rule",
    );
    let direct_out_idx = find_rule_index(
        rules,
        |r| r["clash_mode"] == "Direct" && r["outbound"] == OUTBOUND_DIRECT,
        "Direct outbound rule",
    );
    let global_priv_idx = find_rule_index(
        rules,
        |r| r["clash_mode"] == "Global" && r["ip_is_private"] == true,
        "Global ip_is_private rule",
    );
    let global_default_idx = find_rule_index(
        rules,
        |r| r["clash_mode"] == "Global" && r["outbound"] == GROUP_DEFAULT,
        "Global default rule",
    );
    let user_idx = find_rule_index(
        rules,
        |r| {
            r.get("clash_mode").is_none()
                && r["domain_suffix"] == serde_json::json!(["vpn.internal"])
        },
        "user route rule",
    );
    let rule_resolve_idx = find_rule_index(
        rules,
        |r| is_local_resolve(r, None),
        "rule-mode local resolve rule",
    );
    let rule_direct_idx = find_rule_index(
        rules,
        |r| {
            r.get("clash_mode").is_none()
                && r["outbound"] == OUTBOUND_DIRECT
                && r["domain_suffix"] == want_suffixes
        },
        "rule-mode local direct rule",
    );
    assert!(direct_resolve_idx < direct_out_idx);
    assert!(global_priv_idx < global_default_idx);
    assert!(user_idx < rule_resolve_idx);
    assert!(rule_resolve_idx < rule_direct_idx);
}

#[test]
fn profile_generator_local_dns_server_modes_and_disable_fakeip() {
    let want_suffixes = serde_json::json!(LOCAL_DOMAIN_SUFFIXES);
    let local_doc = build_fakeip_test_profile(|cfg| {
        cfg.settings.dns.direct_protocol = DirectDnsProtocol::Local;
        cfg.settings.dns.disable_fakeip = true;
    });
    let Some(servers) = local_doc["dns"]["servers"].as_array() else {
        panic!("dns.servers missing");
    };
    assert!(!servers.iter().any(|s| s["tag"] == DNS_SERVER_LOCAL));
    let Some(dns_rules) = local_doc["dns"]["rules"].as_array() else {
        panic!("dns.rules missing");
    };
    assert!(!dns_rules.iter().any(|r| r["server"] == DNS_SERVER_FAKEIP));
    let has_dup_direct = dns_rules
        .iter()
        .any(|r| r["clash_mode"] == "Direct" && r["domain_suffix"] == want_suffixes);
    assert!(!has_dup_direct);
    let uses_direct_for_local = dns_rules.iter().any(|r| {
        r.get("clash_mode").is_none()
            && r["server"] == DNS_SERVER_DIRECT
            && r["domain_suffix"] == want_suffixes
    });
    assert!(uses_direct_for_local);

    let default_doc = build_fakeip_test_profile(|cfg| {
        cfg.settings.dns.bootstrap_server.clear();
    });
    let Some(default_rules) = default_doc["dns"]["rules"].as_array() else {
        panic!("default dns.rules missing");
    };
    let uses_bootstrap_for_local = default_rules.iter().any(|r| {
        r.get("clash_mode").is_none()
            && r["server"] == DNS_SERVER_BOOTSTRAP
            && r["domain_suffix"] == want_suffixes
    });
    assert!(uses_bootstrap_for_local);
}

#[test]
fn storage_atomic_write_and_corruption_fallback_and_budget_pruning() {
    let Ok(temp) = tempfile::tempdir() else {
        panic!("tempdir failed");
    };
    let paths = AppPaths::from_root_dir(temp.path(), true);

    let mut cfg = AppConfig::default();
    cfg.nodes.push(TsubasaNode::new(
        "SG-01".to_string(),
        "sg.example.com:443".to_string(),
        "pw".to_string(),
    ));
    assert!(save_config(&paths, &cfg).is_ok());

    let Ok(loaded) = load_config(&paths) else {
        panic!("load_config failed");
    };
    assert!(!loaded.recovered_from_backup);
    assert_eq!(loaded.config.nodes.len(), 1);

    // Corrupt primary config.json -> must fall back to config.last-good.json
    assert!(fs::write(paths.config_path(), "{corrupted-json").is_ok());
    let Ok(recovered) = load_config(&paths) else {
        panic!("fallback load_config failed");
    };
    assert!(recovered.recovered_from_backup);
    assert!(recovered.warning.is_some());
    assert_eq!(recovered.config.nodes.len(), 1);

    // Budget pruning removes oldest non-protected files while preserving protected ones
    let cache_dir = temp.path().join("prune-test");
    assert!(fs::create_dir_all(&cache_dir).is_ok());
    assert!(fs::write(cache_dir.join("old.log"), vec![b'x'; 200]).is_ok());
    std::thread::sleep(Duration::from_millis(20));
    assert!(fs::write(cache_dir.join("new.log"), vec![b'y'; 200]).is_ok());
    assert!(fs::write(cache_dir.join("protected.srs"), vec![b'z'; 200]).is_ok());

    let Ok(removed) = enforce_dir_budget(&cache_dir, 250, None, &["protected.srs"]) else {
        panic!("enforce_dir_budget failed");
    };
    assert_eq!(removed, 1);
    assert!(!cache_dir.join("old.log").exists());
    assert!(cache_dir.join("new.log").exists());
    assert!(cache_dir.join("protected.srs").exists());
}

#[test]
fn diagnostics_redacts_all_secrets_and_caps_zip_bundle() {
    let sample = "GET https://ctrl.example.com/sub/super-secret-sub-token?token=ws_tok_123 \
                  https://basicuser:basicpass@sub.example.com/list \
                  Authorization: Bearer bearer_xyz_999 \
                  password=\"quoted-pw-1\" psk='quoted-psk-2' \
                  tsubasa://node-pass-999@1.2.3.4:443?via=relay-key-777#N1 \
                  {\"password\": \"json-pw-1\", \"psk\": \"hex-psk-2\", \"secret\": \"api-sec-3\", \"token\": \"tok-4\"} \
                  {\\\"password\\\": \\\"escaped-pw-5\\\"}";
    let cleaned = redact_text(sample);
    for forbidden in [
        "super-secret-sub-token",
        "basicpass",
        "ws_tok_123",
        "bearer_xyz_999",
        "quoted-pw-1",
        "quoted-psk-2",
        "node-pass-999",
        "relay-key-777",
        "json-pw-1",
        "hex-psk-2",
        "api-sec-3",
        "tok-4",
        "escaped-pw-5",
    ] {
        assert!(
            !cleaned.contains(forbidden),
            "secret leaked in redacted text: {forbidden} -> {cleaned}"
        );
    }

    let Ok(temp) = tempfile::tempdir() else {
        panic!("tempdir failed");
    };
    let paths = AppPaths::from_root_dir(temp.path(), true);
    assert!(paths.ensure_dirs().is_ok());
    assert!(
        fs::write(
            paths.log_dir.join("core.log"),
            "Authorization: Bearer topsecret123 tsubasa://hiddenpw@8.8.8.8:443"
        )
        .is_ok()
    );

    let mut cfg = AppConfig::default();
    let mut node = TsubasaNode::new(
        "JP-01".to_string(),
        "jp.example.com:443".to_string(),
        "node-secret-pw".to_string(),
    );
    node.via = "via-secret-pw".to_string();
    cfg.nodes.push(node);
    cfg.subscriptions.push(SubscriptionSource::new(
        "Main".to_string(),
        "https://control.example.com/sub/my-live-sub-token".to_string(),
    ));

    let redacted_cfg = redact_config(&cfg);
    assert_eq!(redacted_cfg.nodes[0].password, "<redacted>");
    assert_eq!(redacted_cfg.nodes[0].via, "<redacted>");
    assert!(
        !redacted_cfg.subscriptions[0]
            .url
            .contains("my-live-sub-token")
    );

    let mut logs = LogRingBuffer::default();
    logs.push(
        LogLevel::Info,
        "ui",
        "connecting with Bearer live-bearer-999",
    );

    // Writing diag.zip inside log_dir must never recursively include itself or other .zip files.
    let zip_path = paths.log_dir.join("diag.zip");
    let Ok(report) = export_redacted_bundle(&zip_path, &paths, &cfg, &logs, "Helper OK") else {
        panic!("export_redacted_bundle failed");
    };
    assert!(report.total_uncompressed_bytes <= MAX_DIAGNOSTIC_BUNDLE_BYTES);
    assert_eq!(report.archived_files, 4);

    let Ok(file) = File::open(&zip_path) else {
        panic!("open zip failed");
    };
    let Ok(mut archive) = zip::ZipArchive::new(file) else {
        panic!("parse zip failed");
    };
    for i in 0..archive.len() {
        let Ok(mut entry) = archive.by_index(i) else {
            panic!("read zip entry failed");
        };
        let mut content = String::new();
        assert!(entry.read_to_string(&mut content).is_ok());
        for secret in [
            "topsecret123",
            "hiddenpw",
            "node-secret-pw",
            "via-secret-pw",
            "my-live-sub-token",
            "live-bearer-999",
        ] {
            assert!(
                !content.contains(secret),
                "secret {secret} leaked in zip entry {}",
                entry.name()
            );
        }
    }
}

#[test]
fn latency_tier_classification_matches_spec() {
    assert_eq!(classify_latency(Some(45)), LatencyTier::Good);
    assert_eq!(classify_latency(Some(308)), LatencyTier::Good);
    assert_eq!(classify_latency(Some(499)), LatencyTier::Good);
    assert_eq!(classify_latency(Some(500)), LatencyTier::Fair);
    assert_eq!(classify_latency(Some(999)), LatencyTier::Fair);
    assert_eq!(classify_latency(Some(1000)), LatencyTier::Poor);
    assert_eq!(classify_latency(Some(0)), LatencyTier::Timeout);
    assert_eq!(classify_latency(None), LatencyTier::Timeout);
}

#[tokio::test]
#[allow(clippy::too_many_lines)]
async fn control_api_http_ws_and_subscription_fetch_work_end_to_end() {
    let Ok(listener) = TcpListener::bind("127.0.0.1:0").await else {
        panic!("bind mock server failed");
    };
    let Ok(addr) = listener.local_addr() else {
        panic!("local_addr failed");
    };

    let server_task = tokio::spawn(async move {
        for _ in 0..14 {
            let Ok((mut stream, _)) = listener.accept().await else {
                break;
            };
            tokio::spawn(async move {
                let mut buf = [0_u8; 4096];
                let Ok(n) = stream.peek(&mut buf).await else {
                    return;
                };
                let req_text = String::from_utf8_lossy(&buf[..n]).into_owned();
                let first_line = req_text.lines().next().unwrap_or_default().to_string();

                if first_line.starts_with("GET /traffic?") {
                    if let Ok(mut ws) = tokio_tungstenite::accept_async(stream).await {
                        let _ = ws
                            .send(Message::Text(r#"{"up":1234,"down":5678}"#.into()))
                            .await;
                        let _ = ws.close(None).await;
                        while ws.next().await.is_some() {}
                    }
                    return;
                }

                let _ = stream.read(&mut buf).await;
                let (status, extra_headers, body) = if first_line.starts_with("GET /sub/valid") {
                    if req_text.contains("if-none-match: \"v1\"")
                        || req_text.contains("If-None-Match: \"v1\"")
                    {
                        ("304 Not Modified", "", "")
                    } else {
                        (
                            "200 OK",
                            "ETag: \"v1\"\r\n",
                            "tsubasa://subpw@1.2.3.4:443#SubNode1\n",
                        )
                    }
                } else if !req_text.contains("Bearer test-secret") {
                    ("401 Unauthorized", "", r#"{"message":"unauthorized"}"#)
                } else if first_line.starts_with("GET /tsubasax/groups") {
                    (
                        "200 OK",
                        "",
                        r#"{"groups":[{"tag":"默认出口","type":"selector","display_type":"手动选择","now":"HK-01","all":["自动选择","HK-01"],"udp":true,"delays":{"HK-01":42}}]}"#,
                    )
                } else if first_line.starts_with("GET /tsubasax/tsubasa/telemetry") {
                    (
                        "200 OK",
                        "",
                        r#"{"outbounds":[{"tag":"HK-01","active_transport":"udp","rtt_ms":35.5,"loss_rate":0.01,"fec_enabled":true,"fec_repair_rate":0.005,"secured":true}]}"#,
                    )
                } else if first_line.starts_with("GET /connections") {
                    // Go sing-box returns null for empty slices; ensure client decodes cleanly.
                    (
                        "200 OK",
                        "",
                        r#"{"downloadTotal":100,"uploadTotal":50,"connections":null}"#,
                    )
                } else if first_line.starts_with("POST /tsubasax/rulesets/update?tag=geosite-cn") {
                    (
                        "200 OK",
                        "",
                        r#"{"ruleset":{"tag":"geosite-cn","origin":"remote","size":1024}}"#,
                    )
                } else if first_line.starts_with("GET /proxies/") && first_line.contains("/delay") {
                    ("200 OK", "", r#"{"delay":88}"#)
                } else if first_line.starts_with("PATCH /configs")
                    || first_line.starts_with("PUT /proxies/")
                {
                    ("204 No Content", "", "")
                } else {
                    ("404 Not Found", "", "")
                };

                let response = format!(
                    "HTTP/1.1 {status}\r\nContent-Type: application/json\r\n{extra_headers}Content-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
                let _ = stream.write_all(response.as_bytes()).await;
            });
        }
    });

    let Ok(client) = ControlApiClient::from_addr_and_token(&addr.to_string(), "test-secret") else {
        panic!("create client failed");
    };

    let Ok(groups) = client.get_groups().await else {
        panic!("get_groups failed");
    };
    assert_eq!(groups.len(), 1);
    assert_eq!(groups[0].now, "HK-01");

    let Ok(conns) = client.get_connections().await else {
        panic!("get_connections with null array should succeed");
    };
    assert!(conns.connections.is_empty());
    assert_eq!(conns.download_total, 100);

    let Ok(rs_out) = client.update_rulesets(Some("geosite-cn")).await else {
        panic!("single-tag update_rulesets should succeed");
    };
    assert!(matches!(
        rs_out,
        RulesetUpdateOutcome::Single(ref rec) if rec.tag == "geosite-cn" && rec.origin == "remote"
    ));

    let Ok(tele) = client.get_tsubasa_telemetry(None).await else {
        panic!("get_tsubasa_telemetry failed");
    };
    assert_eq!(tele.len(), 1);
    assert_eq!(tele[0].active_transport, "udp");

    assert!(
        client
            .patch_outbound_mode(UiOutboundMode::Global)
            .await
            .is_ok()
    );
    assert!(
        client
            .select_group_member(GROUP_DEFAULT, "HK-01")
            .await
            .is_ok()
    );

    let delays = client
        .test_nodes_concurrently(&["HK-01".to_string()], "https://example.com", 2000)
        .await;
    assert_eq!(delays.get("HK-01"), Some(&Some(88)));

    let (tx, mut rx) = mpsc::channel(4);
    assert!(client.stream_traffic(tx).await.is_ok());
    let tick = rx.recv().await;
    assert_eq!(tick.map(|t| (t.up, t.down)), Some((1234, 5678)));

    // Subscription fetch: 200 -> Updated, then 304 -> NotModified
    let sub_url = format!("http://{addr}/sub/valid");
    let Ok(outcome) = fetch_subscription(&sub_url, None).await else {
        panic!("fetch_subscription 200 failed");
    };
    let SubscriptionFetchOutcome::Updated { nodes, etag, .. } = outcome else {
        panic!("expected Updated outcome");
    };
    assert_eq!(nodes.len(), 1);
    assert_eq!(etag.as_deref(), Some("\"v1\""));

    let Ok(not_mod) = fetch_subscription(&sub_url, etag.as_deref()).await else {
        panic!("fetch_subscription 304 failed");
    };
    assert_eq!(
        not_mod,
        SubscriptionFetchOutcome::NotModified { user_info: None }
    );

    // Reject unsupported scheme
    assert!(
        fetch_subscription("file:///etc/passwd", None)
            .await
            .is_err()
    );

    server_task.abort();
}

#[test]
fn rule_validation_orphaned_disable_and_debug_redaction() {
    use tsubasax_windows_ui::model::{
        GROUP_DEFAULT, OUTBOUND_DIRECT, RuleMatcherKind, UserRule, is_valid_ip_cidr,
    };

    assert!(is_valid_ip_cidr("10.0.0.0/8"));
    assert!(is_valid_ip_cidr("2001:db8::/32"));
    assert!(!is_valid_ip_cidr("10.0.0.0/33"));
    assert!(!is_valid_ip_cidr("2001:db8::/129"));
    assert!(!is_valid_ip_cidr("not-an-ip/24"));
    assert!(!is_valid_ip_cidr("10.0.0.1"));

    let mut cfg = AppConfig::default();
    let mut node = TsubasaNode::new(
        "Tokyo-01".to_string(),
        "1.2.3.4:15300".to_string(),
        "pw".to_string(),
    );
    node.enabled = true;
    cfg.nodes.push(node);

    assert!(cfg.is_valid_rule_outbound(GROUP_DEFAULT));
    assert!(cfg.is_valid_rule_outbound(OUTBOUND_DIRECT));
    assert!(cfg.is_valid_rule_outbound("Tokyo-01"));
    assert!(!cfg.is_valid_rule_outbound("Missing-Node"));

    cfg.user_rules.push(UserRule::new(
        RuleMatcherKind::DomainSuffix,
        "example.com".to_string(),
        "Tokyo-01".to_string(),
        false,
    ));
    cfg.user_rules.push(UserRule::new(
        RuleMatcherKind::DomainSuffix,
        "safe.com".to_string(),
        GROUP_DEFAULT.to_string(),
        false,
    ));
    cfg.user_rules.push(UserRule::new(
        RuleMatcherKind::DomainSuffix,
        "ads.example".to_string(),
        "REJECT".to_string(),
        true,
    ));

    // Removing the referenced node automatically disables only the orphaned rule.
    cfg.nodes.clear();
    let disabled = cfg.disable_orphaned_user_rules();
    assert_eq!(disabled, 1);
    assert!(!cfg.user_rules[0].enabled);
    assert!(cfg.user_rules[1].enabled);
    assert!(cfg.user_rules[2].enabled);

    // ControlApiClient Debug implementation must redact bearer_token.
    let Ok(client) = ControlApiClient::from_addr_and_token("127.0.0.1:9090", "super-secret-token")
    else {
        panic!("construct ControlApiClient failed");
    };
    let debug_str = format!("{client:?}");
    assert!(debug_str.contains("[REDACTED]"));
    assert!(!debug_str.contains("super-secret-token"));
}

#[test]
fn font_size_clamping_speed_split_and_uptime_boundaries() {
    use std::time::Duration;

    use tsubasax_windows_ui::i18n::{format_uptime, split_speed};
    use tsubasax_windows_ui::model::{MAX_UI_FONT_SIZE, MIN_UI_FONT_SIZE, clamp_ui_font_size};

    assert_eq!(clamp_ui_font_size(0), MIN_UI_FONT_SIZE);
    assert_eq!(clamp_ui_font_size(11), MIN_UI_FONT_SIZE);
    assert_eq!(clamp_ui_font_size(12), 12);
    assert_eq!(clamp_ui_font_size(16), 16);
    assert_eq!(clamp_ui_font_size(MAX_UI_FONT_SIZE), MAX_UI_FONT_SIZE);
    assert_eq!(clamp_ui_font_size(MAX_UI_FONT_SIZE + 1), MAX_UI_FONT_SIZE);
    assert_eq!(clamp_ui_font_size(255), MAX_UI_FONT_SIZE);

    assert_eq!(split_speed(0), ("0".to_string(), "B/s"));
    assert_eq!(split_speed(512), ("512".to_string(), "B/s"));
    assert_eq!(split_speed(1536), ("1.5".to_string(), "KiB/s"));
    assert_eq!(split_speed(2 * 1024 * 1024), ("2.0".to_string(), "MiB/s"));
    assert_eq!(
        split_speed(3 * 1024 * 1024 * 1024),
        ("3.00".to_string(), "GiB/s")
    );

    assert_eq!(format_uptime(Duration::from_secs(0)), "00:00:00");
    assert_eq!(format_uptime(Duration::from_secs(59)), "00:00:59");
    assert_eq!(format_uptime(Duration::from_secs(3661)), "01:01:01");
    assert_eq!(format_uptime(Duration::from_secs(100 * 3600)), "100:00:00");
}

#[test]
fn service_probe_trace_parsing_and_response_classification() {
    use tsubasax_windows_ui::service_probe::{
        ServiceCheckKind, ServiceProbeStatus, classify_probe_response, parse_cloudflare_trace,
    };

    let (ip, loc) = parse_cloudflare_trace("fl=123f\nip=103.169.216.139\nloc=HK\ntls=TLSv1.3\n");
    assert_eq!(ip.as_deref(), Some("103.169.216.139"));
    assert_eq!(loc.as_deref(), Some("HK"));

    let (status, region, _) = classify_probe_response(
        ServiceCheckKind::CloudflareTraceAi,
        200,
        "https://chatgpt.com/cdn-cgi/trace",
        "ip=103.169.216.139\nloc=HK\n",
        180,
    );
    assert_eq!(status, ServiceProbeStatus::RegionUnsupported);
    assert_eq!(region.as_deref(), Some("HK"));

    let (status_jp, region_jp, _) = classify_probe_response(
        ServiceCheckKind::CloudflareTraceAi,
        200,
        "https://chatgpt.com/cdn-cgi/trace",
        "ip=45.89.232.137\nloc=JP\n",
        210,
    );
    assert_eq!(status_jp, ServiceProbeStatus::Available { latency_ms: 210 });
    assert_eq!(region_jp.as_deref(), Some("JP"));

    let (nf_orig, _, _) = classify_probe_response(
        ServiceCheckKind::NetflixTitle,
        404,
        "https://www.netflix.com/title/81280792",
        "",
        420,
    );
    assert_eq!(
        nf_orig,
        ServiceProbeStatus::OriginalsOnly { latency_ms: 420 }
    );

    let (disney_blocked, _, _) = classify_probe_response(
        ServiceCheckKind::DisneyWeb,
        403,
        "https://www.disneyplus.com/",
        "",
        300,
    );
    assert_eq!(disney_blocked, ServiceProbeStatus::Blocked);

    let (bad_trace, _, _) = classify_probe_response(
        ServiceCheckKind::CloudflareTraceAi,
        200,
        "https://chatgpt.com/cdn-cgi/trace",
        "<html>captive portal</html>",
        100,
    );
    assert_eq!(bad_trace, ServiceProbeStatus::Failed);
}

#[test]
fn region_flag_inference_and_ephemeral_delay_probe_profile() {
    use tsubasax_windows_ui::profile_gen::generate_delay_probe_profile_json;
    use tsubasax_windows_ui::region_flag::{flag_asset_path, infer_country_code};

    assert_eq!(infer_country_code("日本东京"), Some("jp"));
    assert_eq!(infer_country_code("HK-156Relay-443"), Some("hk"));
    assert_eq!(infer_country_code("US-LV-HY2-443"), Some("us"));
    assert_eq!(infer_country_code("🇸🇬 Singapore 01"), Some("sg"));
    assert_eq!(infer_country_code("UK"), Some("gb"));
    assert_eq!(infer_country_code("direct"), Some("cn"));
    assert_eq!(infer_country_code("自动选择"), None);
    assert_eq!(flag_asset_path("JP").as_deref(), Some("flags/jp.svg"));

    let mut cfg = AppConfig::default();
    let mut node = TsubasaNode::new(
        "日本东京".to_string(),
        "45.89.232.137:15300".to_string(),
        "pw".to_string(),
    );
    node.enabled = true;
    cfg.nodes.push(node);

    // Regression assertions for P2-1 region flag edge cases
    assert_eq!(infer_country_code("US-Direct-01"), Some("us"));
    assert_eq!(infer_country_code("HK-Direct-443"), Some("hk"));
    assert_eq!(infer_country_code("direct"), Some("cn"));
    assert_eq!(infer_country_code("50GB-Node"), None);
    assert_eq!(infer_country_code("My Node"), None);
    assert_eq!(infer_country_code("Server in Pool"), None);
    assert_eq!(infer_country_code("上海港"), Some("cn"));
    assert_eq!(infer_country_code("Indiana-01"), None);

    let targets = vec!["日本东京".to_string()];
    let Ok(raw) =
        generate_delay_probe_profile_json(&cfg, &targets, "127.0.0.1:19999", "ephemeral-secret")
    else {
        panic!("generate_delay_probe_profile_json failed");
    };
    let Ok(parsed) = serde_json::from_str::<serde_json::Value>(&raw) else {
        panic!("invalid JSON");
    };
    assert_eq!(parsed["inbounds"].as_array().map(Vec::len), Some(0));
    assert_eq!(
        parsed["experimental"]["clash_api"]["external_controller"].as_str(),
        Some("127.0.0.1:19999")
    );
    assert_eq!(
        parsed["experimental"]["clash_api"]["secret"].as_str(),
        Some("ephemeral-secret")
    );
    let Some(outbounds) = parsed["outbounds"].as_array() else {
        panic!("outbounds array missing");
    };
    assert!(
        !outbounds
            .iter()
            .any(|o| matches!(o["type"].as_str(), Some("urltest" | "fallback"))),
        "ephemeral delay probe config must not emit auto-probing urltest/fallback groups"
    );
}

fn setup_test_tempdir() -> tempfile::TempDir {
    // Use CARGO_TARGET_TMPDIR instead of OS %TEMP% because Windows CI service accounts
    // map %TEMP% to C:\Windows\Temp, which setup_engine intentionally rejects as WINDIR.
    let base = std::path::PathBuf::from(env!("CARGO_TARGET_TMPDIR"));
    let _ = std::fs::create_dir_all(&base);
    match tempfile::tempdir_in(&base) {
        Ok(dir) => dir,
        Err(err) => panic!("tempdir_in({}) failed: {err}", base.display()),
    }
}

#[test]
fn setup_engine_validates_paths_and_safety_guards() {
    use tsubasax_windows_ui::setup_engine::{
        APP_CORE_EXE, APP_HELPER_EXE, APP_UI_EXE, InstallOptions, preflight_install_dir,
        run_transactional_install, validate_install_path,
    };

    assert!(validate_install_path("").is_err());
    if cfg!(windows) {
        assert!(validate_install_path(r"C:\").is_err());
        assert!(validate_install_path(r"C:\\Windows").is_err());
        assert!(validate_install_path(r"C:\Users\demo\.").is_err());
        assert!(validate_install_path(r"C:\Users\demo\CON").is_err());
        assert!(validate_install_path(r"C:\Users\demo\CON .txt").is_err());
        assert!(validate_install_path(r"C:\Users\demo\COM1.txt").is_err());
        assert!(validate_install_path(r"C:\Users\demo\bad*dir").is_err());
        assert!(validate_install_path(r"C:\Users\demo\trailing.").is_err());
        if let Ok(profile) = std::env::var("USERPROFILE") {
            assert!(validate_install_path(&profile).is_err());
            assert!(validate_install_path(&format!(r"{profile}\.")).is_err());
        }
    }

    let tmp = setup_test_tempdir();
    let payload = tmp.path().join("payload");
    let foreign = tmp.path().join("foreign");
    let portable_dir = tmp.path().join("portable");

    assert!(std::fs::create_dir_all(&payload).is_ok());
    assert!(std::fs::create_dir_all(&foreign).is_ok());
    assert!(std::fs::create_dir_all(&portable_dir).is_ok());
    assert!(std::fs::write(payload.join(APP_UI_EXE), b"ui-v1").is_ok());
    assert!(std::fs::write(payload.join(APP_HELPER_EXE), b"helper-v1").is_ok());
    assert!(std::fs::write(payload.join(APP_CORE_EXE), b"core-v1").is_ok());
    assert!(std::fs::write(foreign.join("unrelated.txt"), b"keep").is_ok());
    assert!(std::fs::write(portable_dir.join(APP_UI_EXE), b"ui").is_ok());
    assert!(std::fs::write(portable_dir.join(APP_HELPER_EXE), b"helper").is_ok());
    assert!(std::fs::write(portable_dir.join(".portable"), b"").is_ok());

    assert!(preflight_install_dir(&foreign.to_string_lossy(), None, 1024, false).is_err());
    assert!(preflight_install_dir(&portable_dir.to_string_lossy(), None, 1024, false).is_err());

    let nested_err = run_transactional_install(
        &InstallOptions {
            payload_dir: payload.clone(),
            target_dir: payload.join("TsubasaX"),
            create_desktop_shortcut: false,
            install_helper_service: false,
            sandbox_mode: true,
        },
        |_| {},
    );
    assert!(nested_err.is_err());
}

#[test]
fn setup_engine_runs_transactional_install_upgrade_and_uninstall() {
    use tsubasax_windows_ui::setup_engine::{
        APP_CORE_EXE, APP_HELPER_EXE, APP_UI_EXE, InstallOptions, UninstallOptions,
        run_safe_uninstall, run_transactional_install,
    };

    let tmp = setup_test_tempdir();
    let payload = tmp.path().join("payload");
    let empty_target = tmp.path().join("TsubasaXEmptyFresh");
    let target = tmp.path().join("TsubasaXInstall");
    let fake_user_data = tmp.path().join("FakeAppData");

    assert!(std::fs::create_dir_all(&payload).is_ok());
    assert!(std::fs::create_dir_all(&empty_target).is_ok());
    assert!(std::fs::create_dir_all(&fake_user_data).is_ok());
    assert!(std::fs::write(payload.join(APP_UI_EXE), b"ui-v1").is_ok());
    assert!(std::fs::write(payload.join(APP_HELPER_EXE), b"helper-v1").is_ok());
    assert!(std::fs::write(payload.join(APP_CORE_EXE), b"core-v1").is_ok());
    assert!(std::fs::write(fake_user_data.join("config.json"), b"{}").is_ok());

    let empty_receipt = match run_transactional_install(
        &InstallOptions {
            payload_dir: payload.clone(),
            target_dir: empty_target.clone(),
            create_desktop_shortcut: false,
            install_helper_service: false,
            sandbox_mode: true,
        },
        |_| {},
    ) {
        Ok(receipt) => receipt,
        Err(err) => panic!("empty dir fresh install failed: {err:?}"),
    };
    assert!(!empty_receipt.upgraded);

    let sandbox_skip = run_safe_uninstall(
        &UninstallOptions {
            install_dir: empty_target,
            remove_user_data: true,
            sandbox_mode: true,
            user_data_dirs_override: None,
        },
        |_| {},
    );
    assert!(sandbox_skip.completed);
    assert!(
        sandbox_skip
            .warnings
            .iter()
            .any(|w| w.contains("沙箱自测模式"))
    );

    let install_opts = InstallOptions {
        payload_dir: payload.clone(),
        target_dir: target.clone(),
        create_desktop_shortcut: false,
        install_helper_service: false,
        sandbox_mode: true,
    };
    let receipt = match run_transactional_install(&install_opts, |_| {}) {
        Ok(receipt) => receipt,
        Err(err) => panic!("fresh transactional install failed: {err:?}"),
    };
    assert!(!receipt.upgraded);
    assert_eq!(receipt.files_installed, 3);
    assert!(target.join(APP_UI_EXE).is_file());

    assert!(std::fs::write(payload.join(APP_UI_EXE), b"ui-v2").is_ok());
    let upgrade_receipt = match run_transactional_install(&install_opts, |_| {}) {
        Ok(receipt) => receipt,
        Err(err) => panic!("in-place upgrade failed: {err:?}"),
    };
    assert!(upgrade_receipt.upgraded);
    let Ok(updated_bytes) = std::fs::read(target.join(APP_UI_EXE)) else {
        panic!("read upgraded ui failed");
    };
    assert_eq!(updated_bytes, b"ui-v2");

    let keep_report = run_safe_uninstall(
        &UninstallOptions {
            install_dir: target.clone(),
            remove_user_data: false,
            sandbox_mode: true,
            user_data_dirs_override: Some(vec![fake_user_data.clone()]),
        },
        |_| {},
    );
    assert!(keep_report.completed);
    assert!(!target.exists());
    assert!(fake_user_data.join("config.json").is_file());

    assert!(run_transactional_install(&install_opts, |_| {}).is_ok());
    let clean_report = run_safe_uninstall(
        &UninstallOptions {
            install_dir: target.clone(),
            remove_user_data: true,
            sandbox_mode: true,
            user_data_dirs_override: Some(vec![fake_user_data.clone()]),
        },
        |_| {},
    );
    assert!(clean_report.completed);
    assert!(!target.exists());
    assert!(!fake_user_data.exists());
    assert!(clean_report.format_report().contains("已完成"));
}

#[test]
fn legacy_config_migrates_untouched_font_size_and_keeps_explicit_choice() {
    use tsubasax_windows_ui::model::{CURRENT_SCHEMA_VERSION, DEFAULT_UI_FONT_SIZE};

    let legacy_default: Result<AppConfig, _> =
        serde_json::from_str(r#"{"schema_version":1,"settings":{"ui_font_size":16}}"#);
    let Ok(mut legacy_default) = legacy_default else {
        panic!("legacy config with default font size must parse");
    };
    assert!(legacy_default.migrate());
    assert_eq!(legacy_default.schema_version, CURRENT_SCHEMA_VERSION);
    assert_eq!(legacy_default.settings.ui_font_size, DEFAULT_UI_FONT_SIZE);
    assert!(!legacy_default.migrate());

    let explicit: Result<AppConfig, _> =
        serde_json::from_str(r#"{"schema_version":1,"settings":{"ui_font_size":18}}"#);
    let Ok(mut explicit) = explicit else {
        panic!("legacy config with explicit font size must parse");
    };
    assert!(explicit.migrate());
    assert_eq!(explicit.settings.ui_font_size, 18);

    let missing_version: Result<AppConfig, _> = serde_json::from_str("{}");
    let Ok(mut missing_version) = missing_version else {
        panic!("empty config must parse with defaults");
    };
    assert_eq!(missing_version.schema_version, 1);
    assert!(missing_version.migrate());

    assert_eq!(AppConfig::default().schema_version, CURRENT_SCHEMA_VERSION);
    assert!(!AppConfig::default().migrate());
}

#[test]
fn shell_proxy_command_renders_each_supported_shell() {
    use tsubasax_windows_ui::model::{ShellExportFormat, shell_proxy_command};

    let addr = "127.0.0.1:7890";
    assert_eq!(
        shell_proxy_command(ShellExportFormat::PowerShell, addr),
        "$env:HTTP_PROXY=\"http://127.0.0.1:7890\"; $env:HTTPS_PROXY=\"http://127.0.0.1:7890\"; $env:ALL_PROXY=\"socks5://127.0.0.1:7890\""
    );
    assert_eq!(
        shell_proxy_command(ShellExportFormat::Cmd, addr),
        "set HTTP_PROXY=http://127.0.0.1:7890 & set HTTPS_PROXY=http://127.0.0.1:7890 & set ALL_PROXY=socks5://127.0.0.1:7890"
    );
    assert_eq!(
        shell_proxy_command(ShellExportFormat::Bash, addr),
        "export https_proxy=http://127.0.0.1:7890 http_proxy=http://127.0.0.1:7890 all_proxy=socks5://127.0.0.1:7890"
    );
}

#[test]
fn move_rule_swaps_neighbours_and_ignores_out_of_range() {
    use tsubasax_windows_ui::runtime::move_rule;

    let mut rules = vec![
        UserRule::new(
            RuleMatcherKind::Domain,
            "a.com".into(),
            GROUP_DEFAULT.into(),
            false,
        ),
        UserRule::new(
            RuleMatcherKind::Domain,
            "b.com".into(),
            GROUP_DEFAULT.into(),
            false,
        ),
        UserRule::new(
            RuleMatcherKind::Domain,
            "c.com".into(),
            GROUP_DEFAULT.into(),
            false,
        ),
    ];
    let first = rules[0].id;
    let last = rules[2].id;

    move_rule(&mut rules, first, -1);
    assert_eq!(rules[0].id, first);
    move_rule(&mut rules, last, 1);
    assert_eq!(rules[2].id, last);

    move_rule(&mut rules, first, 1);
    assert_eq!(rules[1].id, first);
    assert_eq!(rules[0].pattern, "b.com");
    move_rule(&mut rules, uuid::Uuid::new_v4(), 1);
    assert_eq!(rules[1].id, first);
}

#[test]
fn node_update_keeps_password_when_blank_and_preserves_subscription_origin() {
    use tsubasax_windows_ui::runtime::apply_node_update;

    let sub_id = uuid::Uuid::new_v4();
    let mut original = TsubasaNode::new("HK".into(), "hk.example.com:443".into(), "secret".into());
    original.subscription_id = Some(sub_id);
    let id = original.id;
    let mut nodes = vec![original];

    let mut edited = TsubasaNode::new("HK-01".into(), "hk2.example.com:443".into(), "  ".into());
    edited.id = id;
    apply_node_update(&mut nodes, edited);
    assert_eq!(nodes[0].name, "HK-01");
    assert_eq!(nodes[0].server, "hk2.example.com:443");
    assert_eq!(nodes[0].password, "secret");
    assert_eq!(nodes[0].subscription_id, Some(sub_id));

    let mut rotated = TsubasaNode::new("HK-01".into(), "hk2.example.com:443".into(), "new".into());
    rotated.id = id;
    apply_node_update(&mut nodes, rotated);
    assert_eq!(nodes[0].password, "new");

    let stranger = TsubasaNode::new("X".into(), "x.example.com:1".into(), "p".into());
    apply_node_update(&mut nodes, stranger);
    assert_eq!(nodes.len(), 1);
}

#[test]
fn node_rename_migrates_selected_members_and_user_rules() {
    use tsubasax_windows_ui::runtime::update_node_in_config;

    let mut cfg = AppConfig::default();
    let original = TsubasaNode::new(
        "Old-HK".into(),
        "hk.example.com:443".into(),
        "secret".into(),
    );
    let id = original.id;
    cfg.nodes.push(original);
    cfg.selected_members
        .insert(GROUP_DEFAULT.to_string(), "Old-HK".to_string());
    cfg.user_rules.push(UserRule::new(
        RuleMatcherKind::DomainSuffix,
        "example.com".into(),
        "Old-HK".into(),
        false,
    ));

    let mut renamed = TsubasaNode::new("New-HK".into(), "hk.example.com:443".into(), String::new());
    renamed.id = id;
    update_node_in_config(&mut cfg, renamed);

    assert_eq!(cfg.nodes[0].name, "New-HK");
    assert_eq!(cfg.nodes[0].password, "secret");
    assert_eq!(
        cfg.selected_members.get(GROUP_DEFAULT).map(String::as_str),
        Some("New-HK")
    );
    assert_eq!(cfg.user_rules[0].outbound, "New-HK");
    assert_eq!(cfg.disable_orphaned_user_rules(), 0);
}

#[test]
fn subscription_userinfo_parses_standard_and_edge_cases() {
    use tsubasax_windows_ui::model::SubscriptionUserInfo;

    let parsed = SubscriptionUserInfo::parse(
        "upload=1048576; DOWNLOAD=2097152; total=1.073741824e9; expire=1893456000",
    );
    let Some(info) = parsed else {
        panic!("expected valid SubscriptionUserInfo");
    };
    assert_eq!(info.upload, 1_048_576);
    assert_eq!(info.download, 2_097_152);
    assert_eq!(info.total, 1_073_741_824);
    assert_eq!(info.used(), 3_145_728);
    assert_eq!(info.expire, Some(1_893_456_000));
    assert!(info.usage_ratio().is_some_and(|r| r > 0.0 && r < 0.01));

    let no_expire = SubscriptionUserInfo::parse("upload=10; download=20; total=0; expire=0");
    let Some(info2) = no_expire else {
        panic!("expected SubscriptionUserInfo with expire=0");
    };
    assert_eq!(info2.expire, None);
    assert_eq!(info2.usage_ratio(), None);

    assert!(SubscriptionUserInfo::parse("foo=bar; baz=123").is_none());
    assert!(SubscriptionUserInfo::parse("").is_none());
}

#[test]
fn allow_lan_and_protocol_tuning_and_custom_rulesets_propagate_to_ssot_and_local_profile() {
    use tsubasax_windows_ui::core_ssot::AppProfileRequest;
    use tsubasax_windows_ui::model::{
        CustomRuleSetConfig, CustomRuleSetFormat, ProtocolTuning, is_valid_custom_ruleset_tag,
    };
    use tsubasax_windows_ui::profile_gen::{ProfileRenderPaths, generate_core_profile_json};

    assert!(is_valid_custom_ruleset_tag("custom-ads_1.0"));
    assert!(!is_valid_custom_ruleset_tag(".hidden"));
    assert!(!is_valid_custom_ruleset_tag("bad..tag"));
    assert!(!is_valid_custom_ruleset_tag("geosite-cn"));
    assert!(!is_valid_custom_ruleset_tag("geoip-cn"));
    assert!(!is_valid_custom_ruleset_tag("geosite-ai"));

    let mut cfg = AppConfig::default();
    cfg.settings.allow_lan = true;
    cfg.settings.protocol_defaults = ProtocolTuning {
        paths: Some(3),
        hop: "30s".to_string(),
        fec: Some(true),
        harq: Some(true),
        max_rate: "50M".to_string(),
        http3_downgrade: Some(true),
        ..ProtocolTuning::default()
    };
    let mut node = TsubasaNode::new("JP-01".into(), "jp.example.com:443".into(), "pass".into());
    node.transport = "udp".to_string();
    node.also = vec!["1.2.3.4".to_string(), "5.6.7.8:8443".to_string()];
    node.protocol.max_rate = "0".to_string();
    cfg.nodes.push(node);
    cfg.custom_rule_sets.push(CustomRuleSetConfig::new(
        "custom-ads".to_string(),
        "https://example.com/ads.srs".to_string(),
        CustomRuleSetFormat::Binary,
        String::new(),
        true,
    ));

    let paths = ProfileRenderPaths {
        cache_file_path: None,
        ruleset_dir: None,
    };
    let req = AppProfileRequest::from_app_config(&cfg, &paths);
    assert!(req.allow_lan);
    assert_eq!(
        req.protocol_defaults.as_ref().and_then(|p| p.paths),
        Some(3)
    );
    assert_eq!(req.nodes[0].also, vec!["1.2.3.4", "5.6.7.8:8443"]);
    assert_eq!(
        req.nodes[0].protocol.as_ref().map(|p| p.max_rate.as_str()),
        Some("0")
    );
    assert_eq!(req.custom_rule_sets.len(), 1);
    assert_eq!(req.custom_rule_sets[0].tag, "custom-ads");
    assert!(req.custom_rule_sets[0].reject);

    let Ok(rendered) = generate_core_profile_json(&cfg, &paths) else {
        panic!("local profile generation failed");
    };
    let Ok(val): Result<serde_json::Value, _> = serde_json::from_str(&rendered) else {
        panic!("rendered profile JSON invalid");
    };
    assert_eq!(val["inbounds"][0]["listen"], "0.0.0.0");
    let jp = &val["outbounds"][0];
    assert_eq!(jp["paths"], 3);
    assert_eq!(jp["hop"], "30s");
    assert_eq!(jp["max_rate"], "0");
    assert_eq!(jp["also"][0], "1.2.3.4");
}

#[test]
fn config_backup_redaction_validation_and_merge_overwrite() {
    use tsubasax_windows_ui::core_ssot::{
        BackupExportMode, BackupImportMode, apply_backup_to_app_config,
        build_config_backup_from_app_config, validate_backup_local,
    };
    use tsubasax_windows_ui::model::{CustomGroupConfig, CustomGroupType, SubscriptionSource};

    let mut cfg = AppConfig::default();
    cfg.settings.allow_lan = true;
    cfg.settings.mixed_port = 8890;
    cfg.nodes.push(TsubasaNode::new(
        "Manual-JP".into(),
        "jp.example.com:443".into(),
        "top-secret-pw".into(),
    ));
    let sub = SubscriptionSource::new(
        "MainSub".into(),
        "https://ctrl.example.com/sub/my-secret-token?key=abc&foo=1".into(),
    );
    let mut sub_node =
        TsubasaNode::new("Sub-HK".into(), "hk.example.com:443".into(), "subpw".into());
    sub_node.subscription_id = Some(sub.id);
    cfg.subscriptions.push(sub);
    cfg.nodes.push(sub_node);
    cfg.custom_groups.push(CustomGroupConfig {
        id: uuid::Uuid::new_v4(),
        tag: "流媒体".into(),
        group_type: CustomGroupType::Selector,
        outbounds: vec!["Manual-JP".into()],
        default_member: Some("Manual-JP".into()),
        url: None,
        interval: None,
        tolerance_ms: None,
        strategy: None,
        interrupt_exist_connections: true,
    });

    let redacted = build_config_backup_from_app_config(&cfg, BackupExportMode::Redacted);
    assert!(redacted.redacted);
    assert_eq!(redacted.manual_nodes.len(), 1);
    assert!(redacted.manual_nodes[0].password.is_none());
    assert!(redacted.subscriptions[0].url.contains("/sub/REDACTED"));
    assert!(redacted.subscriptions[0].url.contains("key=REDACTED"));
    assert!(!redacted.subscriptions[0].url.contains("my-secret-token"));

    let Ok(bytes) = serde_json::to_vec(&redacted) else {
        panic!("serialize redacted backup failed");
    };
    let Ok(validated) = validate_backup_local(&bytes) else {
        panic!("validate_backup_local failed");
    };
    assert!(validated.valid);
    assert_eq!(validated.summary.manual_node_count, 1);
    assert_eq!(validated.summary.nodes_missing_credentials, 1);
    assert_eq!(validated.summary.subscriptions_redacted, 1);

    // Unsupported future schema_version must be rejected.
    assert!(validate_backup_local(br#"{"schema_version":99}"#).is_err());

    // Merging a redacted backup over an existing config preserves existing node passwords, enabled state & sub URLs.
    let mut target = cfg.clone();
    apply_backup_to_app_config(&mut target, &redacted, BackupImportMode::Merge);
    let merged_jp = target.nodes.iter().find(|n| n.name == "Manual-JP");
    assert_eq!(
        merged_jp.map(|n| n.password.as_str()),
        Some("top-secret-pw")
    );
    assert_eq!(merged_jp.map(|n| n.enabled), Some(true));
    assert!(target.subscriptions[0].url.contains("my-secret-token"));

    // Overwrite with a redacted backup disables manual nodes lacking credentials and disables orphaned rules.
    let mut cfg_with_rule = cfg.clone();
    cfg_with_rule.user_rules.push(UserRule::new(
        RuleMatcherKind::DomainSuffix,
        "orphan.example".into(),
        "Manual-JP".into(),
        false,
    ));
    let redacted_with_rule =
        build_config_backup_from_app_config(&cfg_with_rule, BackupExportMode::Redacted);
    let mut fresh = AppConfig::default();
    apply_backup_to_app_config(&mut fresh, &redacted_with_rule, BackupImportMode::Overwrite);
    assert_eq!(fresh.nodes.len(), 1);
    assert_eq!(fresh.nodes[0].name, "Manual-JP");
    assert_eq!(fresh.nodes[0].password, "");
    assert!(!fresh.nodes[0].enabled);
    assert_eq!(fresh.user_rules.len(), 1);
    assert!(!fresh.user_rules[0].enabled);

    // Overwrite mode replaces the full config.
    let full = build_config_backup_from_app_config(&cfg, BackupExportMode::WithCredentials);
    assert!(!full.redacted);
    assert_eq!(
        full.manual_nodes[0].password.as_deref(),
        Some("top-secret-pw")
    );
    let mut wiped = AppConfig::default();
    wiped.nodes.push(TsubasaNode::new(
        "Old".into(),
        "1.1.1.1:443".into(),
        "old".into(),
    ));
    apply_backup_to_app_config(&mut wiped, &full, BackupImportMode::Overwrite);
    assert_eq!(wiped.nodes.len(), 1);
    assert_eq!(wiped.nodes[0].name, "Manual-JP");
    assert_eq!(wiped.settings.mixed_port, 8890);
    assert!(wiped.settings.allow_lan);
}

#[test]
fn custom_group_rename_and_delete_migrate_references() {
    use tsubasax_windows_ui::model::{CustomGroupConfig, CustomGroupType};
    use tsubasax_windows_ui::runtime::{
        delete_custom_group_in_config, update_custom_group_in_config,
    };

    let mut cfg = AppConfig::default();
    let group_id = uuid::Uuid::new_v4();
    cfg.custom_groups.push(CustomGroupConfig {
        id: group_id,
        tag: "Media".into(),
        group_type: CustomGroupType::Selector,
        outbounds: vec!["direct".into()],
        default_member: Some("direct".into()),
        url: None,
        interval: None,
        tolerance_ms: None,
        strategy: None,
        interrupt_exist_connections: false,
    });
    cfg.selected_members
        .insert("Media".to_string(), "direct".to_string());
    cfg.user_rules.push(UserRule::new(
        RuleMatcherKind::DomainSuffix,
        "netflix.com".into(),
        "Media".into(),
        false,
    ));

    let mut renamed = cfg.custom_groups[0].clone();
    renamed.tag = "Streaming".into();
    update_custom_group_in_config(&mut cfg, renamed);
    assert_eq!(cfg.user_rules[0].outbound, "Streaming");
    assert_eq!(
        cfg.selected_members.get("Streaming").map(String::as_str),
        Some("direct")
    );
    assert!(cfg.is_valid_rule_outbound("Streaming"));

    delete_custom_group_in_config(&mut cfg, group_id);
    assert_eq!(cfg.custom_groups.len(), 0);
    assert!(!cfg.selected_members.contains_key("Streaming"));
    assert_eq!(cfg.disable_orphaned_user_rules(), 1);
    assert!(!cfg.user_rules[0].enabled);
}

#[test]
fn telemetry_decodes_hops_window_max_wire_and_fallback_active() {
    use tsubasax_windows_ui::control_api::OutboundTelemetry;

    let raw = r#"{
        "tag": "JP-01",
        "channel_mode": "udp_streams_bbr",
        "transport": "auto",
        "active_transport": "udp",
        "btlbw_mbps": 128.5,
        "max_wire": 1350,
        "window_lo": 1100,
        "window_hi": 1350,
        "fec_enabled": true,
        "harq_enabled": true,
        "fec_repair_rate": 0.042,
        "fallback_count": 2,
        "fallback_active": true,
        "http3_downgrade_count": 7,
        "paths": [{"id":1,"active":true,"dead":false,"rtt_ms":34.2,"loss_rate":0.01,"known":true,"loss_in_rate":0.02,"in_known":true,"pressed":false,"sent":100,"received":98}],
        "hops": [{"hop":1,"min_rtt_ms":12.5,"loss_rate":0.0,"btlbw_mbps":200.0,"window_lo":1200,"window_hi":1400}]
    }"#;
    let Ok(tele): Result<OutboundTelemetry, _> = serde_json::from_str(raw) else {
        panic!("telemetry decode failed");
    };
    assert_eq!(tele.max_wire, 1350);
    assert_eq!(tele.window_lo, 1100);
    assert_eq!(tele.window_hi, 1350);
    assert!(tele.fallback_active);
    assert_eq!(tele.fallback_count, 2);
    assert_eq!(tele.http3_downgrade_count, 7);
    assert_eq!(tele.paths.len(), 1);
    assert!(tele.paths[0].in_known);
    assert_eq!(tele.hops.len(), 1);
    assert_eq!(tele.hops[0].hop, 1);
}
