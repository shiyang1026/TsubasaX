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
    assert_eq!(node.obfs_prefix, "");
    assert_eq!(node.sni, "cdn.example.com");
    assert_eq!(node.pin, SAMPLE_PIN);

    let formatted = format_tsubasa_uri(&node);
    assert!(formatted.contains("obfs=tls"));
    let Ok(reparsed) = parse_tsubasa_uri(&formatted) else {
        panic!("expected formatted URI to re-parse: {formatted}");
    };
    assert_eq!(reparsed.server, node.server);
    assert_eq!(reparsed.password, node.password);
    assert_eq!(reparsed.obfs_prefix, "");
    assert_eq!(reparsed.pin, node.pin);
    assert_eq!(reparsed.name, node.name);

    let Ok(random_obfs) =
        parse_tsubasa_uri("tsubasa://secret-key@198.51.100.32:15300?obfs=random#Rnd")
    else {
        panic!("expected obfs=random URI to parse");
    };
    assert!(random_obfs.obfs);
    assert_eq!(random_obfs.obfs_prefix, "none");
    assert!(format_tsubasa_uri(&random_obfs).contains("obfs=random"));

    let mut explicit_tls = random_obfs.clone();
    explicit_tls.obfs_prefix = "tls".to_string();
    assert!(format_tsubasa_uri(&explicit_tls).contains("obfs=tls"));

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
    assert_eq!(yb.obfs_prefix, "");

    let Ok(dtls) = parse_tsubasa_uri("tsubasa://secret-key@198.51.100.31:15300?obfs=dtls#DTLS")
    else {
        panic!("expected yamabiko obfs=dtls URI to parse");
    };
    assert!(dtls.obfs);
    assert_eq!(dtls.obfs_prefix, "");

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
        parse_tsubasa_uri("tsubasa://pass@host:443?look=quic&obfs=tls"),
        Err(TsubasaUriError::LookIncompatibleObfs(_))
    ));
    assert!(matches!(
        parse_tsubasa_uri(&format!(
            "tsubasa://pass@host:443?look=quic&pin={SAMPLE_PIN}"
        )),
        Err(TsubasaUriError::LookIncompatiblePin(_))
    ));
    assert!(matches!(
        parse_tsubasa_uri("tsubasa://pass@host:443?transport=tcp&look=quic"),
        Err(TsubasaUriError::LookIncompatibleTransport(_, _))
    ));
    assert!(matches!(
        parse_tsubasa_uri("tsubasa://pass@host:443?transport=tcp&look=tls"),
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
fn tsubasa_uri_v313_33_look_without_sni_roundtrip() {
    let Ok(quic_auto_site) = parse_tsubasa_uri("tsubasa://pass@host:443?look=quic#AutoQuic") else {
        panic!("expected look=quic with empty SNI to parse");
    };
    assert_eq!(quic_auto_site.look, "quic");
    assert_eq!(quic_auto_site.sni, "");
    let formatted_quic_auto = format_tsubasa_uri(&quic_auto_site);
    assert!(formatted_quic_auto.contains("look=quic"));
    assert!(!formatted_quic_auto.contains("sni="));
    let Ok(reparsed_quic_auto) = parse_tsubasa_uri(&formatted_quic_auto) else {
        panic!("expected formatted look=quic without SNI to re-parse: {formatted_quic_auto}");
    };
    assert_eq!(reparsed_quic_auto.look, "quic");
    assert_eq!(reparsed_quic_auto.sni, "");

    let Ok(quic_browser_auto) =
        parse_tsubasa_uri("tsubasa://pass@host:443?look=quic&hello=browser#AutoQuicBrowser")
    else {
        panic!("expected look=quic&hello=browser with empty SNI to parse");
    };
    assert_eq!(quic_browser_auto.look, "quic");
    assert_eq!(quic_browser_auto.hello, "browser");
    assert_eq!(quic_browser_auto.sni, "");
    let formatted_quic_browser = format_tsubasa_uri(&quic_browser_auto);
    assert!(formatted_quic_browser.contains("look=quic"));
    assert!(formatted_quic_browser.contains("hello=browser"));
    assert!(!formatted_quic_browser.contains("sni="));

    let Ok(tls_auto_site) =
        parse_tsubasa_uri("tsubasa://pass@host:443?transport=faketcp&look=tls#AutoTls")
    else {
        panic!("expected transport=faketcp&look=tls with empty SNI to parse");
    };
    assert_eq!(tls_auto_site.transport, "faketcp");
    assert_eq!(tls_auto_site.look, "tls");
    assert_eq!(tls_auto_site.sni, "");
    let formatted_tls_auto = format_tsubasa_uri(&tls_auto_site);
    assert!(formatted_tls_auto.contains("transport=faketcp"));
    assert!(formatted_tls_auto.contains("look=tls"));
    assert!(!formatted_tls_auto.contains("sni="));
}

#[test]
fn tsubasa_uri_v313_hello_obfs_auto_and_error_redaction() {
    let Ok(hello_node) = parse_tsubasa_uri(
        "tsubasa://pass-hello@edge.example.com:443?look=quic&sni=cdn.example.com&hello=browser#H1",
    ) else {
        panic!("expected look=quic with hello=browser to parse");
    };
    assert_eq!(hello_node.look, "quic");
    assert_eq!(hello_node.hello, "browser");
    let hello_uri = format_tsubasa_uri(&hello_node);
    assert!(hello_uri.contains("hello=browser"));

    let mut hello_without_look = TsubasaNode::new(
        "NoLook".to_string(),
        "edge.example.com:443".to_string(),
        "secret".to_string(),
    );
    hello_without_look.hello = "browser".to_string();
    assert!(!format_tsubasa_uri(&hello_without_look).contains("hello="));

    let Ok(parsed_no_look_hello) =
        parse_tsubasa_uri("tsubasa://pass-hello@edge.example.com:443?hello=browser#NoLook")
    else {
        panic!("expected hello=browser without look to parse and clear hello");
    };
    assert_eq!(parsed_no_look_hello.hello, "");

    assert!(matches!(
        parse_tsubasa_uri("tsubasa://pass@host:443?look=quic&sni=a.com&hello=firefox"),
        Err(TsubasaUriError::UnsupportedHello(_))
    ));

    let Err(bad_uri_err) =
        parse_tsubasa_uri("tsubasa://super-secret-pass@host:443?transport=bogus")
    else {
        panic!("expected bad transport error");
    };
    assert!(!bad_uri_err.to_string().contains("super-secret-pass"));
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
        mesh_state_dir: None,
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
        mesh_state_dir: None,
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
        mesh_state_dir: None,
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
fn delay_probe_profile_expands_auto_fallback_and_keeps_anytls_for_tcp() {
    use tsubasax_windows_ui::model::{GROUP_AUTO, GROUP_FALLBACK};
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
        outbounds
            .iter()
            .all(|o| !matches!(o["tag"].as_str(), Some(GROUP_AUTO | GROUP_FALLBACK))),
        "delay probe must not emit top-level urltest/fallback subscription groups"
    );
    let auto_fb = outbounds
        .iter()
        .find(|o| o["tag"] == "Edge-Auto")
        .unwrap_or_else(|| panic!("Edge-Auto fallback group missing"));
    assert_eq!(auto_fb["type"], "fallback");
    assert_eq!(
        auto_fb["outbounds"],
        serde_json::json!(["Edge-Auto::tsubasa", "Edge-Auto::anytls"])
    );
    assert_eq!(auto_fb["url"], "http://www.gstatic.com/generate_204");

    let primary_ob = outbounds
        .iter()
        .find(|o| o["tag"] == "Edge-Auto::tsubasa")
        .unwrap_or_else(|| panic!("Edge-Auto::tsubasa outbound missing"));
    assert_eq!(primary_ob["type"], "tsubasa");
    assert_eq!(primary_ob["transport"], "udp");
    assert!(primary_ob.get("tls_pin").is_none());

    let fallback_ob = outbounds
        .iter()
        .find(|o| o["tag"] == "Edge-Auto::anytls")
        .unwrap_or_else(|| panic!("Edge-Auto::anytls outbound missing"));
    assert_eq!(fallback_ob["type"], "anytls");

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
        mesh_state_dir: None,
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
    assert_eq!(classify_latency(Some(249)), LatencyTier::Good);
    assert_eq!(classify_latency(Some(250)), LatencyTier::Fair);
    assert_eq!(classify_latency(Some(499)), LatencyTier::Fair);
    assert_eq!(classify_latency(Some(500)), LatencyTier::Poor);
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
    assert_eq!(split_speed(1536), ("1.5".to_string(), "KB/s"));
    assert_eq!(split_speed(2 * 1024 * 1024), ("2.0".to_string(), "MB/s"));
    assert_eq!(
        split_speed(3 * 1024 * 1024 * 1024),
        ("3.00".to_string(), "GB/s")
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
            skip_user_shell_registration: false,
            legacy_install_dir: None,
            user_data_dir: None,
        },
        |_| {},
    );
    assert!(nested_err.is_err());
}

#[test]
#[allow(clippy::too_many_lines)]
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
            skip_user_shell_registration: false,
            legacy_install_dir: None,
            user_data_dir: None,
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
        skip_user_shell_registration: false,
        legacy_install_dir: None,
        user_data_dir: None,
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
        mesh_state_dir: None,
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
    assert_eq!(tele.look_cut_sites, Vec::<String>::new());

    // Backward compatibility: null look_cut_sites and populated look_cut_sites
    let Ok(null_cut): Result<OutboundTelemetry, _> =
        serde_json::from_str(r#"{"tag":"JP-Null","look_cut_sites":null}"#)
    else {
        panic!("telemetry decode with null look_cut_sites failed");
    };
    assert_eq!(null_cut.look_cut_sites, Vec::<String>::new());
    let Ok(null_encoded) = serde_json::to_string(&null_cut) else {
        panic!("telemetry serialize failed");
    };
    assert!(!null_encoded.contains("look_cut_sites"));

    let Ok(cut_tele): Result<OutboundTelemetry, _> = serde_json::from_str(
        r#"{"tag":"JP-Cut","look_cut_sites":["blocked-a.example","blocked-b.example"]}"#,
    ) else {
        panic!("telemetry decode with look_cut_sites failed");
    };
    assert_eq!(
        cut_tele.look_cut_sites,
        vec![
            "blocked-a.example".to_string(),
            "blocked-b.example".to_string()
        ]
    );
}

#[test]
fn profile_gen_auto_transport_with_look_quic_and_empty_sni() {
    let mut cfg = AppConfig::default();

    let mut auto_look_node = TsubasaNode::new(
        "AutoLookNoSni".to_string(),
        "198.51.100.42:443".to_string(),
        "pw-auto-look".to_string(),
    );
    auto_look_node.transport = "auto".to_string();
    auto_look_node.look = "quic".to_string();
    auto_look_node.hello = "browser".to_string();
    cfg.nodes.push(auto_look_node);

    let paths = ProfileRenderPaths::default();
    let Ok(doc) = build_core_profile_value(&cfg, &paths) else {
        panic!("build_core_profile_value failed");
    };
    let Some(outbounds) = doc["outbounds"].as_array() else {
        panic!("expected outbounds array");
    };
    let Some(primary) = outbounds
        .iter()
        .find(|o| o["tag"] == "AutoLookNoSni::tsubasa")
    else {
        panic!("expected ::tsubasa outbound");
    };
    assert_eq!(primary["look"], "quic");
    assert_eq!(primary["hello"], "browser");
    assert!(primary.get("sni").is_none());
    assert!(
        outbounds
            .iter()
            .any(|o| o["tag"] == "AutoLookNoSni::anytls" && o["type"] == "anytls")
    );
}

#[test]
fn v313_33_trilingual_i18n_and_node_look_summary_formatting() {
    use tsubasax_windows_ui::i18n::{TextKey, t};
    use tsubasax_windows_ui::model::Language;
    use tsubasax_windows_ui::presentation::{
        count_look_cut_sites, format_look_cut_sites_list, format_look_cut_sites_pill,
        format_node_look_summary, format_node_summary_line,
    };

    let keys = [
        TextKey::NodeEditorSniPlaceholder,
        TextKey::NodeEditorSniLookHint,
        TextKey::NodeSummaryLookQuicAuto,
        TextKey::NodeSummaryLookTlsAuto,
        TextKey::NodeSummaryLookQuic,
        TextKey::NodeSummaryLookTls,
        TextKey::ProtocolUdpOverStreamLabel,
        TextKey::ProtocolUdpOverStreamHint,
        TextKey::TelemetryLookCutSitesLabel,
    ];
    for lang in [Language::ZhCn, Language::En, Language::Ja] {
        for key in keys {
            let text = t(lang, key);
            assert!(!text.trim().is_empty(), "empty text for {lang:?}/{key:?}");
        }
    }

    assert_eq!(
        format_node_look_summary("quic", "", Language::ZhCn).as_deref(),
        Some("QUIC 伪装（自动选站）")
    );
    assert_eq!(
        format_node_look_summary("quic", "", Language::En).as_deref(),
        Some("QUIC Look (Auto Site)")
    );
    assert_eq!(
        format_node_look_summary("quic", "", Language::Ja).as_deref(),
        Some("QUIC 偽装（自動選択）")
    );
    assert_eq!(
        format_node_look_summary("tls", "", Language::ZhCn).as_deref(),
        Some("TLS 伪装（自动选站）")
    );
    assert_eq!(
        format_node_look_summary("quic", "cdn.example.com", Language::ZhCn).as_deref(),
        Some("QUIC 伪装 (cdn.example.com)")
    );
    assert_eq!(
        format_node_look_summary("", "cdn.example.com", Language::ZhCn),
        None
    );

    assert_eq!(
        format_node_summary_line("udp", "edge.example.com:443", "quic", "", Language::ZhCn),
        "UDP · edge.example.com:443 · QUIC 伪装（自动选站）"
    );
    assert_eq!(
        format_node_summary_line("udp", "edge.example.com:443", "", "", Language::ZhCn),
        "UDP · edge.example.com:443"
    );

    let empty_sites: Vec<String> = Vec::new();
    assert_eq!(count_look_cut_sites(&empty_sites), 0);
    assert_eq!(format_look_cut_sites_list(&empty_sites), None);

    let blank_sites = vec!["  ".to_string(), String::new()];
    assert_eq!(count_look_cut_sites(&blank_sites), 0);
    assert_eq!(format_look_cut_sites_list(&blank_sites), None);

    let sites = vec!["a.example".to_string(), " b.example ".to_string()];
    assert_eq!(count_look_cut_sites(&sites), 2);
    assert_eq!(
        format_look_cut_sites_list(&sites).as_deref(),
        Some("a.example, b.example")
    );
    assert_eq!(
        format_look_cut_sites_pill(1, Language::En),
        "Bypassed 1 blocked site"
    );
    assert_eq!(
        format_look_cut_sites_pill(2, Language::En),
        "Bypassed 2 blocked sites"
    );
    assert_eq!(
        format_look_cut_sites_pill(2, Language::ZhCn),
        "已规避 2 个拦截站"
    );
    assert_eq!(
        format_look_cut_sites_pill(2, Language::Ja),
        "遮断サイト 2 件回避"
    );
}

#[test]
fn profile_gen_emits_hello_with_look_and_omits_auto_obfs_prefix() {
    let mut cfg = AppConfig::default();

    let mut look_node = TsubasaNode::new(
        "LookHello".to_string(),
        "edge.example.com:443".to_string(),
        "pw-1".to_string(),
    );
    look_node.look = "quic".to_string();
    look_node.sni = "cdn.example.com".to_string();
    look_node.hello = "browser".to_string();

    let mut auto_obfs = TsubasaNode::new(
        "AutoObfs".to_string(),
        "edge2.example.com:443".to_string(),
        "pw-2".to_string(),
    );
    auto_obfs.obfs = true;
    auto_obfs.obfs_prefix = String::new();
    auto_obfs.hello = "browser".to_string();

    cfg.nodes.push(look_node);
    cfg.nodes.push(auto_obfs);

    let Ok(doc) = build_core_profile_value(
        &cfg,
        &ProfileRenderPaths {
            cache_file_path: None,
            ruleset_dir: None,
            mesh_state_dir: None,
        },
    ) else {
        panic!("expected local profile generation to succeed");
    };
    let Some(outbounds) = doc["outbounds"].as_array() else {
        panic!("outbounds missing");
    };
    let look_ob = outbounds
        .iter()
        .find(|o| o["tag"] == "LookHello")
        .unwrap_or_else(|| panic!("LookHello outbound missing"));
    assert_eq!(look_ob["look"], "quic");
    assert_eq!(look_ob["hello"], "browser");

    let obfs_ob = outbounds
        .iter()
        .find(|o| o["tag"] == "AutoObfs")
        .unwrap_or_else(|| panic!("AutoObfs outbound missing"));
    assert_eq!(obfs_ob["obfs"], true);
    assert!(obfs_ob.get("obfs_prefix").is_none());
    assert!(obfs_ob.get("hello").is_none());
}

#[tokio::test]
async fn fetch_subscription_error_never_leaks_subscription_url() {
    let Ok(listener) = TcpListener::bind("127.0.0.1:0").await else {
        panic!("bind ephemeral port failed");
    };
    let Ok(addr) = listener.local_addr() else {
        panic!("local_addr failed");
    };
    drop(listener);

    let secret_url = format!("http://{addr}/private-feed/ultra-secret-token?sig=secret-sig");
    let Err(err) = fetch_subscription(&secret_url, None).await else {
        panic!("expected fetch_subscription against closed port to fail");
    };
    let rendered = err.to_string();
    assert!(
        !rendered.contains("ultra-secret-token") && !rendered.contains("secret-sig"),
        "subscription error leaked URL: {rendered}"
    );
}

#[test]
fn mesh_pure_mode_profile_generation_and_exits() {
    use tsubasax_windows_ui::model::MeshExitConfig;

    let mut cfg = AppConfig::default();
    assert!(!cfg.can_start_core());
    assert!(!cfg.is_mesh_only_mode());
    assert!(cfg.mesh.enable_dht);
    assert!(!cfg.mesh.expose_local_ports);

    cfg.mesh.enabled = true;
    cfg.mesh.expose_local_ports = true;
    cfg.mesh.exits.push(MeshExitConfig {
        tag: "Mesh-Tokyo".to_string(),
        exit_node: "tokyo".to_string(),
        via_node: "hk".to_string(),
        enabled: true,
    });
    assert!(cfg.can_start_core());
    assert!(cfg.is_mesh_only_mode());
    assert!(cfg.is_valid_rule_outbound("Mesh-Tokyo"));

    let Ok(doc) = build_core_profile_value(
        &cfg,
        &ProfileRenderPaths {
            cache_file_path: None,
            ruleset_dir: None,
            mesh_state_dir: Some("/tmp/tsubasax-mesh-test".to_string()),
        },
    ) else {
        panic!("expected pure-mesh profile generation to succeed");
    };
    assert_eq!(doc["endpoints"][0]["type"], "tsubasa-mesh");
    assert_eq!(doc["endpoints"][0]["tag"], "mesh");
    assert_eq!(doc["endpoints"][0]["enable_dht"], true);
    assert_eq!(doc["endpoints"][0]["expose_local_ports"], true);
    assert_eq!(doc["endpoints"][0]["state_dir"], "/tmp/tsubasax-mesh-test");
    assert_eq!(doc["dns"]["rules"][0]["server"], "mesh-dns");
    assert_eq!(doc["dns"]["rules"][0]["domain_suffix"][0], ".internal");
    let Some(outbounds) = doc["outbounds"].as_array() else {
        panic!("outbounds missing");
    };
    assert!(outbounds.iter().any(|o| {
        o["type"] == "tsubasa-mesh-exit"
            && o["tag"] == "Mesh-Tokyo"
            && o["exit_node"] == "tokyo"
            && o["via_node"] == "hk"
    }));
    let Some(route_rules) = doc["route"]["rules"].as_array() else {
        panic!("route.rules missing");
    };
    assert!(
        route_rules.iter().any(|r| {
            r["outbound"] == "mesh" && r["preferred_by"] == serde_json::json!(["mesh"])
        })
    );
}

#[test]
fn mesh_control_dto_decodes_status_and_things() {
    use tsubasax_windows_ui::control_api::{
        MeshNodeThingsResponse, MeshRevokeResponse, MeshStatusResponse,
    };

    let status_json = r#"{
        "configured": true,
        "endpoint": "mesh",
        "running": true,
        "provider_mode": true,
        "low_memory": false,
        "enable_dht": true,
        "primary": {
            "id": "primary",
            "is_share": false,
            "self": "node-self",
            "self_name": "home-pc",
            "in": true,
            "late": false,
            "inside": ["10.1.2.3/32"],
            "nodes": [
                {
                    "id": "node-self",
                    "name": "home-pc",
                    "can": "admit",
                    "inside": "10.1.2.3",
                    "runs": "tsubasax-core dev",
                    "links": [{"to": "node-2", "name": "tokyo", "rtt_ms": 24.5, "via": true, "by": "hk"}]
                },
                {
                    "id": "node-2",
                    "name": "tokyo",
                    "can": "exit relay",
                    "inside": "10.1.2.4",
                    "behind": ["192.168.10.0/24"]
                }
            ],
            "invitations": [],
            "exits": [{"id": "node-2", "name": "tokyo", "network": "primary", "relay_eligible": true}]
        },
        "shares": [],
        "exits": [{"id": "node-2", "name": "tokyo", "network": "primary", "relay_eligible": true}]
    }"#;
    let Ok(status): Result<MeshStatusResponse, _> = serde_json::from_str(status_json) else {
        panic!("MeshStatusResponse decode failed");
    };
    assert!(status.running);
    assert!(status.provider_mode);
    let Some(primary) = status.primary.as_ref() else {
        panic!("primary network missing");
    };
    assert_eq!(primary.self_id, "node-self");
    assert!(primary.is_in);
    assert_eq!(primary.nodes.len(), 2);
    assert_eq!(primary.nodes[0].runs, "tsubasax-core dev");
    assert!(primary.nodes[0].links[0].via);
    assert_eq!(primary.nodes[0].links[0].by, "hk");

    let revoke_json = r#"{"ok":true,"with":[{"ID":"node-3","Name":"guest-1"}]}"#;
    let Ok(revoked): Result<MeshRevokeResponse, _> = serde_json::from_str(revoke_json) else {
        panic!("MeshRevokeResponse decode failed");
    };
    assert!(revoked.ok);
    assert_eq!(revoked.with.len(), 1);
    assert_eq!(revoked.with[0].id, "node-3");
    assert_eq!(revoked.with[0].name, "guest-1");

    let things_json = r#"{"node":"tokyo","things":[{"port":8096,"program":"jellyfin","speaks":"http","title":"Jellyfin"}]}"#;
    let Ok(things): Result<MeshNodeThingsResponse, _> = serde_json::from_str(things_json) else {
        panic!("MeshNodeThingsResponse decode failed");
    };
    assert_eq!(things.things.len(), 1);
    assert_eq!(things.things[0].port, 8096);
}

#[test]
fn mesh_credentials_redacted_and_mesh_dir_excluded_from_diagnostics_bundle() {
    let mut cfg = AppConfig::default();
    cfg.mesh.enabled = true;

    let scrubbed = redact_text(
        "owner=tsubasa-owner:SecretOwner1 join=tsubasa-join:SecretJoin2 share=tsubasa-share:SecretShare3 net=tsubasa-net:PublicNet",
    );
    assert!(!scrubbed.contains("SecretOwner1"));
    assert!(!scrubbed.contains("SecretJoin2"));
    assert!(!scrubbed.contains("SecretShare3"));
    assert!(scrubbed.contains("tsubasa-net:PublicNet"));

    let Ok(temp) = tempfile::tempdir() else {
        panic!("tempdir failed");
    };
    let paths = AppPaths::from_root_dir(temp.path(), true);
    assert!(paths.ensure_dirs().is_ok());
    let mesh_dir = paths.mesh_state_dir();
    assert!(fs::create_dir_all(&mesh_dir).is_ok());
    assert!(
        fs::write(
            mesh_dir.join("private.key"),
            b"MESH-PRIVATE-KEY-DO-NOT-EXPORT"
        )
        .is_ok()
    );
    let nested_mesh_in_logs = paths.log_dir.join("mesh");
    assert!(fs::create_dir_all(&nested_mesh_in_logs).is_ok());
    assert!(fs::write(nested_mesh_in_logs.join("leak.log"), b"MESH-LOG-LEAK").is_ok());

    let mut ring = LogRingBuffer::new(64);
    ring.push(
        LogLevel::Info,
        "mesh",
        "join failed for tsubasa-join:TopSecretInvite99",
    );
    let zip_path = temp.path().join("diag.zip");
    let Ok(_) = export_redacted_bundle(&zip_path, &paths, &cfg, &ring, "ok") else {
        panic!("export_redacted_bundle failed");
    };
    let Ok(file) = File::open(&zip_path) else {
        panic!("open zip failed");
    };
    let Ok(mut archive) = zip::ZipArchive::new(file) else {
        panic!("read zip failed");
    };
    for idx in 0..archive.len() {
        let Ok(mut entry) = archive.by_index(idx) else {
            panic!("zip entry failed");
        };
        assert!(!entry.name().to_ascii_lowercase().contains("mesh"));
        let mut body = String::new();
        let _ = entry.read_to_string(&mut body);
        assert!(!body.contains("MESH-PRIVATE-KEY-DO-NOT-EXPORT"));
        assert!(!body.contains("TopSecretInvite99"));
    }
}

#[test]
fn tsubasa_uri_ip_and_protocol_no_tail_repair_autotune_roundtrip() {
    use tsubasax_windows_ui::core_ssot::AppProfileRequest;

    let raw = "tsubasa://secret-pw@edge.example.com:443?obfs=tls&ip=10.9.0.5%2F24%2Cfd09%3A%3A5%2F64#StaticIP";
    let Ok(mut node) = parse_tsubasa_uri(raw) else {
        panic!("expected ip= URI to parse");
    };
    assert_eq!(node.ip, "10.9.0.5/24,fd09::5/64");
    let formatted = format_tsubasa_uri(&node);
    let Ok(reparsed) = parse_tsubasa_uri(&formatted) else {
        panic!("expected formatted ip= URI to reparse");
    };
    assert_eq!(reparsed.ip, "10.9.0.5/24,fd09::5/64");

    assert!(matches!(
        parse_tsubasa_uri("tsubasa://secret-pw@edge.example.com:443?ip=not-a-cidr"),
        Err(TsubasaUriError::InvalidIp(_))
    ));

    node.protocol.no_tail_repair = Some(true);
    node.protocol.autotune = "30m".to_string();
    let mut cfg = AppConfig::default();
    cfg.nodes.push(node);

    let paths = ProfileRenderPaths::default();
    let req = AppProfileRequest::from_app_config(&cfg, &paths);
    assert_eq!(req.nodes[0].ip, "10.9.0.5/24,fd09::5/64");
    let Some(proto) = req.nodes[0].protocol.as_ref() else {
        panic!("expected protocol tuning in SSOT request");
    };
    assert_eq!(proto.no_tail_repair, Some(true));
    assert_eq!(proto.autotune, "30m");

    let Ok(doc) = build_core_profile_value(&cfg, &paths) else {
        panic!("expected local profile build to succeed");
    };
    let Some(outbounds) = doc["outbounds"].as_array() else {
        panic!("outbounds missing");
    };
    let ob = outbounds
        .iter()
        .find(|o| o["tag"] == "StaticIP")
        .unwrap_or_else(|| panic!("StaticIP outbound missing"));
    assert_eq!(ob["ip"], "10.9.0.5/24,fd09::5/64");
    assert_eq!(ob["no_tail_repair"], true);
    assert_eq!(ob["autotune"], "30m");
}

#[test]
fn connections_group_aggregates_by_process_and_hover_freeze_preserves_order() {
    use std::collections::HashMap;
    use tsubasax_windows_ui::connections_group::{
        ConnectionOrderFreeze, UNKNOWN_PROCESS_LABEL, aggregate_connections_by_process,
    };
    use tsubasax_windows_ui::control_api::{ActiveConnection, ConnectionMetadata};

    let make_conn =
        |id: &str, process: &str, chain: &str, rule: &str, up: u64, down: u64| ActiveConnection {
            id: id.to_string(),
            metadata: ConnectionMetadata {
                process: process.to_string(),
                host: "example.com".to_string(),
                destination_port: "443".to_string(),
                ..ConnectionMetadata::default()
            },
            upload: up,
            download: down,
            chains: vec![chain.to_string()],
            rule: rule.to_string(),
            ..ActiveConnection::default()
        };

    let c1 = make_conn(
        "c1",
        "chrome.exe",
        "Edge-JP::tsubasa",
        "DomainSuffix",
        200,
        1800,
    );
    let c2 = make_conn(
        "c2",
        "Chrome.exe",
        "Edge-JP::tsubasa",
        "DomainSuffix",
        100,
        400,
    );
    let c3 = make_conn("c3", "", "direct", "Match", 50, 150);
    let conns = [c1, c2, c3];
    let conn_refs: Vec<&ActiveConnection> = conns.iter().collect();

    let mut prev = HashMap::new();
    prev.insert("c1".to_string(), (100, 800));
    prev.insert("c2".to_string(), (100, 400));

    let groups = aggregate_connections_by_process(&conn_refs, &prev, 2000);
    assert_eq!(groups.len(), 2);
    assert_eq!(groups[0].display_name, "chrome.exe");
    assert_eq!(groups[0].connection_count, 2);
    assert_eq!(groups[0].upload_bytes, 300);
    assert_eq!(groups[0].download_bytes, 2200);
    assert_eq!(groups[0].total_bytes, 2500);
    assert_eq!(groups[0].upload_bps, 50);
    assert_eq!(groups[0].download_bps, 500);
    assert_eq!(groups[0].primary_outbound, "Edge-JP");
    assert_eq!(groups[0].connection_ids, vec!["c1", "c2"]);
    assert_eq!(groups[1].display_name, UNKNOWN_PROCESS_LABEL);
    assert_eq!(groups[1].connection_ids, vec!["c3"]);

    let mut freeze = ConnectionOrderFreeze::default();
    freeze.freeze(
        vec!["c3".to_string(), "c1".to_string()],
        vec![groups[1].process_key.clone(), groups[0].process_key.clone()],
    );
    assert!(freeze.is_frozen());
    let live_refs: Vec<&ActiveConnection> = conns.iter().collect();
    let frozen_rows = freeze.apply_to_connections(&live_refs);
    assert_eq!(
        frozen_rows
            .iter()
            .map(|c| c.id.as_str())
            .collect::<Vec<_>>(),
        vec!["c3", "c1"]
    );
    let frozen_groups = freeze.apply_to_groups(groups.clone());
    assert_eq!(frozen_groups[0].display_name, UNKNOWN_PROCESS_LABEL);
    assert_eq!(frozen_groups[1].display_name, "chrome.exe");

    freeze.unfreeze();
    assert!(!freeze.is_frozen());
    let live_again = freeze.apply_to_groups(groups);
    assert_eq!(live_again[0].display_name, "chrome.exe");
}

#[test]
fn windivert_detection_and_faketcp_guidance_cover_all_states() {
    use tsubasax_windows_ui::windivert::{
        config_uses_faketcp, inspect_windivert_in_dirs, node_uses_faketcp,
    };

    let Ok(temp) = tempfile::tempdir() else {
        panic!("tempdir failed");
    };
    let dir = temp.path().to_path_buf();

    let missing_both = inspect_windivert_in_dirs(std::slice::from_ref(&dir), false);
    assert!(!missing_both.is_driver_installed());
    assert!(!missing_both.is_ready_for_faketcp());
    let reason = missing_both.missing_reason().unwrap_or_default();
    assert!(reason.contains("WinDivert.dll"));
    assert!(reason.contains("WinDivert64.sys"));
    assert!(missing_both.guidance_summary().contains("auto"));

    assert!(std::fs::write(dir.join("windivert.dll"), b"dll").is_ok());
    let missing_sys = inspect_windivert_in_dirs(std::slice::from_ref(&dir), true);
    assert!(!missing_sys.is_driver_installed());
    assert!(
        missing_sys
            .missing_reason()
            .unwrap_or_default()
            .contains("WinDivert64.sys")
    );

    assert!(std::fs::write(dir.join("WinDivert64.SYS"), b"sys").is_ok());
    let unprivileged = inspect_windivert_in_dirs(std::slice::from_ref(&dir), false);
    assert!(unprivileged.is_driver_installed());
    assert!(!unprivileged.is_ready_for_faketcp());
    assert!(
        unprivileged
            .missing_reason()
            .unwrap_or_default()
            .contains("TsubasaXHelper")
    );

    let ready = inspect_windivert_in_dirs(std::slice::from_ref(&dir), true);
    assert!(ready.is_ready_for_faketcp());
    assert!(ready.missing_reason().is_none());

    assert!(node_uses_faketcp("faketcp"));
    assert!(node_uses_faketcp("FakeTCP-Auto"));
    assert!(!node_uses_faketcp("auto"));

    let mut cfg = AppConfig::default();
    assert!(!config_uses_faketcp(&cfg));
    let mut node = TsubasaNode::new(
        "FT".to_string(),
        "198.51.100.2:443".to_string(),
        "pw".to_string(),
    );
    node.transport = "faketcp-auto".to_string();
    cfg.nodes.push(node);
    assert!(config_uses_faketcp(&cfg));
}

#[tokio::test]
async fn control_api_scorecard_metrics_and_selector_switch_contracts() {
    use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
    use tsubasax_windows_ui::control_api::{
        ControlApiClient, ControlApiError, OutboundTelemetry, SelectorSwitchRequest,
    };

    let legacy_tele: OutboundTelemetry =
        match serde_json::from_str(r#"{"tag":"Edge-1","rtt_ms":42.5}"#) {
            Ok(v) => v,
            Err(err) => panic!("legacy telemetry decode failed: {err}"),
        };
    assert!(!legacy_tele.score_available);
    assert_eq!(legacy_tele.score_points, 0);
    assert_eq!(legacy_tele.scorecard, "");

    let scored_tele: OutboundTelemetry = match serde_json::from_str(
        r#"{"tag":"Edge-1","score_points":88,"score_available":true,"scorecard":"score 88/100 rtt=31ms","scorecard_updated_at":"2026-12-27T12:00:00Z"}"#,
    ) {
        Ok(v) => v,
        Err(err) => panic!("scorecard telemetry decode failed: {err}"),
    };
    assert!(scored_tele.score_available);
    assert_eq!(scored_tele.score_points, 88);
    assert_eq!(scored_tele.scorecard, "score 88/100 rtt=31ms");
    assert_eq!(scored_tele.scorecard_updated_at, "2026-12-27T12:00:00Z");

    let Ok(listener) = tokio::net::TcpListener::bind("127.0.0.1:0").await else {
        panic!("bind mock server failed");
    };
    let Ok(addr) = listener.local_addr() else {
        panic!("local_addr failed");
    };

    let server_task = tokio::spawn(async move {
        for idx in 0..2 {
            let Ok((mut stream, _)) = listener.accept().await else {
                break;
            };
            let mut buf = [0u8; 4096];
            let _ = stream.read(&mut buf).await;
            let response = if idx == 0 {
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"switched\":false,\"previous\":\"Edge-A\",\"target\":\"Edge-B\",\"reason\":\"prewarm timeout\"}"
            } else {
                "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\nnot found"
            };
            let _ = stream.write_all(response.as_bytes()).await;
        }
    });

    let Ok(client) = ControlApiClient::from_addr_and_token(&addr.to_string(), "secret-token")
    else {
        panic!("ControlApiClient init failed");
    };
    assert_eq!(client.metrics_url(), format!("http://{addr}/metrics"));

    let req = SelectorSwitchRequest {
        group: "代理选择".to_string(),
        target: "Edge-B".to_string(),
        prewarm: true,
        force: false,
        timeout_ms: Some(3000),
    };
    let Ok(resp) = client.switch_selector_outbound(&req).await else {
        panic!("first switch_selector_outbound call failed");
    };
    assert!(!resp.switched);
    assert_eq!(resp.previous, "Edge-A");
    assert_eq!(resp.target, "Edge-B");
    assert_eq!(resp.reason, "prewarm timeout");

    let err = client.switch_selector_outbound(&req).await;
    assert!(matches!(
        err,
        Err(ControlApiError::Status { status: 404, .. })
    ));
    let _ = server_task.await;
}

#[test]
fn lan_device_keys_trilingual_i18n_and_redaction_contracts() {
    use tsubasax_windows_ui::core_ssot::AppProfileRequest;
    use tsubasax_windows_ui::diagnostics::{redact_config, redact_text};
    use tsubasax_windows_ui::i18n::{TextKey, format_latency, t};
    use tsubasax_windows_ui::model::{
        LAN_DEVICE_KEY_PREFIX, LanDeviceKey, Language, MIN_LAN_DEVICE_KEY_LEN,
        generate_lan_device_key,
    };

    let key = generate_lan_device_key();
    assert!(key.starts_with(LAN_DEVICE_KEY_PREFIX));
    assert!(key.len() >= LAN_DEVICE_KEY_PREFIX.len() + 64);
    assert!(key.len() >= MIN_LAN_DEVICE_KEY_LEN);

    let dev = LanDeviceKey::new("Apple TV", "2026-12-28T00:00:00Z".to_string());
    let debug_str = format!("{dev:?}");
    assert!(!debug_str.contains(&dev.key));
    assert!(debug_str.contains("[REDACTED]"));

    let http_uri = dev.http_proxy_uri("192.168.1.10", 7890);
    let socks_uri = dev.socks5_proxy_uri("192.168.1.10", 7890);
    assert!(http_uri.starts_with("http://Apple%20TV:txlan_"));
    assert!(socks_uri.starts_with("socks5://Apple%20TV:txlan_"));
    assert!(!redact_text(&http_uri).contains(&dev.key));
    assert!(!redact_text(&dev.key).contains(&dev.key[6..]));

    let mut cfg = AppConfig::default();
    cfg.settings.allow_lan = true;
    cfg.settings.lan_devices.push(dev.clone());
    cfg.mesh.enabled = true;
    cfg.mesh.allow_remote_manage = true;

    let safe_cfg = redact_config(&cfg);
    assert_eq!(safe_cfg.settings.lan_devices[0].key, "<redacted>");

    let paths = ProfileRenderPaths::default();
    let req = AppProfileRequest::from_app_config(&cfg, &paths);
    assert_eq!(req.lan_devices.len(), 1);
    assert_eq!(req.lan_devices[0].name, "Apple TV");
    assert!(req.mesh.as_ref().is_some_and(|m| m.allow_remote_manage));

    let Ok(doc) = build_core_profile_value(&cfg, &paths) else {
        panic!("expected local profile build with lan_devices to succeed");
    };
    assert_eq!(doc["inbounds"][0]["users"][0]["username"], "Apple TV");
    assert_eq!(doc["inbounds"][0]["users"][0]["password"], dev.key);
    assert_eq!(doc["endpoints"][0]["allow_remote_manage"], true);
    let Some(rules) = doc["route"]["rules"].as_array() else {
        panic!("route.rules missing");
    };
    assert!(rules.iter().any(|r| {
        r["type"] == "logical"
            && r["mode"] == "and"
            && r["action"] == "reject"
            && r["rules"][0]["inbound"] == serde_json::json!(["mixed-in"])
            && r["rules"][1]["invert"] == true
    }));

    for lang in Language::all() {
        assert_ne!(t(lang, TextKey::NavOverview), "");
        assert_ne!(t(lang, TextKey::LanDevicesTitle), "");
        assert_ne!(t(lang, TextKey::MeshRemoteDenied), "");
        assert_ne!(format_latency(None, lang), "");
    }
    let Ok(ja_json) = serde_json::to_string(&Language::Ja) else {
        panic!("Language::Ja serialize failed");
    };
    assert_eq!(ja_json, "\"ja\"");
    assert_eq!(format_latency(None, Language::Ja), "タイムアウト");

    // Local profile_gen must fail-fast when lan_devices and lan_no_key_cidrs are both configured.
    cfg.settings
        .lan_no_key_cidrs
        .push("192.168.1.0/24".to_string());
    assert!(build_core_profile_value(&cfg, &paths).is_err());
}

#[tokio::test]
async fn mesh_remote_control_api_handles_status_switch_and_forbidden() {
    use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
    use tsubasax_windows_ui::control_api::{ControlApiClient, MeshRemoteSwitchRequest};

    let Ok(listener) = tokio::net::TcpListener::bind("127.0.0.1:0").await else {
        panic!("bind mock server failed");
    };
    let Ok(addr) = listener.local_addr() else {
        panic!("local_addr failed");
    };

    let server_task = tokio::spawn(async move {
        for idx in 0..5 {
            let Ok((mut stream, _)) = listener.accept().await else {
                break;
            };
            let mut buf = [0u8; 4096];
            let _ = stream.read(&mut buf).await;
            let response = match idx {
                0 => {
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"running\":true,\"version\":\"0.1.0\",\"mode\":\"Rule\",\"selected_default\":\"Edge-JP\",\"active_connections\":5,\"allow_remote_manage\":true,\"groups\":[{\"tag\":\"Proxy\",\"now\":\"Edge-JP\"}]}"
                }
                1 => {
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"switched\":true,\"confirmed\":true,\"commit_id\":\"c-1\",\"previous\":\"Edge-JP\",\"target\":\"Edge-SG\"}"
                }
                2 => {
                    "HTTP/1.1 403 Forbidden\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"message\":\"remote management disabled\"}"
                }
                3 => {
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"users\":[{\"name\":\"u1\"},{\"name\":\"u2\"}]}"
                }
                _ => {
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"flows\":[{\"id\":\"f1\"},{\"id\":\"f2\"},{\"id\":\"f3\"}]}"
                }
            };
            let _ = stream.write_all(response.as_bytes()).await;
        }
    });

    let Ok(client) = ControlApiClient::from_addr_and_token(&addr.to_string(), "tok") else {
        panic!("ControlApiClient init failed");
    };
    let Ok(st) = client.mesh_remote_status("home-mac", Some("primary")).await else {
        panic!("mesh_remote_status failed");
    };
    assert!(st.running);
    assert_eq!(st.version, "0.1.0");
    assert_eq!(st.active_connections, 5);
    assert_eq!(st.selected_default, "Edge-JP");
    assert_eq!(st.groups.len(), 1);
    assert_eq!(st.groups[0].now, "Edge-JP");

    let req = MeshRemoteSwitchRequest {
        group: "默认出口".to_string(),
        target: "Edge-SG".to_string(),
        prewarm: true,
        force: false,
        timeout_ms: Some(5000),
    };
    let Ok(sw) = client
        .mesh_remote_switch("home-mac", Some("primary"), &req)
        .await
    else {
        panic!("mesh_remote_switch failed");
    };
    assert!(sw.switched);
    assert!(sw.confirmed);
    assert_eq!(sw.target, "Edge-SG");

    let denied = client.mesh_remote_status("locked-box", None).await;
    assert!(
        denied
            .as_ref()
            .is_err_and(tsubasax_windows_ui::control_api::ControlApiError::is_forbidden)
    );

    let Ok(srv) = client
        .mesh_remote_server_summary("linux-vps", Some("primary"))
        .await
    else {
        panic!("mesh_remote_server_summary failed");
    };
    assert_eq!(srv.users_count + srv.flows_count, 5);
    let _ = server_task.await;
}

#[test]
fn mesh_node_name_normalization_and_validation_match_contract() {
    use tsubasax_windows_ui::model::Language;
    use tsubasax_windows_ui::presentation::{
        MESH_NODE_NAME_MAX_LEN, MeshNodeNameError, format_mesh_node_name_error,
        normalize_mesh_node_name, validate_mesh_node_name,
    };

    let cases = [
        ("Sia的 MacBook Pro", "mac", "sia-macbook-pro"),
        ("Sia 's iPhone 17", "iphone", "sia-s-iphone-17"),
        ("DESKTOP-7K2A9P", "windows", "desktop-7k2a9p"),
        ("home_pc", "windows", "home-pc"),
        ("vps.example.com", "machine", "vps"),
        ("  --My__PC--  ", "windows", "my-pc"),
        ("---我的电脑---", "windows", "windows"),
        ("   ", "windows", "windows"),
        ("", "", "machine"),
    ];
    for (raw, fallback, expected) in cases {
        let got = normalize_mesh_node_name(raw, fallback);
        assert_eq!(got, expected, "normalize({raw:?}, {fallback:?})");
        assert_eq!(validate_mesh_node_name(&got), Ok(()));
    }

    // Truncation at 63 bytes must strip any trailing hyphen left at the boundary.
    let boundary_raw = format!("{}-tail", "a".repeat(MESH_NODE_NAME_MAX_LEN - 1));
    let boundary_norm = normalize_mesh_node_name(&boundary_raw, "windows");
    assert_eq!(boundary_norm.len(), MESH_NODE_NAME_MAX_LEN - 1);
    assert!(!boundary_norm.ends_with('-'));
    assert_eq!(validate_mesh_node_name(&boundary_norm), Ok(()));

    assert_eq!(validate_mesh_node_name("a"), Ok(()));
    assert_eq!(validate_mesh_node_name("home-pc-01"), Ok(()));
    assert_eq!(validate_mesh_node_name(&"x".repeat(63)), Ok(()));
    assert_eq!(validate_mesh_node_name(""), Err(MeshNodeNameError::Empty));
    assert_eq!(
        validate_mesh_node_name(&"x".repeat(64)),
        Err(MeshNodeNameError::TooLong)
    );
    assert_eq!(
        validate_mesh_node_name("DESKTOP-1"),
        Err(MeshNodeNameError::InvalidChars)
    );
    assert_eq!(
        validate_mesh_node_name("home_pc"),
        Err(MeshNodeNameError::InvalidChars)
    );
    assert_eq!(
        validate_mesh_node_name("中文节点"),
        Err(MeshNodeNameError::InvalidChars)
    );
    assert_eq!(
        validate_mesh_node_name("-bad"),
        Err(MeshNodeNameError::LeadingOrTrailingHyphen)
    );
    assert_eq!(
        validate_mesh_node_name("bad-"),
        Err(MeshNodeNameError::LeadingOrTrailingHyphen)
    );

    let err_msg = format_mesh_node_name_error(
        "DESKTOP-7K2A9P",
        MeshNodeNameError::InvalidChars,
        Language::ZhCn,
    );
    assert!(err_msg.contains("desktop-7k2a9p"));
}

#[test]
fn mesh_api_error_formats_contract_codes_and_strips_raw_http_json() {
    use tsubasax_windows_ui::control_api::ControlApiError;
    use tsubasax_windows_ui::model::Language;
    use tsubasax_windows_ui::presentation::format_mesh_api_error;

    let structured_cases = [
        (
            400,
            r#"{"code":"invalid_node_name","message":"invalid mesh node name \"Bad\"","suggestion":"bad"}"#,
            Some("bad"),
        ),
        (
            409,
            r#"{"code":"name_conflict","message":"name already taken"}"#,
            None,
        ),
        (
            409,
            r#"{"code":"already_joined","message":"already joined"}"#,
            None,
        ),
        (404, r#"{"code":"not_joined","message":"not joined"}"#, None),
        (
            404,
            r#"{"code":"network_not_found","message":"network not found"}"#,
            None,
        ),
        (
            400,
            r#"{"code":"invalid_join_line","message":"invalid mesh invitation line"}"#,
            None,
        ),
        (
            503,
            r#"{"code":"mesh_not_configured","message":"tsubasa-mesh endpoint is not configured"}"#,
            None,
        ),
        (
            400,
            r#"{"code":"owner_key_required","message":"owner key required"}"#,
            None,
        ),
        (
            400,
            r#"{"code":"invalid_request","message":"invalid request"}"#,
            None,
        ),
        (500, r#"{"code":"io_error","message":"disk full"}"#, None),
    ];

    for (status, body, expected_substr) in structured_cases {
        let err = ControlApiError::Status {
            status,
            body: body.to_string(),
        };
        assert!(err.parse_structured_error().is_some());
        for lang in [Language::ZhCn, Language::En, Language::Ja] {
            let formatted = format_mesh_api_error(&err, lang);
            assert_ne!(formatted, "");
            assert!(!formatted.contains("HTTP "), "leaked status: {formatted}");
            assert!(!formatted.contains('{'), "leaked JSON: {formatted}");
            if let Some(sub) = expected_substr {
                assert!(
                    formatted.contains(sub),
                    "missing suggestion {sub:?} in {formatted:?}"
                );
            }
        }
    }

    // Legacy core response without `code` field must still be mapped without leaking raw JSON.
    let legacy_err = ControlApiError::Status {
        status: 400,
        body: r#"{"message":"invalid mesh node name \"Sia的 MacBook Pro\""}"#.to_string(),
    };
    let formatted_legacy = format_mesh_api_error(&legacy_err, Language::ZhCn);
    assert!(!formatted_legacy.contains('{'));
    assert!(!formatted_legacy.contains("HTTP"));
    assert!(formatted_legacy.contains("设备名称格式无效"));
}

#[test]
fn mesh_exit_rename_and_persisted_state_detection_work() {
    use tsubasax_windows_ui::i18n::{TextKey, t};
    use tsubasax_windows_ui::model::{Language, MeshExitConfig};
    use tsubasax_windows_ui::presentation::rename_mesh_exits_for_node;
    use tsubasax_windows_ui::runtime::has_persisted_mesh_state;

    let mut exits = vec![
        MeshExitConfig {
            tag: "组网出口 · home-pc".to_string(),
            exit_node: "home-pc".to_string(),
            via_node: String::new(),
            enabled: true,
        },
        MeshExitConfig {
            tag: "组网出口 · home-pc>tokyo".to_string(),
            exit_node: "tokyo".to_string(),
            via_node: "home-pc".to_string(),
            enabled: true,
        },
        MeshExitConfig {
            tag: "自定义标签".to_string(),
            exit_node: "home-pc".to_string(),
            via_node: String::new(),
            enabled: true,
        },
    ];
    assert!(rename_mesh_exits_for_node(&mut exits, "home-pc", "studio"));
    assert_eq!(exits[0].exit_node, "studio");
    assert_eq!(exits[0].tag, "组网出口 · studio");
    assert_eq!(exits[1].via_node, "studio");
    assert_eq!(exits[1].tag, "组网出口 · studio>tokyo");
    assert_eq!(exits[2].exit_node, "studio");
    assert_eq!(exits[2].tag, "自定义标签");
    assert!(!rename_mesh_exits_for_node(&mut exits, "studio", "studio"));

    let Ok(dir) = tempfile::tempdir() else {
        panic!("tempdir failed");
    };
    assert!(!has_persisted_mesh_state(dir.path()));
    assert!(fs::create_dir_all(dir.path().join("primary")).is_ok());
    assert!(!has_persisted_mesh_state(dir.path()));
    assert!(fs::write(dir.path().join("primary").join("network"), b"ok").is_ok());
    assert!(has_persisted_mesh_state(dir.path()));

    let keys = [
        TextKey::MeshNodeNameRuleHint,
        TextKey::MeshNodeNameInvalidEmpty,
        TextKey::MeshNodeNameInvalidTooLong,
        TextKey::MeshNodeNameInvalidChars,
        TextKey::MeshNodeNameInvalidHyphen,
        TextKey::MeshNodeNameApplySuggestion,
        TextKey::MeshErrInvalidNodeName,
        TextKey::MeshErrNameConflict,
        TextKey::MeshErrAlreadyJoined,
        TextKey::MeshErrNotJoined,
        TextKey::MeshErrInvalidJoinLine,
        TextKey::MeshErrNotConfigured,
        TextKey::MeshErrOwnerKeyRequired,
        TextKey::MeshErrInvalidRequest,
        TextKey::MeshErrIo,
        TextKey::MeshErrConnectionFailed,
        TextKey::MeshCoreStoppedTitle,
        TextKey::MeshCoreStoppedDesc,
        TextKey::MeshCoreStoppedAction,
        TextKey::MeshSystemProxyBannerTitle,
        TextKey::MeshSystemProxyBannerDesc,
        TextKey::MeshSystemProxyBannerSwitchTun,
    ];
    for lang in [Language::ZhCn, Language::En, Language::Ja] {
        for key in keys {
            assert_ne!(t(lang, key).trim(), "");
        }
    }
}

#[test]
fn mesh_status_v2_contract_fallback_four_states_and_diagnostics() {
    use tsubasax_windows_ui::control_api::MeshNetworkView;
    use tsubasax_windows_ui::model::Language;
    use tsubasax_windows_ui::presentation::{
        MeshConnectivityDiagnostic, MeshPeerPresence, classify_mesh_peer_presence,
        diagnose_mesh_connectivity, format_mesh_peer_secondary_line, format_mesh_peer_title,
    };

    // Legacy core response omitting `in`, `has_public_anchor`, `can_manage`, `pending_peer_count`
    let legacy_json = r#"{
        "id": "primary",
        "self": "aaaa1111bbbb2222",
        "self_name": "home-pc",
        "nodes": [
            {"id": "aaaa1111bbbb2222", "name": "home-pc", "can": "own", "inside": "10.0.0.1"},
            {"id": "1412f9539af0b822", "name": "", "can": "own", "inside": ""},
            {"id": "cccc3333dddd4444", "name": "tokyo-vps", "can": "server", "inside": "10.0.0.2", "at": ["203.0.113.10:443"]}
        ]
    }"#;
    let Ok(legacy): Result<MeshNetworkView, _> = serde_json::from_str(legacy_json) else {
        panic!("legacy MeshNetworkView decode failed");
    };
    assert!(legacy.is_in);
    assert!(legacy.effective_has_public_anchor());
    assert!(legacy.effective_can_manage());
    assert_eq!(legacy.effective_pending_peer_count(), 1);
    assert_eq!(
        diagnose_mesh_connectivity(&legacy, false),
        MeshConnectivityDiagnostic::Healthy
    );

    // Explicit v2 diagnostic fields from updated core
    let v2_json = r#"{
        "id": "primary",
        "in": false,
        "has_public_anchor": false,
        "can_manage": false,
        "pending_peer_count": 2,
        "self": "self111122223333",
        "self_name": "laptop",
        "nodes": [
            {"id": "self111122223333", "name": "laptop", "can": "member", "inside": "10.0.0.1"},
            {"id": "1412f9539af0b822", "name": "", "can": "member", "inside": ""}
        ]
    }"#;
    let Ok(v2): Result<MeshNetworkView, _> = serde_json::from_str(v2_json) else {
        panic!("v2 MeshNetworkView decode failed");
    };
    assert!(!v2.is_in);
    assert!(!v2.effective_has_public_anchor());
    assert!(!v2.effective_can_manage());
    assert_eq!(v2.effective_pending_peer_count(), 2);
    assert_eq!(
        diagnose_mesh_connectivity(&v2, false),
        MeshConnectivityDiagnostic::NeedsDht
    );
    assert_eq!(
        diagnose_mesh_connectivity(&v2, true),
        MeshConnectivityDiagnostic::SuggestPublicAnchor
    );

    // Four-state presence & unsynced peer title formatting
    let pending_peer = &v2.nodes[1];
    assert_eq!(
        classify_mesh_peer_presence(&v2, &v2.nodes[0]),
        MeshPeerPresence::SelfNode
    );
    assert_eq!(
        classify_mesh_peer_presence(&v2, pending_peer),
        MeshPeerPresence::AwaitingHandshake
    );
    assert_eq!(
        format_mesh_peer_title(pending_peer, Language::ZhCn),
        "等待同步设备名 (1412f953)"
    );
    assert_eq!(
        format_mesh_peer_title(pending_peer, Language::En),
        "Syncing device name (1412f953)"
    );
    assert!(
        format_mesh_peer_secondary_line(&v2, pending_peer, Language::ZhCn)
            .contains("等待握手分配内网 IP")
    );
}

#[test]
fn mesh_four_state_presence_formatting() {
    use tsubasax_windows_ui::control_api::{MeshNetworkView, MeshPeerLink, MeshPeerNode};
    use tsubasax_windows_ui::model::Language;
    use tsubasax_windows_ui::presentation::{
        MeshPeerPresence, classify_mesh_peer_presence, format_mesh_peer_presence_label,
        format_mesh_server_invite_guidance, format_mesh_service_http_url,
    };

    let online_net = MeshNetworkView {
        id: "primary".to_string(),
        self_id: "me".to_string(),
        self_name: "win".to_string(),
        is_in: true,
        nodes: vec![
            MeshPeerNode {
                id: "me".to_string(),
                name: "win".to_string(),
                inside: "10.0.0.1".to_string(),
                links: vec![
                    MeshPeerLink {
                        to: "p1".to_string(),
                        name: "nas".to_string(),
                        rtt_ms: 18.0,
                        ..MeshPeerLink::default()
                    },
                    MeshPeerLink {
                        to: "p2".to_string(),
                        name: "phone".to_string(),
                        rtt_ms: 42.0,
                        by: "tokyo".to_string(),
                        ..MeshPeerLink::default()
                    },
                ],
                ..MeshPeerNode::default()
            },
            MeshPeerNode {
                id: "p1".to_string(),
                name: "nas".to_string(),
                inside: "10.0.0.2".to_string(),
                ..MeshPeerNode::default()
            },
            MeshPeerNode {
                id: "p2".to_string(),
                name: "phone".to_string(),
                inside: "10.0.0.3".to_string(),
                ..MeshPeerNode::default()
            },
            MeshPeerNode {
                id: "p3".to_string(),
                name: "sleeping".to_string(),
                inside: "10.0.0.4".to_string(),
                ..MeshPeerNode::default()
            },
        ],
        ..MeshNetworkView::default()
    };
    let direct_state = classify_mesh_peer_presence(&online_net, &online_net.nodes[1]);
    let relay_state = classify_mesh_peer_presence(&online_net, &online_net.nodes[2]);
    let offline_state = classify_mesh_peer_presence(&online_net, &online_net.nodes[3]);
    assert_eq!(
        format_mesh_peer_presence_label(&direct_state, Language::ZhCn),
        "直连 · 18 ms"
    );
    assert_eq!(
        format_mesh_peer_presence_label(&relay_state, Language::ZhCn),
        "经 tokyo 中转 · 42 ms"
    );
    assert_eq!(offline_state, MeshPeerPresence::Offline);
    assert_eq!(
        format_mesh_service_http_url("home-pc", 8080),
        "http://home-pc.internal:8080"
    );
    for lang in [Language::ZhCn, Language::En, Language::Ja] {
        let guide = format_mesh_server_invite_guidance("tsubasa-join:abc", lang);
        assert!(
            guide.contains("tsubasax-node mesh join 'tsubasa-join:abc' -name <node-name>"),
            "missing executable mesh join step for {lang:?}: {guide}"
        );
        assert!(
            guide.contains("tsubasax-node mesh change <node-name> -at <PUBLIC_IP:PORT>"),
            "missing executable mesh change -at step for {lang:?}: {guide}"
        );
        assert!(
            !guide.contains("mesh join 'tsubasa-join:abc' -at"),
            "invalid -at flag on mesh join for {lang:?}: {guide}"
        );
    }
}

#[test]
fn mesh_default_name_rejects_localhost_and_can_manage_requires_in_network() {
    use tsubasax_windows_ui::control_api::MeshNetworkView;
    use tsubasax_windows_ui::presentation::default_windows_mesh_node_name_from_host;

    for raw in [
        "",
        "   ",
        "localhost",
        "LOCALHOST",
        "localhost.localdomain",
        "LOCALHOST.LOCALDOMAIN",
        "...",
    ] {
        assert_eq!(
            default_windows_mesh_node_name_from_host(raw),
            "windows",
            "expected localhost/empty host {raw:?} to fall back to windows"
        );
    }
    assert_eq!(
        default_windows_mesh_node_name_from_host("DESKTOP-7K2A9P"),
        "desktop-7k2a9p"
    );
    assert_eq!(
        default_windows_mesh_node_name_from_host("workstation.corp.local"),
        "workstation"
    );

    let cases = [
        (true, "admit,relay", false, true),
        (false, "admit,relay", false, false),
        (true, "admit,invited", false, false),
        (true, "admit,revoked", false, false),
        (true, "out", false, false),
        (true, "admit,relay", true, false),
        (true, "open,relay", false, false),
    ];
    for (is_in, can, revoked, expected) in cases {
        let payload = format!(
            r#"{{
                "id": "primary",
                "in": {is_in},
                "self": "self-node-id",
                "self_name": "win",
                "nodes": [
                    {{"id": "self-node-id", "name": "win", "can": "{can}", "revoked": {revoked}, "inside": "10.0.0.1"}}
                ]
            }}"#
        );
        let Ok(net): Result<MeshNetworkView, _> = serde_json::from_str(&payload) else {
            panic!("MeshNetworkView decode failed");
        };
        assert_eq!(
            net.effective_can_manage(),
            expected,
            "unexpected effective_can_manage for in={is_in}, can={can}, revoked={revoked}"
        );
    }
}

#[test]
fn mesh_revoked_out_peers_are_filtered_and_do_not_trigger_awaiting_or_anchor_banner() {
    use tsubasax_windows_ui::control_api::MeshNetworkView;
    use tsubasax_windows_ui::presentation::{
        MeshConnectivityDiagnostic, MeshPeerPresence, classify_mesh_peer_presence,
        diagnose_mesh_connectivity,
    };

    let with_revoked_out = r#"{
        "id": "primary",
        "in": true,
        "self": "self-1",
        "self_name": "win",
        "nodes": [
            {
                "id": "self-1",
                "name": "win",
                "can": "open,leave,manage,admit",
                "inside": "10.0.0.1",
                "links": [{"to": "peer-1", "name": "iphone", "rtt_ms": 9.0, "via": false}]
            },
            {
                "id": "peer-1",
                "name": "iphone",
                "can": "open,leave,manage,admit",
                "inside": "10.0.0.2"
            },
            {
                "id": "revoked-1",
                "name": "localhost",
                "can": "out",
                "at": ["198.51.100.2:4433"],
                "signed_at": ["198.51.100.2:4433"],
                "inside": ""
            },
            {
                "id": "revoked-2",
                "name": "stale",
                "can": "open",
                "revoked": true,
                "inside": ""
            }
        ]
    }"#;
    let Ok(net): Result<MeshNetworkView, _> = serde_json::from_str(with_revoked_out) else {
        panic!("MeshNetworkView with revoked peers decode failed");
    };
    let active_ids: Vec<&str> = net.active_nodes().map(|n| n.id.as_str()).collect();
    assert_eq!(active_ids, vec!["self-1", "peer-1"]);
    assert!(net.nodes[2].is_revoked());
    assert!(net.nodes[3].is_revoked());
    assert!(!net.effective_has_public_anchor());
    assert_eq!(
        classify_mesh_peer_presence(&net, &net.nodes[2]),
        MeshPeerPresence::Offline
    );
    assert_eq!(net.effective_pending_peer_count(), 0);
    assert_eq!(
        diagnose_mesh_connectivity(&net, true),
        MeshConnectivityDiagnostic::Healthy
    );

    let revoked_self = r#"{
        "id": "primary",
        "in": true,
        "self": "self-1",
        "self_name": "win",
        "nodes": [
            {"id": "self-1", "name": "win", "can": "out", "inside": ""},
            {"id": "peer-1", "name": "iphone", "can": "open,admit", "inside": "10.0.0.2"}
        ]
    }"#;
    let Ok(revoked_self_net): Result<MeshNetworkView, _> = serde_json::from_str(revoked_self)
    else {
        panic!("MeshNetworkView with revoked self decode failed");
    };
    assert!(!revoked_self_net.effective_can_manage());
    assert_eq!(
        diagnose_mesh_connectivity(&revoked_self_net, false),
        MeshConnectivityDiagnostic::Healthy
    );
    assert_eq!(
        diagnose_mesh_connectivity(&revoked_self_net, true),
        MeshConnectivityDiagnostic::Healthy
    );
}

#[test]
fn mesh_redesign_trilingual_i18n_keys_non_empty() {
    use tsubasax_windows_ui::i18n::{TextKey, t};
    use tsubasax_windows_ui::model::Language;

    let new_keys = [
        TextKey::MeshAddDeviceButton,
        TextKey::MeshAcceptShareButton,
        TextKey::MeshOnboardingStep1,
        TextKey::MeshOnboardingStep2,
        TextKey::MeshOnboardingStep3,
        TextKey::MeshCreatePrimaryButton,
        TextKey::MeshJoinSecondaryButton,
        TextKey::MeshOwnerKeySaveAndAddDevice,
        TextKey::MeshInviteAdvancedToggle,
        TextKey::MeshServerGuidanceTitle,
        TextKey::MeshServerGuidanceCopy,
        TextKey::MeshDiagNeedsDhtTitle,
        TextKey::MeshDiagNeedsDhtDesc,
        TextKey::MeshDiagNeedsDhtAction,
        TextKey::MeshDiagSuggestAnchorTitle,
        TextKey::MeshDiagSuggestAnchorDesc,
        TextKey::MeshDiagSuggestAnchorAction,
        TextKey::MeshPeerSyncingName,
        TextKey::MeshPeerStateSelf,
        TextKey::MeshPeerStateAwaitingHandshake,
        TextKey::MeshPeerStateOffline,
        TextKey::MeshPeerAwaitingInsideIp,
        TextKey::MeshLocalServicesTitle,
        TextKey::MeshLocalServicesDisabledHint,
        TextKey::MeshLocalServicesLoopbackNote,
        TextKey::MeshCopyInsideIpTooltip,
    ];
    for lang in [Language::ZhCn, Language::En, Language::Ja] {
        for key in new_keys {
            assert_ne!(t(lang, key).trim(), "");
        }
    }
}

#[test]
fn desktop_defaults_bypass_loss_in_and_scorecard_formatting_match_contract() {
    use tsubasax_windows_ui::control_api::OutboundTelemetry;
    use tsubasax_windows_ui::model::{AppSettings, DEFAULT_URL_TEST, Language};
    use tsubasax_windows_ui::presentation::{
        ScorecardGrade, classify_scorecard_points, format_scorecard_grade_label,
        format_scorecard_timestamp_with_context,
    };

    assert_eq!(DEFAULT_URL_TEST, "http://www.gstatic.com/generate_204");
    assert_eq!(DEFAULT_FAKEIP_TTL, 60);

    let bypass = AppSettings::default().system_proxy_bypass;
    for expected in [
        "localhost",
        "127.*",
        "[::1]",
        "10.*",
        "169.254.*",
        "192.168.*",
        "*.local",
        "<local>",
    ] {
        assert!(
            bypass.iter().any(|entry| entry == expected),
            "missing Windows bypass entry {expected}"
        );
    }
    for octet in 16..=31 {
        let pattern = format!("172.{octet}.*");
        assert!(
            bypass.iter().any(|entry| entry == &pattern),
            "missing RFC1918 Windows bypass entry {pattern}"
        );
    }
    assert!(
        bypass.iter().all(|entry| !entry.contains('/')),
        "WinINET ProxyOverride must not contain CIDR entries"
    );

    let with_loss_in = r#"{"tag":"edge","loss_rate":0.12,"loss_in_rate":0.09}"#;
    let Ok(tele_new): Result<OutboundTelemetry, _> = serde_json::from_str(with_loss_in) else {
        panic!("OutboundTelemetry with loss_in_rate failed to decode");
    };
    assert_eq!(tele_new.loss_in_rate, Some(0.09));

    let without_loss_in = r#"{"tag":"edge","loss_rate":0.05}"#;
    let Ok(tele_old): Result<OutboundTelemetry, _> = serde_json::from_str(without_loss_in) else {
        panic!("Legacy OutboundTelemetry without loss_in_rate failed to decode");
    };
    assert_eq!(tele_old.loss_in_rate, None);

    assert_eq!(classify_scorecard_points(100), ScorecardGrade::Excellent);
    assert_eq!(classify_scorecard_points(85), ScorecardGrade::Excellent);
    assert_eq!(classify_scorecard_points(84), ScorecardGrade::Good);
    assert_eq!(classify_scorecard_points(70), ScorecardGrade::Good);
    assert_eq!(classify_scorecard_points(69), ScorecardGrade::Fair);
    assert_eq!(classify_scorecard_points(50), ScorecardGrade::Fair);
    assert_eq!(classify_scorecard_points(49), ScorecardGrade::Poor);
    assert_eq!(classify_scorecard_points(0), ScorecardGrade::Poor);
    for lang in [Language::ZhCn, Language::En, Language::Ja] {
        for grade in [
            ScorecardGrade::Excellent,
            ScorecardGrade::Good,
            ScorecardGrade::Fair,
            ScorecardGrade::Poor,
        ] {
            assert_ne!(format_scorecard_grade_label(grade, lang).trim(), "");
        }
    }

    let Ok(plus8) = time::UtcOffset::from_hms(8, 0, 0) else {
        panic!("invalid utc offset");
    };
    let Ok(today) = time::Date::from_calendar_date(2026, time::Month::December, 30) else {
        panic!("invalid date");
    };
    assert_eq!(
        format_scorecard_timestamp_with_context("2026-12-30T04:15:22Z", plus8, today),
        "12:15"
    );
    assert_eq!(
        format_scorecard_timestamp_with_context("2026-12-29T18:05:00Z", plus8, today),
        "02:05"
    );
    assert_eq!(
        format_scorecard_timestamp_with_context("2026-12-29T10:05:00Z", plus8, today),
        "12-29 18:05"
    );
    assert_eq!(
        format_scorecard_timestamp_with_context("not-a-timestamp", plus8, today),
        "not-a-timestamp"
    );
}

#[tokio::test]
async fn traffic_history_endpoint_and_backfill_hydrate_oscilloscope_ring() {
    use std::collections::VecDeque;

    use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
    use tsubasax_windows_ui::control_api::TrafficHistoryResponse;
    use tsubasax_windows_ui::runtime::{
        TRAFFIC_HISTORY_LEN, TrafficSample, backfill_traffic_history,
    };

    let mut ring: VecDeque<TrafficSample> = VecDeque::new();
    let short = TrafficHistoryResponse {
        interval_seconds: 1,
        end_unix: 1_700_000_000,
        up: vec![1024, -5, 4096],
        down: vec![2048, 8192, 16384],
    };
    let (peak_up, peak_down) = backfill_traffic_history(&mut ring, &short);
    assert_eq!(ring.len(), TRAFFIC_HISTORY_LEN);
    assert_eq!(peak_up, 4096);
    assert_eq!(peak_down, 16384);
    assert_eq!(ring[0].up_bps, 0);
    assert_eq!(ring[0].label, "-59s");
    assert_eq!(ring[TRAFFIC_HISTORY_LEN - 3].up_bps, 1024);
    assert_eq!(ring[TRAFFIC_HISTORY_LEN - 2].up_bps, 0);
    assert_eq!(ring[TRAFFIC_HISTORY_LEN - 1].up_bps, 4096);
    assert_eq!(ring[TRAFFIC_HISTORY_LEN - 1].down_bps, 16384);
    assert_eq!(ring[TRAFFIC_HISTORY_LEN - 1].label, "现在");

    let Ok(listener) = TcpListener::bind("127.0.0.1:0").await else {
        panic!("bind mock server failed");
    };
    let Ok(addr) = listener.local_addr() else {
        panic!("local_addr failed");
    };
    let server = tokio::spawn(async move {
        if let Ok((mut stream, _)) = listener.accept().await {
            let mut buf = [0_u8; 2048];
            let Ok(n) = stream.read(&mut buf).await else {
                return;
            };
            let req = String::from_utf8_lossy(&buf[..n]);
            assert!(req.starts_with("GET /tsubasax/traffic-history "));
            assert!(
                req.contains("authorization: Bearer secret-tok")
                    || req.contains("Authorization: Bearer secret-tok")
            );
            let body =
                r#"{"interval_seconds":1,"end_unix":1700000060,"up":[100,200],"down":[300,400]}"#;
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                body.len(),
                body
            );
            let _ = stream.write_all(resp.as_bytes()).await;
        }
    });

    let Ok(client) = ControlApiClient::from_addr_and_token(&addr.to_string(), "secret-tok") else {
        panic!("ControlApiClient init failed");
    };
    let Ok(resp) = client.get_traffic_history().await else {
        panic!("get_traffic_history failed");
    };
    assert_eq!(resp.interval_seconds, 1);
    assert_eq!(resp.up, vec![100, 200]);
    assert_eq!(resp.down, vec![300, 400]);
    assert!(server.await.is_ok());
}
