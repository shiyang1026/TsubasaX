use std::fs::File;
use std::io::Read;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::path::{Path, PathBuf};

use serde_json::{Map, Value, json};
use sha2::{Digest as _, Sha256};
use tsubasax_ipc::{InboundMode, OutboundMode};
use tsubasax_logging::Secret;

use crate::error::HelperError;
use crate::security::DEFAULT_MAX_CONFIG_BYTES;
use crate::snapshot::atomic_write_private_file;

const DEFAULT_TUN_IPV4: &str = "172.19.0.1/30";
const DEFAULT_TUN_IPV6: &str = "fdfe:dcba:9876::1/126";

#[cfg(any(target_os = "macos", test))]
const DEFAULT_MACOS_TUN_EXCLUDE_IPV4: &[&str] = &[
    "10.0.0.0/8",
    "100.64.0.0/10",
    "127.0.0.0/8",
    "169.254.0.0/16",
    "172.16.0.0/12",
    "192.168.0.0/16",
    "224.0.0.0/4",
    "255.255.255.255/32",
];

#[cfg(any(target_os = "macos", test))]
const DEFAULT_MACOS_TUN_EXCLUDE_IPV6: &[&str] = &["fd00::/8", "fe80::/10", "ff00::/8"];

#[derive(Debug, Clone)]
pub struct RenderParams {
    pub base_config_path: PathBuf,
    pub output_path: PathBuf,
    pub max_config_bytes: u64,
    pub inbound_mode: InboundMode,
    pub normalized_tun_name: Option<String>,
    pub outbound_mode: OutboundMode,
    pub resolved_mixed_addr: SocketAddr,
    pub control_api_addr: SocketAddr,
    pub control_api_token: Secret<String>,
}

const CHECK_FINGERPRINT_SECRET_PLACEHOLDER: &str = "__tsubasax_check_fingerprint__";

#[derive(Debug, Clone)]
pub struct RenderedConfig {
    pub rendered_path: PathBuf,
    pub resolved_mixed_addr: SocketAddr,
    pub control_api_addr: SocketAddr,
    pub config_sha256: [u8; 32],
}

#[must_use]
pub const fn outbound_mode_to_clash_str(mode: OutboundMode) -> &'static str {
    match mode {
        OutboundMode::Rule => "Rule",
        OutboundMode::Global => "Global",
        OutboundMode::Direct => "Direct",
    }
}

pub fn render_runtime_config(params: &RenderParams) -> Result<RenderedConfig, HelperError> {
    let limit = if params.max_config_bytes == 0 {
        DEFAULT_MAX_CONFIG_BYTES
    } else {
        params.max_config_bytes
    };
    let raw = read_bounded_file(&params.base_config_path, limit)?;
    let mut doc: Value = serde_json::from_slice(&raw).map_err(|err| {
        HelperError::Config(format!(
            "invalid JSON in base config '{}': {err}",
            params.base_config_path.display()
        ))
    })?;
    let root = doc.as_object_mut().ok_or_else(|| {
        HelperError::Config("base config JSON root must be a JSON object".to_string())
    })?;

    patch_inbounds(root, params);
    patch_clash_api(root, params, CHECK_FINGERPRINT_SECRET_PLACEHOLDER);
    let canonical_for_hash = serde_json::to_vec(&*root).map_err(|err| {
        HelperError::Config(format!(
            "failed to serialize canonical config for fingerprint: {err}"
        ))
    })?;
    let config_sha256: [u8; 32] = Sha256::digest(&canonical_for_hash).into();

    patch_clash_api(root, params, params.control_api_token.expose());

    let encoded = serde_json::to_vec_pretty(&doc)
        .map_err(|err| HelperError::Config(format!("failed to serialize runtime config: {err}")))?;
    atomic_write_private_file(&params.output_path, &encoded).map_err(|err| {
        HelperError::Config(format!(
            "failed to persist rendered runtime config '{}': {err}",
            params.output_path.display()
        ))
    })?;

    Ok(RenderedConfig {
        rendered_path: params.output_path.clone(),
        resolved_mixed_addr: params.resolved_mixed_addr,
        control_api_addr: params.control_api_addr,
        config_sha256,
    })
}

#[must_use]
pub fn extract_preferred_mixed_port(base_config_path: &Path) -> Option<u16> {
    let data = read_bounded_file(base_config_path, DEFAULT_MAX_CONFIG_BYTES).ok()?;
    let doc: Value = serde_json::from_slice(&data).ok()?;
    let inbounds = doc.get("inbounds")?.as_array()?;
    for inbound in inbounds {
        let Some(obj) = inbound.as_object() else {
            continue;
        };
        if obj.get("type").and_then(Value::as_str) != Some("mixed") {
            continue;
        }
        let Some(port) = obj.get("listen_port").and_then(Value::as_u64) else {
            continue;
        };
        if let Ok(port_u16) = u16::try_from(port) {
            if port_u16 > 0 {
                return Some(port_u16);
            }
        }
    }
    None
}

#[must_use]
pub fn extract_preferred_mixed_listen(base_config_path: &Path) -> Option<IpAddr> {
    let data = read_bounded_file(base_config_path, DEFAULT_MAX_CONFIG_BYTES).ok()?;
    let doc: Value = serde_json::from_slice(&data).ok()?;
    let inbounds = doc.get("inbounds")?.as_array()?;
    extract_mixed_listen_from_inbounds(inbounds)
}

fn extract_mixed_listen_from_inbounds(inbounds: &[Value]) -> Option<IpAddr> {
    for inbound in inbounds {
        let Some(obj) = inbound.as_object() else {
            continue;
        };
        if obj.get("type").and_then(Value::as_str) != Some("mixed") {
            continue;
        }
        let Some(listen) = obj.get("listen").and_then(Value::as_str) else {
            continue;
        };
        match listen.trim() {
            "0.0.0.0" => return Some(IpAddr::V4(Ipv4Addr::UNSPECIFIED)),
            "::" => return Some(IpAddr::V6(Ipv6Addr::UNSPECIFIED)),
            _ => {}
        }
    }
    None
}

fn extract_tun_route_exclude_address(inbounds: &[Value]) -> Option<Vec<String>> {
    for inbound in inbounds {
        let Some(obj) = inbound.as_object() else {
            continue;
        };
        if obj.get("type").and_then(Value::as_str) != Some("tun") {
            continue;
        }
        let Some(list) = obj.get("route_exclude_address").and_then(Value::as_array) else {
            continue;
        };
        let prefixes: Vec<String> = list
            .iter()
            .filter_map(Value::as_str)
            .map(str::trim)
            .filter(|entry| !entry.is_empty())
            .map(ToString::to_string)
            .collect();
        return Some(prefixes);
    }
    None
}

#[cfg(any(target_os = "macos", test))]
fn default_macos_tun_exclude_addresses(ipv6: bool, has_mesh: bool) -> Vec<String> {
    let mut list: Vec<String> = DEFAULT_MACOS_TUN_EXCLUDE_IPV4
        .iter()
        .filter(|entry| !(has_mesh && **entry == "10.0.0.0/8"))
        .map(|entry| (*entry).to_string())
        .collect();
    if ipv6 {
        list.extend(
            DEFAULT_MACOS_TUN_EXCLUDE_IPV6
                .iter()
                .map(|entry| (*entry).to_string()),
        );
    }
    list
}

fn has_tsubasa_mesh_endpoint(root: &Map<String, Value>) -> bool {
    root.get("endpoints")
        .and_then(Value::as_array)
        .is_some_and(|endpoints| {
            endpoints.iter().any(|item| {
                item.as_object()
                    .and_then(|obj| obj.get("type"))
                    .and_then(Value::as_str)
                    == Some("tsubasa-mesh")
            })
        })
}

fn read_bounded_file(path: &Path, max_bytes: u64) -> Result<Vec<u8>, HelperError> {
    let file = File::open(path).map_err(|err| {
        HelperError::Config(format!(
            "failed to open base config '{}': {err}",
            path.display()
        ))
    })?;
    let mut raw = Vec::new();
    file.take(max_bytes.saturating_add(1))
        .read_to_end(&mut raw)
        .map_err(|err| {
            HelperError::Config(format!(
                "failed to read base config '{}': {err}",
                path.display()
            ))
        })?;
    if (raw.len() as u64) > max_bytes {
        return Err(HelperError::InvalidInput(format!(
            "base config '{}' exceeds maximum allowed size of {max_bytes} bytes",
            path.display()
        )));
    }
    Ok(raw)
}

fn patch_inbounds(root: &mut Map<String, Value>, params: &RenderParams) {
    let has_mesh = has_tsubasa_mesh_endpoint(root);
    let existing_inbounds = root
        .get("inbounds")
        .and_then(Value::as_array)
        .map(Vec::as_slice);
    let preferred_mixed_listen = existing_inbounds
        .and_then(extract_mixed_listen_from_inbounds)
        .unwrap_or_else(|| params.resolved_mixed_addr.ip());
    let base_tun_excludes = existing_inbounds.and_then(extract_tun_route_exclude_address);

    let mut preserved: Vec<Value> = existing_inbounds
        .map(|items| {
            items
                .iter()
                .filter(|item| {
                    let Some(obj) = item.as_object() else {
                        return true;
                    };
                    let tag = obj.get("tag").and_then(Value::as_str);
                    let kind = obj.get("type").and_then(Value::as_str);
                    !(matches!(tag, Some("mixed-in" | "tun-in"))
                        || matches!(kind, Some("mixed" | "tun")))
                })
                .cloned()
                .collect()
        })
        .unwrap_or_default();

    // Helper always keeps a conflict-free mixed inbound with set_system_proxy=false so helper
    // exclusively owns OS proxy state and can toggle Off <-> SystemProxy without restarting core.
    preserved.push(json!({
        "type": "mixed",
        "tag": "mixed-in",
        "listen": preferred_mixed_listen.to_string(),
        "listen_port": params.resolved_mixed_addr.port(),
        "set_system_proxy": false,
    }));

    if let InboundMode::Tun {
        interface_name,
        mtu,
        strict_route,
        ipv6,
    } = &params.inbound_mode
    {
        let mut addresses = vec![DEFAULT_TUN_IPV4.to_string()];
        if *ipv6 {
            addresses.push(DEFAULT_TUN_IPV6.to_string());
        }
        let mut tun_obj = Map::new();
        tun_obj.insert("type".to_string(), Value::String("tun".to_string()));
        tun_obj.insert("tag".to_string(), Value::String("tun-in".to_string()));
        tun_obj.insert("address".to_string(), json!(addresses));
        tun_obj.insert("mtu".to_string(), json!(mtu));
        tun_obj.insert("auto_route".to_string(), Value::Bool(true));
        tun_obj.insert("strict_route".to_string(), Value::Bool(*strict_route));
        tun_obj.insert("stack".to_string(), Value::String("mixed".to_string()));
        tun_obj.insert("dns_mode".to_string(), Value::String("hijack".to_string()));

        if let Some(excludes) = base_tun_excludes {
            let effective: Vec<String> = if has_mesh {
                excludes
                    .into_iter()
                    .filter(|entry| entry != "10.0.0.0/8")
                    .collect()
            } else {
                excludes
            };
            if !effective.is_empty() {
                tun_obj.insert("route_exclude_address".to_string(), json!(effective));
            }
        } else {
            #[cfg(target_os = "macos")]
            {
                let defaults = default_macos_tun_exclude_addresses(*ipv6, has_mesh);
                tun_obj.insert("route_exclude_address".to_string(), json!(defaults));
            }
        }

        let effective_name = params
            .normalized_tun_name
            .as_deref()
            .unwrap_or(interface_name.as_str());
        if !effective_name.is_empty() {
            tun_obj.insert(
                "interface_name".to_string(),
                Value::String(effective_name.to_string()),
            );
        }
        preserved.push(Value::Object(tun_obj));
    }

    root.insert("inbounds".to_string(), Value::Array(preserved));
}

fn patch_clash_api(root: &mut Map<String, Value>, params: &RenderParams, secret: &str) {
    let experimental = root
        .entry("experimental".to_string())
        .or_insert_with(|| Value::Object(Map::new()));
    if !experimental.is_object() {
        *experimental = Value::Object(Map::new());
    }
    let Some(exp_obj) = experimental.as_object_mut() else {
        return;
    };

    let clash_api = exp_obj
        .entry("clash_api".to_string())
        .or_insert_with(|| Value::Object(Map::new()));
    if !clash_api.is_object() {
        *clash_api = Value::Object(Map::new());
    }
    let Some(api_obj) = clash_api.as_object_mut() else {
        return;
    };

    api_obj.insert(
        "external_controller".to_string(),
        Value::String(params.control_api_addr.to_string()),
    );
    api_obj.insert("secret".to_string(), Value::String(secret.to_string()));
    api_obj.insert(
        "default_mode".to_string(),
        Value::String(outbound_mode_to_clash_str(params.outbound_mode).to_string()),
    );
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::net::{IpAddr, Ipv4Addr};

    use super::*;

    #[test]
    fn render_runtime_config_injects_protected_control_api_and_disables_core_sysproxy() {
        let Ok(dir) = tempfile::tempdir() else {
            panic!("failed to create temp dir");
        };
        let base_path = dir.path().join("base.json");
        let base_json = json!({
            "inbounds": [
                {"type": "mixed", "tag": "mixed-in", "listen": "127.0.0.1", "listen_port": 7890, "set_system_proxy": true}
            ],
            "outbounds": [{"type": "direct", "tag": "direct"}]
        });
        assert!(fs::write(&base_path, base_json.to_string()).is_ok());

        let params = RenderParams {
            base_config_path: base_path,
            output_path: dir.path().join("runtime").join("active-core-config.json"),
            max_config_bytes: DEFAULT_MAX_CONFIG_BYTES,
            inbound_mode: InboundMode::Tun {
                interface_name: "tsubasax0".to_string(),
                mtu: 1500,
                strict_route: true,
                ipv6: true,
            },
            normalized_tun_name: Some("tsubasax0".to_string()),
            outbound_mode: OutboundMode::Global,
            resolved_mixed_addr: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 17890),
            control_api_addr: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 19090),
            control_api_token: Secret::new("deadbeef".to_string()),
        };

        let Ok(rendered) = render_runtime_config(&params) else {
            panic!("render_runtime_config failed");
        };
        let Ok(bytes) = fs::read(&rendered.rendered_path) else {
            panic!("failed to read rendered config");
        };
        let Ok(doc) = serde_json::from_slice::<Value>(&bytes) else {
            panic!("rendered config is not valid JSON");
        };

        assert_eq!(
            doc["experimental"]["clash_api"]["external_controller"],
            "127.0.0.1:19090"
        );
        assert_eq!(doc["experimental"]["clash_api"]["secret"], "deadbeef");
        assert_eq!(doc["experimental"]["clash_api"]["default_mode"], "Global");

        let Some(inbounds) = doc["inbounds"].as_array() else {
            panic!("missing inbounds array");
        };
        assert_eq!(inbounds.len(), 2);
        assert_eq!(inbounds[0]["listen_port"], 17890);
        assert_eq!(inbounds[0]["set_system_proxy"], false);
        assert_eq!(inbounds[1]["type"], "tun");
        assert_eq!(inbounds[1]["interface_name"], "tsubasax0");
        assert_eq!(inbounds[1]["strict_route"], true);
        assert_eq!(inbounds[1]["address"].as_array().map(Vec::len), Some(2));
    }

    #[test]
    fn render_runtime_config_preserves_allow_lan_and_custom_tun_excludes() {
        let Ok(dir) = tempfile::tempdir() else {
            panic!("failed to create temp dir");
        };
        let base_path = dir.path().join("base.json");
        let base_json = json!({
            "inbounds": [
                {"type": "mixed", "tag": "mixed-in", "listen": "0.0.0.0", "listen_port": 7890},
                {"type": "tun", "tag": "tun-in", "route_exclude_address": ["10.0.0.0/8", "100.64.0.0/10"]}
            ],
            "outbounds": [{"type": "direct", "tag": "direct"}]
        });
        assert!(fs::write(&base_path, base_json.to_string()).is_ok());

        assert_eq!(
            extract_preferred_mixed_listen(&base_path),
            Some(IpAddr::V4(Ipv4Addr::UNSPECIFIED))
        );

        let params = RenderParams {
            base_config_path: base_path,
            output_path: dir.path().join("runtime").join("active-core-config.json"),
            max_config_bytes: DEFAULT_MAX_CONFIG_BYTES,
            inbound_mode: InboundMode::Tun {
                interface_name: "utun9".to_string(),
                mtu: 1500,
                strict_route: true,
                ipv6: false,
            },
            normalized_tun_name: Some("utun9".to_string()),
            outbound_mode: OutboundMode::Rule,
            resolved_mixed_addr: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 7890),
            control_api_addr: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 9090),
            control_api_token: Secret::new("abcdef".to_string()),
        };

        let Ok(rendered) = render_runtime_config(&params) else {
            panic!("render_runtime_config failed");
        };
        let Ok(bytes) = fs::read(&rendered.rendered_path) else {
            panic!("failed to read rendered config");
        };
        let Ok(doc) = serde_json::from_slice::<Value>(&bytes) else {
            panic!("rendered config is not valid JSON");
        };

        assert_eq!(doc["inbounds"][0]["listen"], "0.0.0.0");
        assert_eq!(doc["inbounds"][0]["listen_port"], 7890);
        assert_eq!(
            doc["inbounds"][1]["route_exclude_address"],
            json!(["10.0.0.0/8", "100.64.0.0/10"])
        );
        assert!(
            default_macos_tun_exclude_addresses(false, false).contains(&"10.0.0.0/8".to_string())
        );
        assert!(
            default_macos_tun_exclude_addresses(false, false)
                .contains(&"100.64.0.0/10".to_string())
        );
        assert!(default_macos_tun_exclude_addresses(true, false).contains(&"fd00::/8".to_string()));
        assert!(
            !default_macos_tun_exclude_addresses(true, false).contains(&"fc00::/7".to_string())
        );
        assert!(
            default_macos_tun_exclude_addresses(true, false).contains(&"fe80::/10".to_string())
        );
        assert!(
            !default_macos_tun_exclude_addresses(false, true).contains(&"10.0.0.0/8".to_string())
        );
        assert!(
            default_macos_tun_exclude_addresses(false, true).contains(&"100.64.0.0/10".to_string())
        );
    }

    #[test]
    fn render_runtime_config_removes_10_8_tun_exclude_when_mesh_endpoint_present() {
        let Ok(dir) = tempfile::tempdir() else {
            panic!("failed to create temp dir");
        };
        let base_path = dir.path().join("base-mesh.json");
        let base_json = json!({
            "endpoints": [
                {"type": "tsubasa-mesh", "tag": "mesh", "transport": "udp"}
            ],
            "inbounds": [
                {"type": "mixed", "tag": "mixed-in", "listen": "127.0.0.1", "listen_port": 7890},
                {
                    "type": "tun",
                    "tag": "tun-in",
                    "route_exclude_address": ["10.0.0.0/8", "100.64.0.0/10", "192.168.0.0/16"]
                }
            ],
            "outbounds": [{"type": "direct", "tag": "direct"}]
        });
        assert!(fs::write(&base_path, base_json.to_string()).is_ok());

        let params = RenderParams {
            base_config_path: base_path,
            output_path: dir.path().join("runtime").join("mesh-core-config.json"),
            max_config_bytes: DEFAULT_MAX_CONFIG_BYTES,
            inbound_mode: InboundMode::Tun {
                interface_name: "utun9".to_string(),
                mtu: 1500,
                strict_route: true,
                ipv6: false,
            },
            normalized_tun_name: Some("utun9".to_string()),
            outbound_mode: OutboundMode::Rule,
            resolved_mixed_addr: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 7890),
            control_api_addr: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 9090),
            control_api_token: Secret::new("abcdef".to_string()),
        };

        let Ok(rendered) = render_runtime_config(&params) else {
            panic!("render_runtime_config failed");
        };
        let Ok(bytes) = fs::read(&rendered.rendered_path) else {
            panic!("failed to read rendered config");
        };
        let Ok(doc) = serde_json::from_slice::<Value>(&bytes) else {
            panic!("rendered config is not valid JSON");
        };

        assert_eq!(
            doc["inbounds"][1]["route_exclude_address"],
            json!(["100.64.0.0/10", "192.168.0.0/16"])
        );
    }

    #[test]
    fn render_runtime_config_keeps_ssot_mesh_excludes_without_reinjecting_10_8() {
        let Ok(dir) = tempfile::tempdir() else {
            panic!("failed to create temp dir");
        };
        let base_path = dir.path().join("base-mesh-ssot.json");
        let base_json = json!({
            "endpoints": [
                {"type": "tsubasa-mesh", "tag": "mesh", "transport": "udp"}
            ],
            "inbounds": [
                {"type": "mixed", "tag": "mixed-in", "listen": "127.0.0.1", "listen_port": 7890},
                {
                    "type": "tun",
                    "tag": "tun-in",
                    "route_exclude_address": ["100.64.0.0/10", "172.16.0.0/12", "192.168.0.0/16"]
                }
            ],
            "outbounds": [{"type": "direct", "tag": "direct"}]
        });
        assert!(fs::write(&base_path, base_json.to_string()).is_ok());

        let params = RenderParams {
            base_config_path: base_path,
            output_path: dir.path().join("runtime").join("mesh-ssot-config.json"),
            max_config_bytes: DEFAULT_MAX_CONFIG_BYTES,
            inbound_mode: InboundMode::Tun {
                interface_name: "utun9".to_string(),
                mtu: 1500,
                strict_route: true,
                ipv6: false,
            },
            normalized_tun_name: Some("utun9".to_string()),
            outbound_mode: OutboundMode::Rule,
            resolved_mixed_addr: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 7890),
            control_api_addr: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 9090),
            control_api_token: Secret::new("abcdef".to_string()),
        };

        let Ok(rendered) = render_runtime_config(&params) else {
            panic!("render_runtime_config failed");
        };
        let Ok(bytes) = fs::read(&rendered.rendered_path) else {
            panic!("failed to read rendered config");
        };
        let Ok(doc) = serde_json::from_slice::<Value>(&bytes) else {
            panic!("rendered config is not valid JSON");
        };

        assert_eq!(
            doc["inbounds"][1]["route_exclude_address"],
            json!(["100.64.0.0/10", "172.16.0.0/12", "192.168.0.0/16"])
        );
    }
}
