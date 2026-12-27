use std::net::IpAddr;

use base64::Engine as _;
use base64::engine::general_purpose::{STANDARD, STANDARD_NO_PAD, URL_SAFE, URL_SAFE_NO_PAD};
use thiserror::Error;
use url::Url;

use crate::model::TsubasaNode;

pub const MAX_SUBSCRIPTION_BODY: usize = 4 << 20;
pub const MAX_SUBSCRIPTION_NODES: usize = 4096;

pub const TRANSPORT_UDP: &str = "udp";
pub const TRANSPORT_TCP: &str = "tcp";
pub const TRANSPORT_AUTO: &str = "auto";
pub const TRANSPORT_FAKETCP: &str = "faketcp";
pub const TRANSPORT_FAKETCP_AUTO: &str = "faketcp-auto";

#[derive(Debug, Error, PartialEq, Eq)]
pub enum TsubasaUriError {
    #[error("tsubasa URI 不能为空")]
    Empty,
    #[error("tsubasa URI 包含非法控制字符")]
    ControlChars,
    #[error("无法解析 tsubasa URI: {0}")]
    InvalidUrl(String),
    #[error("不支持的 URI 协议: {0}（需要 tsubasa）")]
    UnsupportedScheme(String),
    #[error("tsubasa URI 缺少服务器地址 host:port")]
    MissingHostPort,
    #[error("服务器地址格式无效: {0}")]
    InvalidHostPort(String),
    #[error("tsubasa URI 缺少密码")]
    MissingPassword,
    #[error("不支持的传输模式: {0}")]
    UnsupportedTransport(String),
    #[error("中继参数 via 与传输模式 {0} 不兼容")]
    IncompatibleVia(String),
    #[error("不支持的混淆模式: {0}")]
    UnsupportedObfs(String),
    #[error("tls_pin 必须为 64 位 SHA-256 十六进制摘要")]
    InvalidTlsPin,
    #[error("不支持的伪装模式 look={0}")]
    UnsupportedLook(String),
    #[error("look={0} 需要配置 sni")]
    LookRequiresSni(String),
    #[error("look={0} 与传输模式 {1} 不兼容")]
    LookIncompatibleTransport(String, String),
    #[error("look={0} 不能与 obfs 同时启用")]
    LookIncompatibleObfs(String),
    #[error("look={0} 不能与 pin 同时启用")]
    LookIncompatiblePin(String),
    #[error("不支持的握手模式 hello={0}")]
    UnsupportedHello(String),
    #[error("节点内网段 ip 格式无效: {0}")]
    InvalidIp(String),
    #[error("订阅响应体积超过 4 MiB 上限")]
    SubscriptionTooLarge,
    #[error("订阅内容为空")]
    SubscriptionEmpty,
    #[error("订阅节点数量超过 {MAX_SUBSCRIPTION_NODES} 上限")]
    TooManyNodes,
    #[error("订阅内容中未找到有效的 tsubasa:// 节点")]
    NoNodesFound,
}

pub fn normalize_tls_pin(raw: &str) -> Result<String, TsubasaUriError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(String::new());
    }
    let lower = trimmed.to_ascii_lowercase();
    let stripped = lower
        .strip_prefix("sha256:")
        .or_else(|| lower.strip_prefix("sha-256:"))
        .unwrap_or(&lower);
    let compact: String = stripped.chars().filter(|&c| c != ':').collect();
    if compact.len() != 64 {
        return Err(TsubasaUriError::InvalidTlsPin);
    }
    let decoded = hex::decode(&compact).map_err(|_| TsubasaUriError::InvalidTlsPin)?;
    if decoded.len() != 32 {
        return Err(TsubasaUriError::InvalidTlsPin);
    }
    Ok(compact)
}

pub fn parse_host_port_strict(raw: &str) -> Result<String, TsubasaUriError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(TsubasaUriError::MissingHostPort);
    }
    let (host, port_str) = if let Some(rest) = trimmed.strip_prefix('[') {
        let Some((ipv6, after)) = rest.split_once(']') else {
            return Err(TsubasaUriError::InvalidHostPort(raw.to_string()));
        };
        let Some(port_part) = after.strip_prefix(':') else {
            return Err(TsubasaUriError::InvalidHostPort(raw.to_string()));
        };
        if ipv6.parse::<IpAddr>().is_err() {
            return Err(TsubasaUriError::InvalidHostPort(raw.to_string()));
        }
        (ipv6, port_part)
    } else {
        let Some((h, p)) = trimmed.rsplit_once(':') else {
            return Err(TsubasaUriError::InvalidHostPort(raw.to_string()));
        };
        if h.contains(':') {
            return Err(TsubasaUriError::InvalidHostPort(raw.to_string()));
        }
        (h, p)
    };

    let host = host.trim();
    if host.is_empty() || host.chars().any(char::is_whitespace) {
        return Err(TsubasaUriError::InvalidHostPort(raw.to_string()));
    }
    let port: u16 = port_str
        .parse()
        .map_err(|_| TsubasaUriError::InvalidHostPort(raw.to_string()))?;
    if port == 0 {
        return Err(TsubasaUriError::InvalidHostPort(raw.to_string()));
    }

    if host.contains(':') {
        Ok(format!("[{host}]:{port}"))
    } else {
        Ok(format!("{host}:{port}"))
    }
}

pub fn normalize_node_ip(raw: &str) -> Result<String, TsubasaUriError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(String::new());
    }
    if trimmed
        .chars()
        .any(|c| c.is_whitespace() || matches!(c, '\r' | '\n' | '\0'))
    {
        return Err(TsubasaUriError::InvalidIp(
            "不能包含空白或控制字符".to_string(),
        ));
    }
    let parts: Vec<&str> = trimmed.split(',').collect();
    if parts.len() > 2 {
        return Err(TsubasaUriError::InvalidIp(
            "最多支持 IPv4 与 IPv6 两段 CIDR".to_string(),
        ));
    }
    let mut saw_v4 = false;
    let mut saw_v6 = false;
    let mut canonical = Vec::with_capacity(parts.len());
    for part in parts {
        let Some((addr_str, prefix_str)) = part.split_once('/') else {
            return Err(TsubasaUriError::InvalidIp(part.to_string()));
        };
        let addr: IpAddr = addr_str
            .parse()
            .map_err(|_| TsubasaUriError::InvalidIp(part.to_string()))?;
        let prefix: u8 = prefix_str
            .parse()
            .map_err(|_| TsubasaUriError::InvalidIp(part.to_string()))?;
        match addr {
            IpAddr::V4(_) if prefix <= 32 && !saw_v4 => saw_v4 = true,
            IpAddr::V6(_) if prefix <= 128 && !saw_v6 => saw_v6 = true,
            _ => return Err(TsubasaUriError::InvalidIp(part.to_string())),
        }
        canonical.push(format!("{addr}/{prefix}"));
    }
    Ok(canonical.join(","))
}

#[allow(clippy::too_many_lines)]
pub fn parse_tsubasa_uri(raw: &str) -> Result<TsubasaNode, TsubasaUriError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(TsubasaUriError::Empty);
    }
    if trimmed.chars().any(|c| matches!(c, '\r' | '\n' | '\0')) {
        return Err(TsubasaUriError::ControlChars);
    }

    let parsed = Url::parse(trimmed).map_err(|err| TsubasaUriError::InvalidUrl(err.to_string()))?;
    if !parsed.scheme().eq_ignore_ascii_case("tsubasa") {
        return Err(TsubasaUriError::UnsupportedScheme(
            parsed.scheme().to_string(),
        ));
    }

    let Some(host_str) = parsed.host_str() else {
        return Err(TsubasaUriError::MissingHostPort);
    };
    let Some(port) = parsed.port() else {
        return Err(TsubasaUriError::MissingHostPort);
    };
    let raw_host_port = if host_str.starts_with('[') || !host_str.contains(':') {
        format!("{host_str}:{port}")
    } else {
        format!("[{host_str}]:{port}")
    };
    let normalized_server = parse_host_port_strict(&raw_host_port)?;

    let username = percent_decode_str(parsed.username());
    let password = match parsed.password() {
        Some(suffix) => format!("{username}:{}", percent_decode_str(suffix)),
        None => username,
    };
    if password.is_empty() {
        return Err(TsubasaUriError::MissingPassword);
    }

    let mut transport = String::new();
    let mut raw_obfs = String::new();
    let mut sni = String::new();
    let mut raw_pin = String::new();
    let mut look = String::new();
    let mut hello = String::new();
    let mut raw_ip = String::new();
    let mut via = String::new();
    let mut raw_also = String::new();

    for (k, v) in parsed.query_pairs() {
        match k.as_ref() {
            "transport" => transport = v.trim().to_ascii_lowercase(),
            "obfs" => raw_obfs = v.trim().to_ascii_lowercase(),
            "sni" => sni = v.trim().to_string(),
            "pin" => raw_pin = v.trim().to_string(),
            "look" => look = v.trim().to_ascii_lowercase(),
            "hello" => hello = v.trim().to_ascii_lowercase(),
            "ip" => raw_ip = v.trim().to_string(),
            "via" => via = v.into_owned(),
            "also" => raw_also = v.trim().to_string(),
            _ => {}
        }
    }

    if transport.is_empty() {
        transport = TRANSPORT_UDP.to_string();
    }
    match transport.as_str() {
        TRANSPORT_UDP
        | TRANSPORT_TCP
        | TRANSPORT_AUTO
        | TRANSPORT_FAKETCP
        | TRANSPORT_FAKETCP_AUTO => {}
        other => return Err(TsubasaUriError::UnsupportedTransport(other.to_string())),
    }
    if !via.is_empty() && matches!(transport.as_str(), TRANSPORT_TCP | TRANSPORT_AUTO) {
        return Err(TsubasaUriError::IncompatibleVia(transport));
    }

    let (obfs, obfs_prefix) = match raw_obfs.as_str() {
        "" | "none" | "false" | "0" => (false, String::new()),
        // Leave obfs_prefix empty so v313+ auto-selects plain on UDP and TLS header on FakeTCP,
        // avoiding static 17 03 03 record header exposure over UDP.
        "tls" | "quic" | "dtls" => (true, String::new()),
        "random" | "plain" | "true" | "1" => (true, "none".to_string()),
        other => return Err(TsubasaUriError::UnsupportedObfs(other.to_string())),
    };

    let pin = normalize_tls_pin(&raw_pin)?;

    match look.as_str() {
        "" => {}
        "quic" => {
            if sni.is_empty() {
                return Err(TsubasaUriError::LookRequiresSni(look));
            }
            if !matches!(
                transport.as_str(),
                TRANSPORT_UDP | TRANSPORT_AUTO | TRANSPORT_FAKETCP_AUTO
            ) {
                return Err(TsubasaUriError::LookIncompatibleTransport(look, transport));
            }
            if obfs {
                return Err(TsubasaUriError::LookIncompatibleObfs(look));
            }
            if !pin.is_empty() {
                return Err(TsubasaUriError::LookIncompatiblePin(look));
            }
        }
        "tls" => {
            if sni.is_empty() {
                return Err(TsubasaUriError::LookRequiresSni(look));
            }
            if transport != TRANSPORT_FAKETCP {
                return Err(TsubasaUriError::LookIncompatibleTransport(look, transport));
            }
            if obfs {
                return Err(TsubasaUriError::LookIncompatibleObfs(look));
            }
            if !pin.is_empty() {
                return Err(TsubasaUriError::LookIncompatiblePin(look));
            }
        }
        other => return Err(TsubasaUriError::UnsupportedLook(other.to_string())),
    }

    match hello.as_str() {
        "" | "browser" => {}
        other => return Err(TsubasaUriError::UnsupportedHello(other.to_string())),
    }
    if look.is_empty() {
        hello.clear();
    }
    let ip = normalize_node_ip(&raw_ip)?;

    let name = parsed
        .fragment()
        .map(percent_decode_str)
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| normalized_server.clone());

    let also: Vec<String> = raw_also
        .split(',')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string)
        .collect();
    if !also.is_empty()
        && (!via.is_empty()
            || !matches!(transport.as_str(), TRANSPORT_UDP | TRANSPORT_FAKETCP_AUTO))
    {
        return Err(TsubasaUriError::IncompatibleVia(transport));
    }

    let mut node = TsubasaNode::new(name, normalized_server, password);
    node.transport = transport;
    node.obfs = obfs;
    node.obfs_prefix = obfs_prefix;
    node.sni = sni;
    node.pin = pin;
    node.look = look;
    node.hello = hello;
    node.ip = ip;
    node.via = via;
    node.also = also;
    Ok(node)
}

#[must_use]
pub fn format_tsubasa_uri(node: &TsubasaNode) -> String {
    let base = format!("tsubasa://{}", node.server);
    let Ok(mut url) = Url::parse(&base) else {
        return String::new();
    };
    let _ = url.set_username(&node.password);
    {
        let mut pairs = url.query_pairs_mut();
        if !node.transport.is_empty() && node.transport != TRANSPORT_UDP {
            pairs.append_pair("transport", &node.transport);
        }
        if node.obfs {
            let val = if node.obfs_prefix == "none" {
                "random"
            } else {
                "tls"
            };
            pairs.append_pair("obfs", val);
        }
        if !node.sni.is_empty() {
            pairs.append_pair("sni", &node.sni);
        }
        if !node.pin.is_empty() {
            pairs.append_pair("pin", &node.pin);
        }
        if !node.look.is_empty() {
            pairs.append_pair("look", &node.look);
            if node.hello == "browser" {
                pairs.append_pair("hello", "browser");
            }
        }
        if !node.ip.is_empty() {
            pairs.append_pair("ip", &node.ip);
        }
        if !node.via.is_empty() {
            pairs.append_pair("via", &node.via);
        }
        if !node.also.is_empty() {
            pairs.append_pair("also", &node.also.join(","));
        }
    }
    if url.query().is_some_and(str::is_empty) {
        url.set_query(None);
    }
    if !node.name.is_empty() {
        url.set_fragment(Some(&node.name));
    }
    url.to_string()
}

pub fn parse_subscription_body(body: &[u8]) -> Result<Vec<TsubasaNode>, TsubasaUriError> {
    if body.len() > MAX_SUBSCRIPTION_BODY {
        return Err(TsubasaUriError::SubscriptionTooLarge);
    }
    let raw_text = String::from_utf8_lossy(body);
    let trimmed = raw_text.trim();
    if trimmed.is_empty() {
        return Err(TsubasaUriError::SubscriptionEmpty);
    }

    let decoded_owned;
    let text = if contains_ascii_case_insensitive(trimmed, "tsubasa://") {
        trimmed
    } else if let Some(decoded) = try_decode_base64_subscription(trimmed) {
        decoded_owned = decoded;
        decoded_owned.as_str()
    } else {
        trimmed
    };

    let mut nodes = Vec::new();
    for line in text.split(['\n', '\r']) {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if !starts_with_tsubasa_scheme(line) {
            continue;
        }
        let node = parse_tsubasa_uri(line)?;
        nodes.push(node);
        if nodes.len() > MAX_SUBSCRIPTION_NODES {
            return Err(TsubasaUriError::TooManyNodes);
        }
    }

    if nodes.is_empty() {
        return Err(TsubasaUriError::NoNodesFound);
    }
    Ok(nodes)
}

fn starts_with_tsubasa_scheme(line: &str) -> bool {
    line.get(..10)
        .is_some_and(|prefix| prefix.eq_ignore_ascii_case("tsubasa://"))
}

fn contains_ascii_case_insensitive(haystack: &str, needle: &str) -> bool {
    haystack
        .to_ascii_lowercase()
        .contains(&needle.to_ascii_lowercase())
}

fn try_decode_base64_subscription(text: &str) -> Option<String> {
    let compact: String = text.chars().filter(|c| !c.is_whitespace()).collect();
    if compact.is_empty() {
        return None;
    }
    for decoder in [&STANDARD, &STANDARD_NO_PAD, &URL_SAFE, &URL_SAFE_NO_PAD] {
        if let Ok(bytes) = decoder.decode(&compact)
            && let Ok(decoded) = String::from_utf8(bytes)
            && contains_ascii_case_insensitive(&decoded, "tsubasa://")
        {
            return Some(decoded);
        }
    }
    None
}

fn percent_decode_str(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let Ok(hex_str) = std::str::from_utf8(&bytes[i + 1..i + 3])
            && let Ok(val) = u8::from_str_radix(hex_str, 16)
        {
            out.push(val);
            i += 3;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}
