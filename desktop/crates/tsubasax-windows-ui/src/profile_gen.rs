use std::collections::BTreeSet;
use std::net::IpAddr;
use std::path::Path;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64_STANDARD;
use serde_json::{Map, Value, json};
use thiserror::Error;

use crate::model::{
    AppConfig, DirectDnsProtocol, GROUP_AI, GROUP_AUTO, GROUP_DEFAULT, GROUP_DIRECT_CN,
    GROUP_FALLBACK, OUTBOUND_BLOCK, OUTBOUND_DIRECT, RemoteDnsProtocol, RuleMatcherKind,
    TsubasaNode, UiInboundMode, UserRule, is_reserved_tag,
};
use crate::tsubasa_uri::{TRANSPORT_AUTO, TRANSPORT_TCP, normalize_node_ip, normalize_tls_pin};

pub const DNS_SERVER_BOOTSTRAP: &str = "dns-bootstrap";
pub const DNS_SERVER_LOCAL: &str = "dns-local";
pub const DNS_SERVER_DIRECT: &str = "dns-direct";
pub const DNS_SERVER_REMOTE: &str = "dns-remote";
pub const DNS_SERVER_FAKEIP: &str = "dns-fakeip";
pub const DEFAULT_FAKEIP_TTL: u32 = 60;
pub const LOCAL_DOMAIN_SUFFIXES: &[&str] = &[
    "localhost",
    "local",
    "lan",
    "home.arpa",
    "internal",
    "localdomain",
    "home",
    "corp",
    "intranet",
    "private",
];

pub const RULESET_GEOSITE_CN: &str = "geosite-cn";
pub const RULESET_GEOIP_CN: &str = "geoip-cn";
pub const RULESET_GEOSITE_AI: &str = "geosite-ai";
pub const MESH_ENDPOINT_TAG: &str = "mesh";
pub const MESH_ENDPOINT_TYPE: &str = "tsubasa-mesh";
pub const MESH_DNS_TAG: &str = "mesh-dns";
pub const MESH_DNS_TYPE: &str = "tsubasa-mesh";
pub const MESH_EXIT_OUTBOUND_TYPE: &str = "tsubasa-mesh-exit";

#[derive(Debug, Error)]
pub enum ProfileGenError {
    #[error("节点名称冲突或无效: {0}")]
    InvalidNodeTag(String),
    #[error("节点服务器地址或 TLS 参数无效: {0}")]
    InvalidNodeServer(String),
    #[error("节点 {0} 使用 TCP/AnyTLS 传输时缺少密码")]
    MissingAnyTlsPassword(String),
    #[error("自定义策略组无效: {0}")]
    InvalidCustomGroup(String),
    #[error("自定义规则无效: {0}")]
    InvalidUserRule(String),
    #[error("DNS 配置无效: {0}")]
    InvalidDns(String),
    #[error("局域网代理配置无效: {0}")]
    InvalidLanConfig(String),
    #[error("JSON 序列化失败: {0}")]
    Serialize(#[from] serde_json::Error),
}

#[derive(Debug, Clone, Default)]
pub struct ProfileRenderPaths {
    pub cache_file_path: Option<String>,
    pub ruleset_dir: Option<String>,
    pub mesh_state_dir: Option<String>,
}

/// Generates a desktop `tsubasax-core` JSON configuration compatible with `core/profile/profile.go`
/// and `tsubasax-helper::config_render`.
pub fn generate_core_profile_json(
    cfg: &AppConfig,
    paths: &ProfileRenderPaths,
) -> Result<String, ProfileGenError> {
    let value = build_core_profile_value(cfg, paths)?;
    Ok(serde_json::to_string_pretty(&value)?)
}

/// Generates a zero-inbound ephemeral `tsubasax-core` JSON config used solely for offline
/// node URL-Test latency probing without modifying system proxy or TUN interfaces.
///
/// Only includes the requested target nodes (or all active nodes when `target_nodes` is empty)
/// and omits top-level `urltest`/`fallback`/custom groups so `tsubasax-core` does not trigger
/// `PostStart` background probe storms across the entire subscription. `auto` nodes expand into
/// `::tsubasa` / `::anytls` with a per-node `fallback` group matching Go Core SSOT so UDP-blocked
/// nodes probe consistently with the SSOT path, while `tcp` nodes emit `anytls` directly.
pub fn generate_delay_probe_profile_json(
    cfg: &AppConfig,
    target_nodes: &[String],
    control_addr: &str,
    bearer_token: &str,
) -> Result<String, ProfileGenError> {
    let target_filter: BTreeSet<&str> = target_nodes.iter().map(String::as_str).collect();
    let mut outbounds = Vec::new();
    let mut declared = BTreeSet::new();
    let mut node_tags = Vec::new();

    let test_url = if cfg.settings.url_test_url.trim().is_empty() {
        crate::model::DEFAULT_URL_TEST
    } else {
        cfg.settings.url_test_url.trim()
    };

    for node in cfg.active_nodes() {
        let tag = node.name.trim();
        if tag.is_empty() || is_reserved_tag(tag) {
            continue;
        }
        if !target_filter.is_empty() && !target_filter.contains(tag) {
            continue;
        }
        if !declared.insert(tag.to_string()) {
            return Err(ProfileGenError::InvalidNodeTag(format!("重复节点: {tag}")));
        }
        node_tags.push(tag.to_string());
        let (expanded, extra_tags) =
            expand_node_outbounds(node, tag, test_url, &cfg.settings.protocol_defaults, true)?;
        for extra in extra_tags {
            if !declared.insert(extra.clone()) {
                return Err(ProfileGenError::InvalidNodeTag(format!(
                    "节点展开标签冲突: {extra}"
                )));
            }
        }
        outbounds.extend(expanded);
    }

    outbounds.push(json!({"type": "direct", "tag": OUTBOUND_DIRECT}));
    outbounds.push(json!({"type": "block", "tag": OUTBOUND_BLOCK}));

    let mut selector_members = Vec::with_capacity(node_tags.len() + 1);
    selector_members.extend(node_tags);
    selector_members.push(OUTBOUND_DIRECT.to_string());
    outbounds.push(json!({
        "type": "selector",
        "tag": GROUP_DEFAULT,
        "outbounds": selector_members,
        "default": OUTBOUND_DIRECT
    }));

    let strategy = if cfg.settings.dns.enable_ipv6 {
        "prefer_ipv4"
    } else {
        "ipv4_only"
    };
    let value = json!({
        "log": {
            "level": "error",
            "timestamp": false
        },
        "dns": {
            "servers": [
                {
                    "tag": "local",
                    "type": "local"
                }
            ],
            "final": "local",
            "strategy": strategy
        },
        "inbounds": [],
        "outbounds": outbounds,
        "route": {
            "final": OUTBOUND_DIRECT,
            "default_domain_resolver": "local"
        },
        "experimental": {
            "clash_api": {
                "external_controller": control_addr,
                "secret": bearer_token,
                "default_mode": "rule"
            }
        }
    });
    Ok(serde_json::to_string(&value)?)
}

pub fn build_core_profile_value(
    cfg: &AppConfig,
    paths: &ProfileRenderPaths,
) -> Result<Value, ProfileGenError> {
    let endpoints = build_mesh_endpoints(cfg, paths.mesh_state_dir.as_deref());
    let has_mesh = !endpoints.is_empty();
    let (outbounds, mut declared_tags) = build_outbounds(cfg)?;
    if has_mesh {
        declared_tags.insert(MESH_ENDPOINT_TAG.to_string());
    }
    let (rule_sets, rule_set_tags) = build_local_rulesets(cfg, paths.ruleset_dir.as_deref());
    let inbounds = build_inbounds(cfg);
    let (mut dns, local_dns_tag) = build_dns(cfg, &rule_set_tags)?;
    if has_mesh {
        inject_mesh_dns(&mut dns);
    }
    let mut route = build_route(
        cfg,
        &declared_tags,
        &rule_sets,
        &rule_set_tags,
        local_dns_tag,
    )?;
    if has_mesh {
        inject_mesh_route(&mut route);
    }
    let experimental = build_experimental(cfg, paths.cache_file_path.as_deref());

    let log_level = if cfg.settings.log_level.trim().is_empty() {
        "info"
    } else {
        cfg.settings.log_level.trim()
    };

    let mut doc = Map::new();
    doc.insert(
        "log".to_string(),
        json!({
            "level": log_level,
            "timestamp": true
        }),
    );
    doc.insert("dns".to_string(), dns);
    doc.insert("inbounds".to_string(), Value::Array(inbounds));
    doc.insert("outbounds".to_string(), Value::Array(outbounds));
    if has_mesh {
        doc.insert("endpoints".to_string(), Value::Array(endpoints));
    }
    doc.insert("route".to_string(), route);
    doc.insert("experimental".to_string(), experimental);
    Ok(Value::Object(doc))
}

fn build_mesh_endpoints(cfg: &AppConfig, state_dir: Option<&str>) -> Vec<Value> {
    if !cfg.mesh.enabled {
        return Vec::new();
    }
    let transport = match cfg.mesh.transport.trim().to_ascii_lowercase().as_str() {
        "auto" => "auto",
        _ => "udp",
    };
    let mut ep = Map::new();
    ep.insert("type".to_string(), json!(MESH_ENDPOINT_TYPE));
    ep.insert("tag".to_string(), json!(MESH_ENDPOINT_TAG));
    ep.insert("transport".to_string(), json!(transport));
    ep.insert("enable_dht".to_string(), json!(cfg.mesh.enable_dht));
    ep.insert(
        "expose_local_ports".to_string(),
        json!(cfg.mesh.expose_local_ports),
    );
    if cfg.mesh.allow_remote_manage {
        ep.insert("allow_remote_manage".to_string(), json!(true));
    }
    if let Some(dir) = state_dir.map(str::trim).filter(|s| !s.is_empty()) {
        ep.insert("state_dir".to_string(), json!(dir));
    }
    vec![Value::Object(ep)]
}

fn inject_mesh_dns(dns: &mut Value) {
    if let Some(servers) = dns.get_mut("servers").and_then(Value::as_array_mut) {
        servers.push(json!({
            "type": MESH_DNS_TYPE,
            "tag": MESH_DNS_TAG,
            "endpoint": MESH_ENDPOINT_TAG
        }));
    }
    if let Some(rules) = dns.get_mut("rules").and_then(Value::as_array_mut) {
        rules.insert(
            0,
            json!({
                "domain_suffix": [".internal"],
                "server": MESH_DNS_TAG
            }),
        );
    }
}

fn inject_mesh_route(route: &mut Value) {
    if let Some(rules) = route.get_mut("rules").and_then(Value::as_array_mut) {
        let mut insert_idx = 0;
        for (idx, rule) in rules.iter().enumerate() {
            let action = rule.get("action").and_then(Value::as_str).unwrap_or("");
            if matches!(action, "sniff" | "hijack-dns") {
                insert_idx = idx + 1;
            } else {
                break;
            }
        }
        rules.insert(
            insert_idx,
            json!({
                "preferred_by": [MESH_ENDPOINT_TAG],
                "outbound": MESH_ENDPOINT_TAG
            }),
        );
    }
}

fn build_inbounds(cfg: &AppConfig) -> Vec<Value> {
    let mut inbounds = Vec::with_capacity(2);
    // Keep set_system_proxy=false; tsubasax-helper manages Windows WinINet proxy atomically.
    let mixed_listen = if cfg.settings.allow_lan {
        "0.0.0.0"
    } else {
        "127.0.0.1"
    };
    let mut mixed = Map::new();
    mixed.insert("type".to_string(), json!("mixed"));
    mixed.insert("tag".to_string(), json!("mixed-in"));
    mixed.insert("listen".to_string(), json!(mixed_listen));
    mixed.insert("listen_port".to_string(), json!(cfg.settings.mixed_port));
    mixed.insert("set_system_proxy".to_string(), json!(false));
    if cfg.settings.allow_lan {
        let users: Vec<Value> = cfg
            .settings
            .lan_devices
            .iter()
            .filter(|d| d.enabled && !d.name.trim().is_empty() && !d.key.trim().is_empty())
            .map(|d| {
                json!({
                    "username": d.name.trim(),
                    "password": d.key.trim()
                })
            })
            .collect();
        if !users.is_empty() {
            mixed.insert("users".to_string(), json!(users));
        }
    }
    inbounds.push(Value::Object(mixed));

    if cfg.settings.inbound_mode == UiInboundMode::Tun {
        let mut addrs = vec![cfg.settings.tun.ipv4_address.clone()];
        if cfg.settings.dns.enable_ipv6 && !cfg.settings.tun.ipv6_address.trim().is_empty() {
            addrs.push(cfg.settings.tun.ipv6_address.clone());
        }
        let mut tun = Map::new();
        tun.insert("type".to_string(), json!("tun"));
        tun.insert("tag".to_string(), json!("tun-in"));
        tun.insert("address".to_string(), json!(addrs));
        tun.insert("dns_mode".to_string(), json!("hijack"));
        tun.insert("auto_route".to_string(), json!(cfg.settings.tun.auto_route));
        tun.insert("stack".to_string(), json!(cfg.settings.tun.stack));
        if cfg.settings.tun.strict_route {
            tun.insert("strict_route".to_string(), json!(true));
        }
        if !cfg.settings.tun.interface_name.trim().is_empty() {
            tun.insert(
                "interface_name".to_string(),
                json!(cfg.settings.tun.interface_name.trim()),
            );
        }
        if cfg.settings.tun.mtu > 0 {
            tun.insert("mtu".to_string(), json!(cfg.settings.tun.mtu));
        }
        inbounds.push(Value::Object(tun));
    }

    inbounds
}

#[allow(clippy::too_many_lines)]
fn build_outbounds(cfg: &AppConfig) -> Result<(Vec<Value>, BTreeSet<String>), ProfileGenError> {
    let mut outbounds = Vec::new();
    let mut declared = BTreeSet::new();
    let mut node_tags = Vec::new();

    let test_url = if cfg.settings.url_test_url.trim().is_empty() {
        crate::model::DEFAULT_URL_TEST
    } else {
        cfg.settings.url_test_url.trim()
    };

    for node in cfg.active_nodes() {
        let tag = node.name.trim();
        if tag.is_empty() || is_reserved_tag(tag) {
            return Err(ProfileGenError::InvalidNodeTag(node.name.clone()));
        }
        if !declared.insert(tag.to_string()) {
            return Err(ProfileGenError::InvalidNodeTag(format!("重复节点: {tag}")));
        }
        node_tags.push(tag.to_string());
        let (expanded, extra_tags) =
            expand_node_outbounds(node, tag, test_url, &cfg.settings.protocol_defaults, true)?;
        for extra in extra_tags {
            if !declared.insert(extra.clone()) {
                return Err(ProfileGenError::InvalidNodeTag(format!(
                    "节点展开标签冲突: {extra}"
                )));
            }
        }
        outbounds.extend(expanded);
    }

    if cfg.mesh.enabled {
        for exit in cfg.mesh.exits.iter().filter(|e| e.enabled) {
            let tag = exit.tag.trim();
            let exit_node = exit.exit_node.trim();
            if tag.is_empty() || is_reserved_tag(tag) || exit_node.is_empty() {
                return Err(ProfileGenError::InvalidNodeTag(format!(
                    "无效 Mesh 出口配置: {tag}"
                )));
            }
            if !declared.insert(tag.to_string()) {
                return Err(ProfileGenError::InvalidNodeTag(format!(
                    "重复 Mesh 出口标签: {tag}"
                )));
            }
            let mut obj = Map::new();
            obj.insert("type".to_string(), json!(MESH_EXIT_OUTBOUND_TYPE));
            obj.insert("tag".to_string(), json!(tag));
            obj.insert("endpoint".to_string(), json!(MESH_ENDPOINT_TAG));
            obj.insert("exit_node".to_string(), json!(exit_node));
            if !exit.via_node.trim().is_empty() {
                obj.insert("via_node".to_string(), json!(exit.via_node.trim()));
            }
            outbounds.push(Value::Object(obj));
            node_tags.push(tag.to_string());
        }
    }

    outbounds.push(json!({"type": "direct", "tag": OUTBOUND_DIRECT}));
    outbounds.push(json!({"type": "block", "tag": OUTBOUND_BLOCK}));
    declared.insert(OUTBOUND_DIRECT.to_string());
    declared.insert(OUTBOUND_BLOCK.to_string());

    if node_tags.is_empty() {
        outbounds.push(json!({
            "type": "selector",
            "tag": GROUP_DEFAULT,
            "outbounds": [OUTBOUND_DIRECT],
            "default": OUTBOUND_DIRECT
        }));
        outbounds.push(json!({
            "type": "selector",
            "tag": GROUP_AI,
            "outbounds": [GROUP_DEFAULT, OUTBOUND_DIRECT],
            "default": GROUP_DEFAULT
        }));
        outbounds.push(json!({
            "type": "selector",
            "tag": GROUP_DIRECT_CN,
            "outbounds": [OUTBOUND_DIRECT, GROUP_DEFAULT],
            "default": OUTBOUND_DIRECT
        }));
    } else {
        outbounds.push(json!({
            "type": "urltest",
            "tag": GROUP_AUTO,
            "outbounds": node_tags,
            "url": test_url,
            "interval": "3m",
            "tolerance": 50
        }));
        outbounds.push(json!({
            "type": "fallback",
            "tag": GROUP_FALLBACK,
            "outbounds": node_tags,
            "url": test_url,
            "interval": "3m"
        }));
        declared.insert(GROUP_AUTO.to_string());
        declared.insert(GROUP_FALLBACK.to_string());

        let mut default_members = Vec::with_capacity(node_tags.len() + 3);
        default_members.push(GROUP_AUTO.to_string());
        default_members.push(GROUP_FALLBACK.to_string());
        default_members.extend(node_tags.iter().cloned());
        default_members.push(OUTBOUND_DIRECT.to_string());

        let default_selected = cfg
            .selected_members
            .get(GROUP_DEFAULT)
            .filter(|m| default_members.contains(m))
            .map_or(GROUP_AUTO, String::as_str);

        let mut ai_members = Vec::with_capacity(node_tags.len() + 3);
        ai_members.push(GROUP_DEFAULT.to_string());
        ai_members.push(GROUP_AUTO.to_string());
        ai_members.push(GROUP_FALLBACK.to_string());
        ai_members.extend(node_tags.iter().cloned());

        let ai_selected = cfg
            .selected_members
            .get(GROUP_AI)
            .filter(|m| ai_members.contains(m))
            .map_or(GROUP_DEFAULT, String::as_str);

        let cn_members = vec![OUTBOUND_DIRECT.to_string(), GROUP_DEFAULT.to_string()];
        let cn_selected = cfg
            .selected_members
            .get(GROUP_DIRECT_CN)
            .filter(|m| cn_members.contains(m))
            .map_or(OUTBOUND_DIRECT, String::as_str);

        outbounds.push(json!({
            "type": "selector",
            "tag": GROUP_DEFAULT,
            "outbounds": default_members,
            "default": default_selected
        }));
        outbounds.push(json!({
            "type": "selector",
            "tag": GROUP_AI,
            "outbounds": ai_members,
            "default": ai_selected
        }));
        outbounds.push(json!({
            "type": "selector",
            "tag": GROUP_DIRECT_CN,
            "outbounds": cn_members,
            "default": cn_selected
        }));
    }

    declared.insert(GROUP_DEFAULT.to_string());
    declared.insert(GROUP_AI.to_string());
    declared.insert(GROUP_DIRECT_CN.to_string());

    for group in &cfg.custom_groups {
        let tag = group.tag.trim();
        if tag.is_empty() || declared.contains(tag) {
            return Err(ProfileGenError::InvalidCustomGroup(group.tag.clone()));
        }
        let valid_members: Vec<String> = group
            .outbounds
            .iter()
            .filter(|m| m.as_str() != tag && declared.contains(m.as_str()))
            .cloned()
            .collect();
        if valid_members.is_empty() {
            return Err(ProfileGenError::InvalidCustomGroup(format!(
                "策略组 {tag} 无有效成员"
            )));
        }
        declared.insert(tag.to_string());
        let mut obj = Map::new();
        obj.insert("type".to_string(), json!(group.group_type.as_core_type()));
        obj.insert("tag".to_string(), json!(tag));
        obj.insert("outbounds".to_string(), json!(valid_members));
        if group.interrupt_exist_connections {
            obj.insert("interrupt_exist_connections".to_string(), json!(true));
        }
        match group.group_type {
            crate::model::CustomGroupType::Selector => {
                if let Some(def) = group
                    .default_member
                    .as_deref()
                    .filter(|m| valid_members.iter().any(|v| v == m))
                {
                    obj.insert("default".to_string(), json!(def));
                }
            }
            crate::model::CustomGroupType::Urltest => {
                obj.insert(
                    "url".to_string(),
                    json!(group.url.as_deref().unwrap_or(test_url)),
                );
                if let Some(interval) = group.interval.as_deref() {
                    obj.insert("interval".to_string(), json!(interval));
                }
                if let Some(tol) = group.tolerance_ms {
                    obj.insert("tolerance".to_string(), json!(tol));
                }
            }
            crate::model::CustomGroupType::Fallback => {
                obj.insert(
                    "url".to_string(),
                    json!(group.url.as_deref().unwrap_or(test_url)),
                );
                if let Some(interval) = group.interval.as_deref() {
                    obj.insert("interval".to_string(), json!(interval));
                }
            }
            crate::model::CustomGroupType::Loadbalance => {
                obj.insert(
                    "url".to_string(),
                    json!(group.url.as_deref().unwrap_or(test_url)),
                );
                if let Some(interval) = group.interval.as_deref() {
                    obj.insert("interval".to_string(), json!(interval));
                }
                if let Some(strategy) = group.strategy.as_deref() {
                    obj.insert("strategy".to_string(), json!(strategy));
                }
            }
        }
        outbounds.push(Value::Object(obj));
    }

    Ok((outbounds, declared))
}

fn expand_node_outbounds(
    node: &TsubasaNode,
    tag: &str,
    test_url: &str,
    global_proto: &crate::model::ProtocolTuning,
    expand_auto_fallback: bool,
) -> Result<(Vec<Value>, Vec<String>), ProfileGenError> {
    let transport = node.transport.trim().to_ascii_lowercase();
    let password = node.password.trim();
    let has_via = !node.via.trim().is_empty();

    if transport == TRANSPORT_TCP {
        if has_via {
            return Err(ProfileGenError::InvalidNodeServer(
                "中继链 via 不支持 tcp/anytls 传输".to_string(),
            ));
        }
        if password.is_empty() {
            return Err(ProfileGenError::MissingAnyTlsPassword(tag.to_string()));
        }
        return Ok((
            vec![build_anytls_outbound(node, tag, password)?],
            Vec::new(),
        ));
    }

    if expand_auto_fallback && transport == TRANSPORT_AUTO && !password.is_empty() && !has_via {
        let primary_tag = format!("{tag}::tsubasa");
        let fallback_tag = format!("{tag}::anytls");
        let primary = build_tsubasa_outbound(node, &primary_tag, Some("udp"), true, global_proto);
        let anytls = build_anytls_outbound(node, &fallback_tag, password)?;
        let fallback_timeout = if !node.protocol.fallback_timeout.trim().is_empty() {
            node.protocol.fallback_timeout.trim()
        } else if !global_proto.fallback_timeout.trim().is_empty() {
            global_proto.fallback_timeout.trim()
        } else {
            "8s"
        };
        let fb_group = json!({
            "type": "fallback",
            "tag": tag,
            "outbounds": [&primary_tag, &fallback_tag],
            "url": test_url,
            "interval": "3m",
            "fallback_timeout": fallback_timeout
        });
        return Ok((
            vec![primary, anytls, fb_group],
            vec![primary_tag, fallback_tag],
        ));
    }

    let transport_override = (transport == TRANSPORT_AUTO).then_some("udp");
    let strip_tls = transport == TRANSPORT_AUTO;
    Ok((
        vec![build_tsubasa_outbound(
            node,
            tag,
            transport_override,
            strip_tls,
            global_proto,
        )],
        Vec::new(),
    ))
}

fn build_tsubasa_outbound(
    node: &TsubasaNode,
    tag: &str,
    transport_override: Option<&str>,
    strip_tls_fallback: bool,
    global_proto: &crate::model::ProtocolTuning,
) -> Value {
    let mut obj = Map::new();
    obj.insert("type".to_string(), json!("tsubasa"));
    obj.insert("tag".to_string(), json!(tag));
    obj.insert("server".to_string(), json!(node.server));
    obj.insert("password".to_string(), json!(node.password));
    let effective_transport = transport_override.unwrap_or(node.transport.as_str());
    if !effective_transport.is_empty() {
        obj.insert("transport".to_string(), json!(effective_transport));
    }
    obj.insert("obfs".to_string(), json!(node.obfs));
    if !node.obfs_prefix.is_empty() {
        obj.insert("obfs_prefix".to_string(), json!(node.obfs_prefix));
    }
    if !node.sni.is_empty() {
        obj.insert("sni".to_string(), json!(node.sni));
    }
    if !strip_tls_fallback && !node.pin.is_empty() {
        obj.insert("tls_pin".to_string(), json!(node.pin));
    }
    if !node.look.is_empty() {
        obj.insert("look".to_string(), json!(node.look));
        if !node.hello.is_empty() {
            obj.insert("hello".to_string(), json!(node.hello));
        }
    }
    if !node.ip.is_empty()
        && let Ok(canonical_ip) = normalize_node_ip(&node.ip)
        && !canonical_ip.is_empty()
    {
        obj.insert("ip".to_string(), json!(canonical_ip));
    }
    if !node.via.is_empty() {
        obj.insert("via_password".to_string(), json!(node.via));
    }
    if !node.also.is_empty() {
        obj.insert("also".to_string(), json!(node.also));
    }
    apply_protocol_tuning(&mut obj, global_proto, &node.protocol);
    Value::Object(obj)
}

fn apply_protocol_tuning(
    obj: &mut Map<String, Value>,
    global: &crate::model::ProtocolTuning,
    node: &crate::model::ProtocolTuning,
) {
    if let Some(v) = node.paths.or(global.paths).filter(|v| *v > 0) {
        obj.insert("paths".to_string(), json!(v));
    }
    let hop = if node.hop.trim().is_empty() {
        global.hop.trim()
    } else {
        node.hop.trim()
    };
    if !hop.is_empty() {
        obj.insert("hop".to_string(), json!(hop));
    }
    if let Some(v) = node.fec.or(global.fec) {
        obj.insert("fec".to_string(), json!(v));
    }
    if let Some(v) = node
        .fec_min_redundancy
        .or(global.fec_min_redundancy)
        .filter(|v| *v > 0)
    {
        obj.insert("fec_min_redundancy".to_string(), json!(v));
    }
    if let Some(v) = node
        .fec_residual_target
        .or(global.fec_residual_target)
        .filter(|v| v.is_finite() && *v > 0.0)
    {
        obj.insert("fec_residual_target".to_string(), json!(v));
    }
    if let Some(v) = node.harq.or(global.harq) {
        obj.insert("harq".to_string(), json!(v));
    }
    if let Some(v) = node.no_tail_repair.or(global.no_tail_repair) {
        obj.insert("no_tail_repair".to_string(), json!(v));
    }
    let autotune = if node.autotune.trim().is_empty() {
        global.autotune.trim()
    } else {
        node.autotune.trim()
    };
    if !autotune.is_empty() {
        obj.insert("autotune".to_string(), json!(autotune));
    }
    if let Some(v) = node.udp_over_stream.or(global.udp_over_stream) {
        obj.insert("udp_over_stream".to_string(), json!(v));
    }
    let max_rate = if node.max_rate.trim().is_empty() {
        global.max_rate.trim()
    } else {
        node.max_rate.trim()
    };
    if !max_rate.is_empty() {
        obj.insert("max_rate".to_string(), json!(max_rate));
    }
    if let Some(v) = node.conn_window.or(global.conn_window).filter(|v| *v > 0) {
        obj.insert("conn_window".to_string(), json!(v));
    }
    if let Some(v) = node.mtu.or(global.mtu).filter(|v| *v > 0) {
        obj.insert("mtu".to_string(), json!(v));
    }
    if let Some(v) = node.http3_downgrade.or(global.http3_downgrade) {
        obj.insert("http3_downgrade".to_string(), json!(v));
    }
    if let Some(v) = node.rests.or(global.rests) {
        obj.insert("rests".to_string(), json!(v));
    }
}

fn build_anytls_outbound(
    node: &TsubasaNode,
    tag: &str,
    password: &str,
) -> Result<Value, ProfileGenError> {
    let (host, port) = split_host_port(&node.server)?;
    let explicit_sni = node.sni.trim();
    let sni = if !explicit_sni.is_empty() {
        explicit_sni.to_string()
    } else if host.parse::<IpAddr>().is_err() {
        host.clone()
    } else {
        String::new()
    };

    let mut tls = Map::new();
    tls.insert("enabled".to_string(), json!(true));
    if !sni.is_empty() {
        tls.insert("server_name".to_string(), json!(sni));
    }
    let raw_pin = node.pin.trim();
    if !raw_pin.is_empty() {
        let normalized = normalize_tls_pin(raw_pin)
            .map_err(|err| ProfileGenError::InvalidNodeServer(err.to_string()))?;
        let raw_bytes = hex::decode(&normalized)
            .map_err(|err| ProfileGenError::InvalidNodeServer(err.to_string()))?;
        let pin_b64 = BASE64_STANDARD.encode(raw_bytes);
        tls.insert(
            "certificate_public_key_sha256".to_string(),
            json!([pin_b64]),
        );
    } else if sni.is_empty() {
        tls.insert("server_name".to_string(), json!("node.tsubasax.local"));
    }

    Ok(json!({
        "type": "anytls",
        "tag": tag,
        "server": host,
        "server_port": port,
        "password": password,
        "idle_session_check_interval": "30s",
        "idle_session_timeout": "30s",
        "min_idle_session": 1,
        "tls": Value::Object(tls)
    }))
}

fn split_host_port(raw: &str) -> Result<(String, u16), ProfileGenError> {
    let trimmed = raw.trim();
    let (host, port_str) = if let Some(rest) = trimmed.strip_prefix('[') {
        let Some((ipv6, after)) = rest.split_once(']') else {
            return Err(ProfileGenError::InvalidNodeServer(raw.to_string()));
        };
        let Some(port_part) = after.strip_prefix(':') else {
            return Err(ProfileGenError::InvalidNodeServer(raw.to_string()));
        };
        (ipv6.trim(), port_part)
    } else {
        let Some((h, p)) = trimmed.rsplit_once(':') else {
            return Err(ProfileGenError::InvalidNodeServer(raw.to_string()));
        };
        if h.contains(':') {
            return Err(ProfileGenError::InvalidNodeServer(raw.to_string()));
        }
        (h.trim(), p)
    };
    if host.is_empty() {
        return Err(ProfileGenError::InvalidNodeServer(raw.to_string()));
    }
    let port: u16 = port_str
        .parse()
        .map_err(|_| ProfileGenError::InvalidNodeServer(raw.to_string()))?;
    if port == 0 {
        return Err(ProfileGenError::InvalidNodeServer(raw.to_string()));
    }
    Ok((host.to_string(), port))
}

fn build_local_rulesets(
    cfg: &AppConfig,
    ruleset_dir: Option<&str>,
) -> (Vec<Value>, BTreeSet<String>) {
    let mut sets = Vec::new();
    let mut tags = BTreeSet::new();
    let Some(dir) = ruleset_dir.filter(|s| !s.trim().is_empty()) else {
        return (sets, tags);
    };
    let base = Path::new(dir);
    for (tag, file) in [
        (RULESET_GEOSITE_CN, "geosite-cn.srs"),
        (RULESET_GEOIP_CN, "geoip-cn.srs"),
        (RULESET_GEOSITE_AI, "geosite-ai.srs"),
    ] {
        let candidate = base.join(file);
        if candidate.is_file() {
            sets.push(json!({
                "type": "local",
                "tag": tag,
                "format": "binary",
                "path": candidate.to_string_lossy()
            }));
            tags.insert(tag.to_string());
        }
    }
    for custom in cfg.custom_rule_sets.iter().filter(|r| r.enabled) {
        let tag = custom.tag.trim();
        if tag.is_empty() || tags.contains(tag) {
            continue;
        }
        let srs = base.join(format!("{tag}.srs"));
        let json_src = base.join(format!("{tag}.json"));
        if srs.is_file() {
            sets.push(json!({
                "type": "local",
                "tag": tag,
                "format": "binary",
                "path": srs.to_string_lossy()
            }));
            tags.insert(tag.to_string());
        } else if json_src.is_file() {
            sets.push(json!({
                "type": "local",
                "tag": tag,
                "format": "source",
                "path": json_src.to_string_lossy()
            }));
            tags.insert(tag.to_string());
        }
    }
    (sets, tags)
}

#[allow(clippy::too_many_lines)]
fn build_dns(
    cfg: &AppConfig,
    rule_set_tags: &BTreeSet<String>,
) -> Result<(Value, &'static str), ProfileGenError> {
    let dns = &cfg.settings.dns;
    let mut servers = Vec::with_capacity(5);

    let bootstrap = dns.bootstrap_server.trim();
    if bootstrap.is_empty() {
        servers.push(json!({
            "type": "local",
            "tag": DNS_SERVER_BOOTSTRAP
        }));
    } else {
        if bootstrap.parse::<IpAddr>().is_err() {
            return Err(ProfileGenError::InvalidDns(format!(
                "Bootstrap DNS 必须为 IP 地址: {bootstrap}"
            )));
        }
        servers.push(json!({
            "type": "udp",
            "tag": DNS_SERVER_BOOTSTRAP,
            "server": bootstrap
        }));
    }

    servers.push(build_direct_dns_server(dns));
    let local_dns_tag = if bootstrap.is_empty() {
        DNS_SERVER_BOOTSTRAP
    } else if matches!(dns.direct_protocol, DirectDnsProtocol::Local) {
        DNS_SERVER_DIRECT
    } else {
        // Ensure LAN/mDNS domains still resolve via OS/local DNS when bootstrap is an explicit IP.
        servers.push(json!({
            "type": "local",
            "tag": DNS_SERVER_LOCAL
        }));
        DNS_SERVER_LOCAL
    };
    servers.push(build_remote_dns_server(dns));

    let fakeip_enabled = !dns.disable_fakeip;
    if fakeip_enabled {
        let mut fakeip = Map::new();
        fakeip.insert("type".to_string(), json!("fakeip"));
        fakeip.insert("tag".to_string(), json!(DNS_SERVER_FAKEIP));
        fakeip.insert("inet4_range".to_string(), json!(dns.fakeip_v4_range));
        if dns.enable_ipv6 {
            fakeip.insert("inet6_range".to_string(), json!(dns.fakeip_v6_range));
        }
        servers.push(Value::Object(fakeip));
    }

    let query_types = if dns.enable_ipv6 {
        json!(["A", "AAAA"])
    } else {
        json!(["A"])
    };

    let mut rules = Vec::with_capacity(9 + cfg.user_rules.len());
    if local_dns_tag != DNS_SERVER_DIRECT {
        rules.push(json!({
            "clash_mode": "Direct",
            "domain_suffix": LOCAL_DOMAIN_SUFFIXES,
            "server": local_dns_tag
        }));
    }
    rules.push(json!({
        "clash_mode": "Direct",
        "server": DNS_SERVER_DIRECT
    }));
    // Keep localhost and LAN/mDNS domains local even in Global mode.
    rules.push(json!({
        "clash_mode": "Global",
        "domain_suffix": LOCAL_DOMAIN_SUFFIXES,
        "server": local_dns_tag
    }));

    if fakeip_enabled {
        rules.push(json!({
            "clash_mode": "Global",
            "query_type": query_types,
            "server": DNS_SERVER_FAKEIP,
            "rewrite_ttl": DEFAULT_FAKEIP_TTL
        }));
        rules.push(json!({
            "clash_mode": "Global",
            "server": DNS_SERVER_REMOTE
        }));
    } else {
        rules.push(json!({
            "clash_mode": "Global",
            "server": DNS_SERVER_REMOTE
        }));
    }

    for rule in cfg.user_rules.iter().filter(|r| r.enabled) {
        if !is_domain_rule(rule.kind) || rule.pattern.trim().is_empty() {
            continue;
        }
        let mut matcher = Map::new();
        insert_rule_matcher(&mut matcher, rule);
        if rule.reject {
            matcher.insert("action".to_string(), json!("reject"));
            rules.push(Value::Object(matcher));
        } else if rule.outbound == OUTBOUND_DIRECT || rule.outbound == GROUP_DIRECT_CN {
            matcher.insert("server".to_string(), json!(DNS_SERVER_DIRECT));
            rules.push(Value::Object(matcher));
        } else if fakeip_enabled {
            let mut fake_entry = matcher.clone();
            fake_entry.insert("query_type".to_string(), query_types.clone());
            fake_entry.insert("server".to_string(), json!(DNS_SERVER_FAKEIP));
            fake_entry.insert("rewrite_ttl".to_string(), json!(DEFAULT_FAKEIP_TTL));
            matcher.insert("server".to_string(), json!(DNS_SERVER_REMOTE));
            rules.push(Value::Object(fake_entry));
            rules.push(Value::Object(matcher));
        } else {
            matcher.insert("server".to_string(), json!(DNS_SERVER_REMOTE));
            rules.push(Value::Object(matcher));
        }
    }

    // Resolve LAN/mDNS domains via OS/local DNS so they avoid FakeIP and public resolvers.
    rules.push(json!({
        "domain_suffix": LOCAL_DOMAIN_SUFFIXES,
        "server": local_dns_tag
    }));

    if rule_set_tags.contains(RULESET_GEOSITE_CN) {
        rules.push(json!({
            "rule_set": [RULESET_GEOSITE_CN],
            "server": DNS_SERVER_DIRECT
        }));
    }
    if fakeip_enabled {
        rules.push(json!({
            "query_type": query_types,
            "server": DNS_SERVER_FAKEIP,
            "rewrite_ttl": DEFAULT_FAKEIP_TTL
        }));
    }

    let strategy = if dns.enable_ipv6 {
        "prefer_ipv4"
    } else {
        "ipv4_only"
    };

    Ok((
        json!({
            "servers": servers,
            "rules": rules,
            "final": DNS_SERVER_REMOTE,
            "strategy": strategy,
            "reverse_mapping": true
        }),
        local_dns_tag,
    ))
}

fn build_direct_dns_server(dns: &crate::model::DnsSettings) -> Value {
    let host = if dns.direct_server.trim().is_empty() {
        "223.5.5.5"
    } else {
        dns.direct_server.trim()
    };
    let mut obj = Map::new();
    obj.insert("tag".to_string(), json!(DNS_SERVER_DIRECT));
    match dns.direct_protocol {
        DirectDnsProtocol::Local => {
            obj.insert("type".to_string(), json!("local"));
        }
        DirectDnsProtocol::Udp => {
            obj.insert("type".to_string(), json!("udp"));
            obj.insert("server".to_string(), json!(host));
            attach_domain_resolver_if_needed(&mut obj, host);
        }
        DirectDnsProtocol::Dot => {
            obj.insert("type".to_string(), json!("tls"));
            obj.insert("server".to_string(), json!(host));
            attach_domain_resolver_if_needed(&mut obj, host);
        }
        DirectDnsProtocol::Doh => {
            obj.insert("type".to_string(), json!("https"));
            obj.insert("server".to_string(), json!(host));
            obj.insert("path".to_string(), json!("/dns-query"));
            attach_domain_resolver_if_needed(&mut obj, host);
        }
    }
    Value::Object(obj)
}

fn build_remote_dns_server(dns: &crate::model::DnsSettings) -> Value {
    let default_host = match dns.remote_protocol {
        RemoteDnsProtocol::Doq => "dns.adguard-dns.com",
        RemoteDnsProtocol::Doh | RemoteDnsProtocol::Dot => "1.1.1.1",
    };
    let host = if dns.remote_server.trim().is_empty() {
        default_host
    } else {
        dns.remote_server.trim()
    };
    let mut obj = Map::new();
    obj.insert("tag".to_string(), json!(DNS_SERVER_REMOTE));
    obj.insert("server".to_string(), json!(host));
    obj.insert("detour".to_string(), json!(GROUP_DEFAULT));
    match dns.remote_protocol {
        RemoteDnsProtocol::Doh => {
            obj.insert("type".to_string(), json!("https"));
            obj.insert("path".to_string(), json!("/dns-query"));
        }
        RemoteDnsProtocol::Dot => {
            obj.insert("type".to_string(), json!("tls"));
        }
        RemoteDnsProtocol::Doq => {
            obj.insert("type".to_string(), json!("quic"));
        }
    }
    attach_domain_resolver_if_needed(&mut obj, host);
    Value::Object(obj)
}

fn attach_domain_resolver_if_needed(obj: &mut Map<String, Value>, host: &str) {
    if host.parse::<IpAddr>().is_err() {
        obj.insert("domain_resolver".to_string(), json!(DNS_SERVER_BOOTSTRAP));
    }
}

fn build_base_route_rules(local_dns_tag: &'static str) -> Vec<Value> {
    // Resolve local/LAN domain targets (e.g. mixed-in) via local_dns_tag so explicit bootstrap
    // IPs do not hijack LAN resolution when routing directly.
    vec![
        json!({
            "action": "sniff",
            "sniffer": ["tls", "http", "quic", "dns"]
        }),
        json!({
            "protocol": "dns",
            "action": "hijack-dns"
        }),
        json!({
            "clash_mode": "Direct",
            "domain_suffix": LOCAL_DOMAIN_SUFFIXES,
            "action": "resolve",
            "server": local_dns_tag
        }),
        json!({
            "clash_mode": "Direct",
            "outbound": OUTBOUND_DIRECT
        }),
        json!({
            "clash_mode": "Global",
            "ip_is_private": true,
            "outbound": OUTBOUND_DIRECT
        }),
        json!({
            "clash_mode": "Global",
            "domain_suffix": LOCAL_DOMAIN_SUFFIXES,
            "action": "resolve",
            "server": local_dns_tag
        }),
        json!({
            "clash_mode": "Global",
            "domain_suffix": LOCAL_DOMAIN_SUFFIXES,
            "outbound": OUTBOUND_DIRECT
        }),
        json!({
            "clash_mode": "Global",
            "outbound": GROUP_DEFAULT
        }),
    ]
}

#[allow(clippy::too_many_lines)]
fn build_route(
    cfg: &AppConfig,
    declared_outbounds: &BTreeSet<String>,
    rule_sets: &[Value],
    rule_set_tags: &BTreeSet<String>,
    local_dns_tag: &'static str,
) -> Result<Value, ProfileGenError> {
    let mut rules = Vec::new();
    let has_enabled_lan_devices = cfg.settings.allow_lan
        && cfg
            .settings
            .lan_devices
            .iter()
            .any(|d| d.enabled && !d.name.trim().is_empty() && !d.key.trim().is_empty());
    if has_enabled_lan_devices
        && cfg
            .settings
            .lan_no_key_cidrs
            .iter()
            .any(|c| !c.trim().is_empty())
    {
        return Err(ProfileGenError::InvalidLanConfig(
            "启用局域网设备密钥后不能同时配置免密网段 lan_no_key_cidrs（单 mixed-in 端口无法对部分来源豁免鉴权）"
                .to_string(),
        ));
    }
    if has_enabled_lan_devices {
        let mut allowed_cidrs = vec![
            "127.0.0.0/8".to_string(),
            "::1/128".to_string(),
            "10.0.0.0/8".to_string(),
            "172.16.0.0/12".to_string(),
            "192.168.0.0/16".to_string(),
            "100.64.0.0/10".to_string(),
            "169.254.0.0/16".to_string(),
            "fc00::/7".to_string(),
            "fe80::/10".to_string(),
        ];
        for cidr in &cfg.settings.lan_allow_cidrs {
            let trimmed = cidr.trim();
            if !trimmed.is_empty() && !allowed_cidrs.iter().any(|c| c == trimmed) {
                allowed_cidrs.push(trimmed.to_string());
            }
        }
        rules.push(json!({
            "type": "logical",
            "mode": "and",
            "rules": [
                { "inbound": ["mixed-in"] },
                { "source_ip_cidr": allowed_cidrs, "invert": true }
            ],
            "action": "reject"
        }));
    }
    rules.extend(build_base_route_rules(local_dns_tag));

    // User rules precede ip_is_private and community .srs rule-sets.
    for rule in cfg.user_rules.iter().filter(|r| r.enabled) {
        if rule.pattern.trim().is_empty() {
            return Err(ProfileGenError::InvalidUserRule(
                "规则匹配值不能为空".to_string(),
            ));
        }
        let mut entry = Map::new();
        insert_rule_matcher(&mut entry, rule);
        if rule.reject {
            entry.insert("action".to_string(), json!("reject"));
        } else {
            let target = rule.outbound.trim();
            if target.is_empty() || !declared_outbounds.contains(target) {
                return Err(ProfileGenError::InvalidUserRule(format!(
                    "未知出站策略: {target}"
                )));
            }
            entry.insert("outbound".to_string(), json!(target));
        }
        rules.push(Value::Object(entry));
    }

    rules.push(json!({
        "ip_is_private": true,
        "outbound": OUTBOUND_DIRECT
    }));
    rules.push(json!({
        "domain_suffix": LOCAL_DOMAIN_SUFFIXES,
        "action": "resolve",
        "server": local_dns_tag
    }));
    rules.push(json!({
        "domain_suffix": LOCAL_DOMAIN_SUFFIXES,
        "outbound": OUTBOUND_DIRECT
    }));

    for custom in cfg.custom_rule_sets.iter().filter(|r| r.enabled) {
        let tag = custom.tag.trim();
        if !rule_set_tags.contains(tag) {
            continue;
        }
        if custom.reject {
            rules.push(json!({
                "rule_set": [tag],
                "action": "reject"
            }));
        } else {
            let target = custom.outbound.trim();
            if !target.is_empty() && declared_outbounds.contains(target) {
                rules.push(json!({
                    "rule_set": [tag],
                    "outbound": target
                }));
            }
        }
    }

    if rule_set_tags.contains(RULESET_GEOSITE_AI) {
        rules.push(json!({
            "rule_set": [RULESET_GEOSITE_AI],
            "outbound": GROUP_AI
        }));
    }

    let mut cn_sets = Vec::with_capacity(2);
    if rule_set_tags.contains(RULESET_GEOSITE_CN) {
        cn_sets.push(RULESET_GEOSITE_CN);
    }
    if rule_set_tags.contains(RULESET_GEOIP_CN) {
        cn_sets.push(RULESET_GEOIP_CN);
    }
    if !cn_sets.is_empty() {
        rules.push(json!({
            "rule_set": cn_sets,
            "outbound": GROUP_DIRECT_CN
        }));
    }

    let mut route = Map::new();
    route.insert("rules".to_string(), json!(rules));
    route.insert("final".to_string(), json!(GROUP_DEFAULT));
    route.insert(
        "default_domain_resolver".to_string(),
        json!(DNS_SERVER_BOOTSTRAP),
    );
    route.insert("find_process".to_string(), json!(true));
    route.insert("auto_detect_interface".to_string(), json!(true));
    if !rule_sets.is_empty() {
        route.insert("rule_set".to_string(), json!(rule_sets));
    }
    Ok(Value::Object(route))
}

fn build_experimental(cfg: &AppConfig, cache_file_path: Option<&str>) -> Value {
    let mut cache_file = Map::new();
    cache_file.insert("enabled".to_string(), json!(true));
    cache_file.insert(
        "store_fakeip".to_string(),
        json!(!cfg.settings.dns.disable_fakeip),
    );
    if let Some(path) = cache_file_path.filter(|s| !s.trim().is_empty()) {
        cache_file.insert("path".to_string(), json!(path));
    }

    json!({
        "cache_file": Value::Object(cache_file),
        "clash_api": {
            "default_mode": cfg.settings.outbound_mode.as_clash_mode()
        }
    })
}

const fn is_domain_rule(kind: RuleMatcherKind) -> bool {
    matches!(
        kind,
        RuleMatcherKind::Domain
            | RuleMatcherKind::DomainSuffix
            | RuleMatcherKind::DomainKeyword
            | RuleMatcherKind::DomainRegex
    )
}

fn insert_rule_matcher(entry: &mut Map<String, Value>, rule: &UserRule) {
    let value = rule.pattern.trim();
    let key = match rule.kind {
        RuleMatcherKind::Domain => "domain",
        RuleMatcherKind::DomainSuffix => "domain_suffix",
        RuleMatcherKind::DomainKeyword => "domain_keyword",
        RuleMatcherKind::DomainRegex => "domain_regex",
        RuleMatcherKind::IpCidr => "ip_cidr",
        RuleMatcherKind::ProcessName => "process_name",
    };
    entry.insert(key.to_string(), json!([value]));
}
