use std::sync::Arc;
use std::time::{Duration, Instant};

use reqwest::redirect::Policy;
use tokio::sync::Semaphore;

const PROBE_TIMEOUT: Duration = Duration::from_secs(6);
const MAX_CONCURRENT_PROBES: usize = 6;
const MAX_REDIRECTS: usize = 5;
const MAX_TRACE_BYTES: usize = 4 * 1024;
const MAX_HTML_SNIPPET_BYTES: usize = 48 * 1024;
const USER_AGENT: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36";

const AI_UNSUPPORTED_REGIONS: &[&str] = &["CN", "HK", "MO", "RU", "BY", "IR", "KP", "SY", "CU"];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ServiceCheckKind {
    Reachability204,
    Reachability200,
    CloudflareTraceAi,
    GeminiWeb,
    NetflixTitle,
    DisneyWeb,
    RegionText,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ServiceSpec {
    pub id: &'static str,
    pub name: &'static str,
    pub badge: &'static str,
    pub url: &'static str,
    pub kind: ServiceCheckKind,
    pub pinned_on_dashboard: bool,
}

pub const DEFAULT_SERVICES: &[ServiceSpec] = &[
    ServiceSpec {
        id: "google",
        name: "Google",
        badge: "G",
        url: "https://www.google.com/generate_204",
        kind: ServiceCheckKind::Reachability204,
        pinned_on_dashboard: true,
    },
    ServiceSpec {
        id: "github",
        name: "GitHub",
        badge: "GH",
        url: "https://github.com/robots.txt",
        kind: ServiceCheckKind::Reachability200,
        pinned_on_dashboard: true,
    },
    ServiceSpec {
        id: "youtube",
        name: "YouTube",
        badge: "YT",
        url: "https://www.youtube.com/generate_204",
        kind: ServiceCheckKind::Reachability204,
        pinned_on_dashboard: true,
    },
    ServiceSpec {
        id: "chatgpt",
        name: "ChatGPT",
        badge: "AI",
        url: "https://chatgpt.com/cdn-cgi/trace",
        kind: ServiceCheckKind::CloudflareTraceAi,
        pinned_on_dashboard: true,
    },
    ServiceSpec {
        id: "claude",
        name: "Claude",
        badge: "CL",
        url: "https://claude.ai/cdn-cgi/trace",
        kind: ServiceCheckKind::CloudflareTraceAi,
        pinned_on_dashboard: false,
    },
    ServiceSpec {
        id: "gemini",
        name: "Gemini",
        badge: "GM",
        url: "https://gemini.google.com/",
        kind: ServiceCheckKind::GeminiWeb,
        pinned_on_dashboard: false,
    },
    ServiceSpec {
        id: "netflix",
        name: "Netflix",
        badge: "N",
        url: "https://www.netflix.com/title/81280792",
        kind: ServiceCheckKind::NetflixTitle,
        pinned_on_dashboard: false,
    },
    ServiceSpec {
        id: "disney",
        name: "Disney+",
        badge: "D+",
        url: "https://www.disneyplus.com/",
        kind: ServiceCheckKind::DisneyWeb,
        pinned_on_dashboard: false,
    },
    ServiceSpec {
        id: "spotify",
        name: "Spotify",
        badge: "SP",
        url: "https://open.spotify.com/",
        kind: ServiceCheckKind::RegionText,
        pinned_on_dashboard: false,
    },
    ServiceSpec {
        id: "tiktok",
        name: "TikTok",
        badge: "TT",
        url: "https://www.tiktok.com/",
        kind: ServiceCheckKind::RegionText,
        pinned_on_dashboard: false,
    },
    ServiceSpec {
        id: "discord",
        name: "Discord",
        badge: "DC",
        url: "https://discord.com/api/v10/gateway",
        kind: ServiceCheckKind::Reachability200,
        pinned_on_dashboard: false,
    },
    ServiceSpec {
        id: "bilibili",
        name: "Bilibili",
        badge: "BL",
        url: "https://api.bilibili.com/x/web-interface/nav",
        kind: ServiceCheckKind::Reachability200,
        pinned_on_dashboard: false,
    },
];

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ServiceProbeStatus {
    Untested,
    Checking,
    Available { latency_ms: u32 },
    OriginalsOnly { latency_ms: u32 },
    RegionUnsupported,
    Blocked,
    Failed,
}

impl ServiceProbeStatus {
    #[must_use]
    pub const fn is_issue(&self) -> bool {
        matches!(self, Self::RegionUnsupported | Self::Blocked | Self::Failed)
    }

    #[must_use]
    pub const fn supports_exit_backfill(&self) -> bool {
        matches!(
            self,
            Self::Available { .. } | Self::OriginalsOnly { .. } | Self::RegionUnsupported
        )
    }

    #[must_use]
    pub fn display_text(&self) -> String {
        match self {
            Self::Untested => "--".to_string(),
            Self::Checking => "检测中".to_string(),
            Self::Available { latency_ms } => format!("{latency_ms} ms"),
            Self::OriginalsOnly { latency_ms } => format!("仅自制 · {latency_ms} ms"),
            Self::RegionUnsupported => "地区不支持".to_string(),
            Self::Blocked => "已被封禁".to_string(),
            Self::Failed => "不可达".to_string(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServiceProbeResult {
    pub id: String,
    pub name: String,
    pub badge: String,
    pub pinned_on_dashboard: bool,
    pub status: ServiceProbeStatus,
    pub region: Option<String>,
    pub exit_ip: Option<String>,
}

impl ServiceProbeResult {
    fn failed(spec: &'static ServiceSpec) -> Self {
        Self {
            id: spec.id.to_string(),
            name: spec.name.to_string(),
            badge: spec.badge.to_string(),
            pinned_on_dashboard: spec.pinned_on_dashboard,
            status: ServiceProbeStatus::Failed,
            region: None,
            exit_ip: None,
        }
    }
}

#[must_use]
pub fn initial_service_results() -> Vec<ServiceProbeResult> {
    DEFAULT_SERVICES
        .iter()
        .map(|spec| ServiceProbeResult {
            id: spec.id.to_string(),
            name: spec.name.to_string(),
            badge: spec.badge.to_string(),
            pinned_on_dashboard: spec.pinned_on_dashboard,
            status: ServiceProbeStatus::Untested,
            region: None,
            exit_ip: None,
        })
        .collect()
}

#[must_use]
pub fn find_service_spec(id: &str) -> Option<&'static ServiceSpec> {
    DEFAULT_SERVICES.iter().find(|spec| spec.id == id)
}

#[must_use]
pub fn parse_cloudflare_trace(body: &str) -> (Option<String>, Option<String>) {
    let mut ip = None;
    let mut loc = None;
    for line in body.lines() {
        if let Some(val) = line.strip_prefix("ip=") {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                ip = Some(trimmed.to_string());
            }
        } else if let Some(val) = line.strip_prefix("loc=") {
            let trimmed = val.trim().to_ascii_uppercase();
            if !trimmed.is_empty() {
                loc = Some(trimmed);
            }
        }
    }
    (ip, loc)
}

#[must_use]
pub fn classify_probe_response(
    kind: ServiceCheckKind,
    status_code: u16,
    final_url: &str,
    body_snippet: &str,
    latency_ms: u32,
) -> (ServiceProbeStatus, Option<String>, Option<String>) {
    let url_lower = final_url.to_ascii_lowercase();
    let body_lower = body_snippet.to_ascii_lowercase();

    match kind {
        ServiceCheckKind::Reachability204 => {
            if status_code == 204 || (200..300).contains(&status_code) {
                (ServiceProbeStatus::Available { latency_ms }, None, None)
            } else if status_code == 403 {
                (ServiceProbeStatus::Blocked, None, None)
            } else {
                (ServiceProbeStatus::Failed, None, None)
            }
        }
        ServiceCheckKind::Reachability200 => {
            if (200..400).contains(&status_code) {
                (ServiceProbeStatus::Available { latency_ms }, None, None)
            } else if status_code == 403 {
                (ServiceProbeStatus::Blocked, None, None)
            } else {
                (ServiceProbeStatus::Failed, None, None)
            }
        }
        ServiceCheckKind::CloudflareTraceAi => {
            if status_code == 403 {
                return (ServiceProbeStatus::Blocked, None, None);
            }
            if !(200..300).contains(&status_code) {
                return (ServiceProbeStatus::Failed, None, None);
            }
            let (ip, loc) = parse_cloudflare_trace(body_snippet);
            let Some(ref code) = loc else {
                return (ServiceProbeStatus::Failed, None, None);
            };
            if AI_UNSUPPORTED_REGIONS.contains(&code.as_str()) {
                return (ServiceProbeStatus::RegionUnsupported, loc, ip);
            }
            (ServiceProbeStatus::Available { latency_ms }, loc, ip)
        }
        ServiceCheckKind::GeminiWeb => {
            if status_code == 403 {
                return (ServiceProbeStatus::Blocked, None, None);
            }
            if url_lower.contains("unsupported")
                || body_lower.contains("not available in your country")
                || body_lower.contains("unsupported_country")
            {
                return (ServiceProbeStatus::RegionUnsupported, None, None);
            }
            if (200..400).contains(&status_code) {
                (ServiceProbeStatus::Available { latency_ms }, None, None)
            } else {
                (ServiceProbeStatus::Failed, None, None)
            }
        }
        ServiceCheckKind::NetflixTitle => {
            if status_code == 200 {
                (ServiceProbeStatus::Available { latency_ms }, None, None)
            } else if status_code == 404 {
                (ServiceProbeStatus::OriginalsOnly { latency_ms }, None, None)
            } else if status_code == 403 {
                (ServiceProbeStatus::Blocked, None, None)
            } else {
                (ServiceProbeStatus::Failed, None, None)
            }
        }
        ServiceCheckKind::DisneyWeb => {
            if status_code == 403 {
                return (ServiceProbeStatus::Blocked, None, None);
            }
            if url_lower.contains("unavailable")
                || body_lower.contains("not available in your region")
            {
                return (ServiceProbeStatus::RegionUnsupported, None, None);
            }
            if (200..400).contains(&status_code) {
                (ServiceProbeStatus::Available { latency_ms }, None, None)
            } else {
                (ServiceProbeStatus::Failed, None, None)
            }
        }
        ServiceCheckKind::RegionText => {
            if status_code == 403 {
                return (ServiceProbeStatus::Blocked, None, None);
            }
            if url_lower.contains("not-available")
                || url_lower.contains("unavailable")
                || body_lower.contains("not available in your country")
                || body_lower.contains("not available in your region")
                || body_lower.contains("unsupported_country")
            {
                return (ServiceProbeStatus::RegionUnsupported, None, None);
            }
            if (200..400).contains(&status_code) {
                (ServiceProbeStatus::Available { latency_ms }, None, None)
            } else {
                (ServiceProbeStatus::Failed, None, None)
            }
        }
    }
}

async fn read_bounded_text(
    mut resp: reqwest::Response,
    max_bytes: usize,
) -> Result<String, reqwest::Error> {
    let mut buf = Vec::with_capacity(max_bytes.min(8192));
    while buf.len() < max_bytes {
        let Some(chunk) = resp.chunk().await? else {
            break;
        };
        let remaining = max_bytes - buf.len();
        let take = chunk.len().min(remaining);
        buf.extend_from_slice(&chunk[..take]);
        if take < chunk.len() {
            break;
        }
    }
    Ok(String::from_utf8_lossy(&buf).into_owned())
}

fn build_probe_client(mixed_proxy_port: Option<u16>) -> Result<reqwest::Client, String> {
    // Reject HTTPS -> HTTP protocol downgrades while allowing normal regional redirects.
    let redirect = Policy::custom(|attempt| {
        if attempt.previous().len() >= MAX_REDIRECTS {
            return attempt.stop();
        }
        if let Some(prev) = attempt.previous().last()
            && prev.scheme() == "https"
            && attempt.url().scheme() != "https"
        {
            return attempt.error("refused HTTPS to HTTP downgrade redirect");
        }
        attempt.follow()
    });
    let mut builder = reqwest::Client::builder()
        .timeout(PROBE_TIMEOUT)
        .redirect(redirect)
        .user_agent(USER_AGENT);
    if let Some(port) = mixed_proxy_port {
        let proxy_url = format!("http://127.0.0.1:{port}");
        let proxy = reqwest::Proxy::all(&proxy_url).map_err(|err| err.to_string())?;
        builder = builder.proxy(proxy);
    } else {
        builder = builder.no_proxy();
    }
    builder.build().map_err(|err| err.to_string())
}

pub async fn probe_single_service(
    spec: &'static ServiceSpec,
    mixed_proxy_port: Option<u16>,
) -> ServiceProbeResult {
    let Ok(client) = build_probe_client(mixed_proxy_port) else {
        return ServiceProbeResult::failed(spec);
    };
    probe_with_client(&client, spec).await
}

async fn probe_with_client(
    client: &reqwest::Client,
    spec: &'static ServiceSpec,
) -> ServiceProbeResult {
    let start = Instant::now();
    let res = client.get(spec.url).send().await;
    let latency_ms = u32::try_from(start.elapsed().as_millis()).unwrap_or(u32::MAX);

    let (status, region, exit_ip) = match res {
        Ok(resp) => {
            let code = resp.status().as_u16();
            let final_url = resp.url().to_string();
            let body_limit = match spec.kind {
                ServiceCheckKind::Reachability204
                | ServiceCheckKind::Reachability200
                | ServiceCheckKind::NetflixTitle => 0,
                ServiceCheckKind::CloudflareTraceAi => MAX_TRACE_BYTES,
                ServiceCheckKind::GeminiWeb
                | ServiceCheckKind::DisneyWeb
                | ServiceCheckKind::RegionText => MAX_HTML_SNIPPET_BYTES,
            };
            let body = if body_limit > 0 {
                match read_bounded_text(resp, body_limit).await {
                    Ok(text) => text,
                    Err(_) => return ServiceProbeResult::failed(spec),
                }
            } else {
                String::new()
            };
            classify_probe_response(spec.kind, code, &final_url, &body, latency_ms)
        }
        Err(_) => (ServiceProbeStatus::Failed, None, None),
    };

    ServiceProbeResult {
        id: spec.id.to_string(),
        name: spec.name.to_string(),
        badge: spec.badge.to_string(),
        pinned_on_dashboard: spec.pinned_on_dashboard,
        status,
        region,
        exit_ip,
    }
}

pub async fn probe_all_services(mixed_proxy_port: Option<u16>) -> Vec<ServiceProbeResult> {
    let Ok(client) = build_probe_client(mixed_proxy_port) else {
        return DEFAULT_SERVICES
            .iter()
            .map(ServiceProbeResult::failed)
            .collect();
    };

    let shared_trace = async {
        let resp = client
            .get("https://www.cloudflare.com/cdn-cgi/trace")
            .send()
            .await
            .ok()?;
        let body = read_bounded_text(resp, MAX_TRACE_BYTES).await.ok()?;
        Some(parse_cloudflare_trace(&body))
    };

    let sem = Arc::new(Semaphore::new(MAX_CONCURRENT_PROBES));
    let mut handles = Vec::with_capacity(DEFAULT_SERVICES.len());
    for spec in DEFAULT_SERVICES {
        let c = client.clone();
        let s = Arc::clone(&sem);
        handles.push((
            spec,
            tokio::spawn(async move {
                let _permit = s.acquire().await;
                probe_with_client(&c, spec).await
            }),
        ));
    }

    let (trace_opt, results) = tokio::join!(shared_trace, async {
        let mut out = Vec::with_capacity(handles.len());
        for (spec, h) in handles {
            let item = h.await.unwrap_or_else(|_| ServiceProbeResult::failed(spec));
            out.push(item);
        }
        out
    });

    let (fallback_ip, fallback_loc) = trace_opt.unwrap_or((None, None));
    // Prefer AI-group trace (ChatGPT/Claude) for Gemini if available, avoiding mislabeling with default exit.
    let ai_trace = results
        .iter()
        .find(|r| (r.id == "chatgpt" || r.id == "claude") && r.region.is_some())
        .map(|r| (r.exit_ip.clone(), r.region.clone()));

    results
        .into_iter()
        .map(|mut item| {
            if !item.status.supports_exit_backfill() || item.id == "bilibili" {
                return item;
            }
            if item.id == "gemini" {
                if let Some((ai_ip, ai_loc)) = &ai_trace {
                    if item.region.is_none() {
                        item.region.clone_from(ai_loc);
                    }
                    if item.exit_ip.is_none() {
                        item.exit_ip.clone_from(ai_ip);
                    }
                }
                return item;
            }
            if item.region.is_none() {
                item.region.clone_from(&fallback_loc);
            }
            if item.exit_ip.is_none() {
                item.exit_ip.clone_from(&fallback_ip);
            }
            item
        })
        .collect()
}
