use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::Duration;

use futures_util::StreamExt as _;
use reqwest::header::{AUTHORIZATION, ETAG, IF_NONE_MATCH, USER_AGENT};
use reqwest::redirect::Policy;
use serde::{Deserialize, Deserializer, Serialize};
use serde_json::json;
use thiserror::Error;
use tokio::sync::{Semaphore, mpsc};
use tokio_tungstenite::connect_async;
use tokio_tungstenite::tungstenite::Message;
use tsubasax_ipc::ControlApiCredentials;
use url::Url;

use crate::core_ssot::CoreSsotClient;
use crate::model::{SubscriptionUserInfo, TsubasaNode, UiOutboundMode};
use crate::tsubasa_uri::{MAX_SUBSCRIPTION_BODY, TsubasaUriError, parse_subscription_body};

const CONTROL_API_TIMEOUT: Duration = Duration::from_secs(10);
const RULESET_UPDATE_TIMEOUT: Duration = Duration::from_secs(90);
const SUBSCRIPTION_FETCH_TIMEOUT: Duration = Duration::from_secs(15);
const MAX_SUBSCRIPTION_REDIRECTS: usize = 5;
const DELAY_TEST_CONCURRENCY: usize = 8;

fn deserialize_null_default<'de, D, T>(deserializer: D) -> Result<T, D::Error>
where
    T: Default + Deserialize<'de>,
    D: Deserializer<'de>,
{
    Ok(Option::<T>::deserialize(deserializer)?.unwrap_or_default())
}

#[derive(Debug, Error)]
pub enum ControlApiError {
    #[error("HTTP 客户端构建失败: {0}")]
    ClientInit(String),
    #[error("Control API 请求失败: {0}")]
    Http(#[from] reqwest::Error),
    #[error("Control API 返回错误状态 HTTP {status}: {body}")]
    Status { status: u16, body: String },
    #[error("Control API 响应解析失败: {0}")]
    Decode(#[from] serde_json::Error),
    #[error("订阅地址无效: {0}")]
    InvalidUrl(String),
    #[error("订阅内容解析失败: {0}")]
    SubscriptionParse(#[from] TsubasaUriError),
    #[error("Core SSOT 订阅解析失败: {0}")]
    CoreSsot(String),
    #[error("WebSocket 连接失败: {0}")]
    WebSocket(String),
}

#[derive(Debug, Clone, Deserialize, Default, PartialEq, Eq)]
pub struct StructuredApiError {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub code: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub message: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub error: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub suggestion: String,
}

impl StructuredApiError {
    #[must_use]
    pub fn primary_message(&self) -> &str {
        let msg = self.message.trim();
        if !msg.is_empty() {
            return msg;
        }
        self.error.trim()
    }
}

impl ControlApiError {
    #[must_use]
    pub const fn is_unauthorized(&self) -> bool {
        matches!(self, Self::Status { status: 401, .. })
    }

    #[must_use]
    pub const fn is_forbidden(&self) -> bool {
        matches!(self, Self::Status { status: 403, .. })
    }

    #[must_use]
    pub const fn is_not_found(&self) -> bool {
        matches!(self, Self::Status { status: 404, .. })
    }

    #[must_use]
    pub fn parse_structured_error(&self) -> Option<StructuredApiError> {
        let Self::Status { body, .. } = self else {
            return None;
        };
        let trimmed = body.trim();
        if !trimmed.starts_with('{') {
            return None;
        }
        let parsed: StructuredApiError = serde_json::from_str(trimmed).ok()?;
        if parsed.code.trim().is_empty()
            && parsed.message.trim().is_empty()
            && parsed.error.trim().is_empty()
        {
            return None;
        }
        Some(parsed)
    }
}

#[derive(Debug, Clone, Deserialize, Serialize, Default)]
pub struct GroupInfo {
    pub tag: String,
    #[serde(
        default,
        rename = "type",
        deserialize_with = "deserialize_null_default"
    )]
    pub group_type: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub display_type: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub now: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub all: Vec<String>,
    #[serde(default)]
    pub udp: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub strategy: String,
    #[serde(default)]
    pub delay_ms: u16,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub delays: BTreeMap<String, u16>,
}

#[derive(Debug, Clone, Deserialize, Default)]
struct GroupsEnvelope {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    groups: Vec<GroupInfo>,
}

#[derive(Debug, Clone, Deserialize, Serialize, Default)]
#[allow(clippy::struct_excessive_bools)]
pub struct PathTelemetry {
    pub id: u8,
    pub active: bool,
    pub dead: bool,
    pub rtt_ms: f64,
    #[serde(default)]
    pub loss_rate: f64,
    pub known: bool,
    #[serde(default)]
    pub loss_in_rate: f64,
    #[serde(default)]
    pub in_known: bool,
    #[serde(default)]
    pub pressed: bool,
    pub sent: u64,
    pub received: u64,
}

#[derive(Debug, Clone, Deserialize, Serialize, Default)]
pub struct HopTelemetry {
    pub hop: i64,
    #[serde(default)]
    pub min_rtt_ms: f64,
    #[serde(default)]
    pub loss_rate: f64,
    #[serde(default)]
    pub btlbw_mbps: f64,
    #[serde(default)]
    pub window_lo: i64,
    #[serde(default)]
    pub window_hi: i64,
}

#[derive(Debug, Clone, Deserialize, Serialize, Default)]
#[allow(clippy::struct_excessive_bools)]
pub struct OutboundTelemetry {
    pub tag: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub channel_mode: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub transport: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub active_transport: String,
    #[serde(default)]
    pub quiesced: bool,
    #[serde(default)]
    pub active_connections: i64,
    #[serde(default)]
    pub open_streams: i64,
    #[serde(default)]
    pub streams_available: bool,
    #[serde(default)]
    pub datagrams_available: bool,
    #[serde(default)]
    pub rtt_ms: f64,
    #[serde(default)]
    pub min_rtt_ms: f64,
    #[serde(default)]
    pub btlbw_mbps: f64,
    #[serde(default)]
    pub loss_rate: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub loss_in_rate: Option<f64>,
    #[serde(default)]
    pub fec_enabled: bool,
    #[serde(default)]
    pub harq_enabled: bool,
    #[serde(default)]
    pub fec_delivered: u64,
    #[serde(default)]
    pub fec_recovered: u64,
    #[serde(default)]
    pub fec_repair_rate: f64,
    #[serde(default)]
    pub max_wire: i64,
    #[serde(default)]
    pub window_lo: i64,
    #[serde(default)]
    pub window_hi: i64,
    #[serde(default)]
    pub bytes_up: u64,
    #[serde(default)]
    pub bytes_down: u64,
    #[serde(default)]
    pub secured: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub active_server: String,
    #[serde(default)]
    pub quiesce_count: u64,
    #[serde(default)]
    pub fallback_count: u64,
    #[serde(default)]
    pub fallback_active: bool,
    #[serde(default)]
    pub http3_downgrade_count: u64,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub paths: Vec<PathTelemetry>,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub hops: Vec<HopTelemetry>,
    #[serde(default)]
    pub score_points: i32,
    #[serde(default)]
    pub score_available: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub scorecard: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub scorecard_updated_at: String,
    #[serde(
        default,
        deserialize_with = "deserialize_null_default",
        skip_serializing_if = "Vec::is_empty"
    )]
    pub look_cut_sites: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SelectorSwitchRequest {
    pub group: String,
    pub target: String,
    #[serde(default = "default_true")]
    pub prewarm: bool,
    #[serde(default)]
    pub force: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timeout_ms: Option<u64>,
}

const fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize, Default, PartialEq, Eq)]
pub struct SelectorSwitchResponse {
    #[serde(default)]
    pub switched: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub previous: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub target: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub reason: String,
}

#[derive(Debug, Clone, Deserialize, Serialize, Default, PartialEq, Eq)]
pub struct TrafficHistoryResponse {
    #[serde(default)]
    pub interval_seconds: u32,
    #[serde(default)]
    pub end_unix: i64,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub up: Vec<i64>,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub down: Vec<i64>,
}

impl TrafficHistoryResponse {
    #[must_use]
    pub fn sample_count(&self) -> usize {
        self.up.len().min(self.down.len())
    }
}

#[derive(Debug, Clone, Deserialize, Default)]
struct TelemetryEnvelope {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    outbounds: Vec<OutboundTelemetry>,
}

#[derive(Debug, Clone, Deserialize, Serialize, Default)]
pub struct RulesetRecord {
    pub tag: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub path: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub url: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub origin: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub sha256: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub etag: String,
    #[serde(default)]
    pub size: i64,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub updated_at: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub last_attempt_at: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub last_error: String,
}

#[derive(Debug, Clone, Deserialize, Serialize, Default)]
pub struct RulesetsSnapshot {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub cadence: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub rulesets: Vec<RulesetRecord>,
}

#[derive(Debug, Clone)]
pub enum RulesetUpdateOutcome {
    Single(RulesetRecord),
    All(RulesetsSnapshot),
}

#[derive(Debug, Clone, Deserialize)]
struct SingleRulesetEnvelope {
    ruleset: RulesetRecord,
}

#[derive(Debug, Clone, Deserialize, Serialize, Default)]
pub struct ConnectionMetadata {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub network: String,
    #[serde(
        default,
        rename = "type",
        deserialize_with = "deserialize_null_default"
    )]
    pub conn_type: String,
    #[serde(
        default,
        rename = "sourceIP",
        deserialize_with = "deserialize_null_default"
    )]
    pub source_ip: String,
    #[serde(
        default,
        rename = "destinationIP",
        deserialize_with = "deserialize_null_default"
    )]
    pub destination_ip: String,
    #[serde(
        default,
        rename = "sourcePort",
        deserialize_with = "deserialize_null_default"
    )]
    pub source_port: String,
    #[serde(
        default,
        rename = "destinationPort",
        deserialize_with = "deserialize_null_default"
    )]
    pub destination_port: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub host: String,
    #[serde(
        default,
        rename = "processPath",
        deserialize_with = "deserialize_null_default"
    )]
    pub process_path: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub process: String,
}

#[derive(Debug, Clone, Deserialize, Serialize, Default)]
pub struct ActiveConnection {
    pub id: String,
    #[serde(default)]
    pub metadata: ConnectionMetadata,
    #[serde(default)]
    pub upload: u64,
    #[serde(default)]
    pub download: u64,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub start: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub chains: Vec<String>,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub rule: String,
    #[serde(
        default,
        rename = "rulePayload",
        deserialize_with = "deserialize_null_default"
    )]
    pub rule_payload: String,
}

impl ActiveConnection {
    #[must_use]
    pub fn display_target(&self) -> String {
        let host = if self.metadata.host.is_empty() {
            &self.metadata.destination_ip
        } else {
            &self.metadata.host
        };
        if self.metadata.destination_port.is_empty() {
            host.clone()
        } else {
            format!("{host}:{}", self.metadata.destination_port)
        }
    }

    #[must_use]
    pub fn display_process(&self) -> &str {
        if !self.metadata.process.is_empty() {
            return &self.metadata.process;
        }
        if !self.metadata.process_path.is_empty() {
            return self
                .metadata
                .process_path
                .rsplit(['\\', '/'])
                .next()
                .unwrap_or(&self.metadata.process_path);
        }
        "-"
    }

    #[must_use]
    pub fn display_rule(&self) -> String {
        if self.rule_payload.is_empty() {
            self.rule.clone()
        } else {
            format!("{} ({})", self.rule, self.rule_payload)
        }
    }

    #[must_use]
    pub fn display_chain(&self) -> String {
        if self.chains.is_empty() {
            "-".to_string()
        } else {
            self.chains.join(" -> ")
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct CloseConnectionsByRuleRequest {
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub kind: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub pattern: String,
}

#[derive(Debug, Clone, Deserialize, Serialize, Default, PartialEq, Eq)]
pub struct CloseConnectionsByRuleResponse {
    #[serde(default)]
    pub closed: usize,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub closed_ids: Vec<String>,
}

#[derive(Debug, Clone, Deserialize, Serialize, Default, PartialEq, Eq)]
pub struct RuleTryResult {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub domain: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub ip: String,
    #[serde(default)]
    pub port: u16,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub network: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub mode: String,
    #[serde(default)]
    pub matched: bool,
    #[serde(default)]
    pub rule_index: i32,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub rule: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub action: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub outbound: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub resolved_outbound: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub chain: Vec<String>,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub dns_server: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub dns_rule: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub dns_action: String,
}

#[derive(Debug, Clone, Deserialize, Serialize, Default, PartialEq, Eq)]
pub struct DnsDecisionRecord {
    #[serde(default)]
    pub id: u64,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub timestamp: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub domain: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub query_type: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub server: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub server_type: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub rcode: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub answers: Vec<String>,
    #[serde(default)]
    pub is_fakeip: bool,
    #[serde(default)]
    pub latency_ms: u64,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub matched_rule: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub action: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub outbound: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub resolved_outbound: String,
}

#[derive(Debug, Clone, Deserialize, Serialize, Default, PartialEq, Eq)]
pub struct DnsDecisionsSnapshot {
    #[serde(default)]
    pub capacity: usize,
    #[serde(default)]
    pub count: usize,
    #[serde(default)]
    pub low_memory: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub decisions: Vec<DnsDecisionRecord>,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default, PartialEq, Eq)]
pub struct CustomRulesetSourceInput {
    pub tag: String,
    pub url: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub format: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub sha256: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub sha256_url: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default, PartialEq, Eq)]
pub struct RulesetSyncPayload {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dir: Option<String>,
    #[serde(default)]
    pub include_builtin: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub custom_sources: Vec<CustomRulesetSourceInput>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tags: Vec<String>,
}

#[derive(Debug, Clone, Deserialize, Serialize, Default)]
pub struct RulesetSyncResponse {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub rulesets: Vec<RulesetRecord>,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub errors: BTreeMap<String, String>,
}

#[derive(Debug, Clone, Deserialize, Serialize, Default)]
pub struct ConnectionsSnapshot {
    #[serde(default, rename = "downloadTotal")]
    pub download_total: u64,
    #[serde(default, rename = "uploadTotal")]
    pub upload_total: u64,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub connections: Vec<ActiveConnection>,
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, Default, PartialEq, Eq)]
pub struct TrafficTick {
    #[serde(default)]
    pub up: u64,
    #[serde(default)]
    pub down: u64,
}

#[derive(Debug, Clone, Deserialize, Serialize, Default)]
pub struct StreamLogEvent {
    #[serde(
        default,
        rename = "type",
        deserialize_with = "deserialize_null_default"
    )]
    pub level: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub payload: String,
}

#[derive(Debug, Clone, Deserialize)]
struct DelayResponse {
    delay: u16,
}

#[derive(Clone)]
pub struct ControlApiClient {
    base_url: String,
    ws_base_url: String,
    bearer_token: String,
    http: reqwest::Client,
}

impl std::fmt::Debug for ControlApiClient {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ControlApiClient")
            .field("base_url", &self.base_url)
            .field("ws_base_url", &self.ws_base_url)
            .field("bearer_token", &"[REDACTED]")
            .finish_non_exhaustive()
    }
}

impl ControlApiClient {
    pub fn new(creds: &ControlApiCredentials) -> Result<Self, ControlApiError> {
        Self::from_addr_and_token(&creds.addr, &creds.bearer_token)
    }

    pub fn from_addr_and_token(addr: &str, token: &str) -> Result<Self, ControlApiError> {
        let trimmed = addr.trim().trim_end_matches('/');
        let base_url = if trimmed.starts_with("http://") || trimmed.starts_with("https://") {
            trimmed.to_string()
        } else {
            format!("http://{trimmed}")
        };
        let ws_base_url = base_url
            .replacen("http://", "ws://", 1)
            .replacen("https://", "wss://", 1);

        // Disable system proxy lookup so loopback Control API calls never loop through mixed-in.
        let http = reqwest::Client::builder()
            .no_proxy()
            .timeout(CONTROL_API_TIMEOUT)
            .build()
            .map_err(|err| ControlApiError::ClientInit(err.to_string()))?;

        Ok(Self {
            base_url,
            ws_base_url,
            bearer_token: token.to_string(),
            http,
        })
    }

    fn auth_header(&self) -> String {
        format!("Bearer {}", self.bearer_token)
    }

    #[must_use]
    pub fn metrics_url(&self) -> String {
        format!("{}/metrics", self.base_url)
    }

    pub async fn patch_outbound_mode(&self, mode: UiOutboundMode) -> Result<(), ControlApiError> {
        let url = format!("{}/configs", self.base_url);
        let resp = self
            .http
            .patch(&url)
            .header(AUTHORIZATION, self.auth_header())
            .json(&json!({ "mode": mode.as_clash_mode() }))
            .send()
            .await?;
        check_empty_status(resp).await
    }

    pub async fn get_groups(&self) -> Result<Vec<GroupInfo>, ControlApiError> {
        let url = format!("{}/tsubasax/groups", self.base_url);
        let resp = self
            .http
            .get(&url)
            .header(AUTHORIZATION, self.auth_header())
            .send()
            .await?;
        let envelope: GroupsEnvelope = decode_json_status(resp).await?;
        Ok(envelope.groups)
    }

    pub async fn select_group_member(
        &self,
        group_tag: &str,
        member_tag: &str,
    ) -> Result<(), ControlApiError> {
        let encoded_group = encode_path_segment(group_tag);
        let url = format!("{}/proxies/{encoded_group}", self.base_url);
        let resp = self
            .http
            .put(&url)
            .header(AUTHORIZATION, self.auth_header())
            .json(&json!({ "name": member_tag }))
            .send()
            .await?;
        check_empty_status(resp).await
    }

    pub async fn switch_selector_outbound(
        &self,
        req: &SelectorSwitchRequest,
    ) -> Result<SelectorSwitchResponse, ControlApiError> {
        let url = format!("{}/tsubasax/selector/switch", self.base_url);
        let resp = self
            .http
            .post(&url)
            .header(AUTHORIZATION, self.auth_header())
            .json(req)
            .send()
            .await?;
        decode_json_status_redacted(resp).await
    }

    pub async fn test_proxy_delay(
        &self,
        proxy_name: &str,
        test_url: &str,
        timeout_ms: u32,
    ) -> Result<u16, ControlApiError> {
        let encoded = encode_path_segment(proxy_name);
        let mut url = Url::parse(&format!("{}/proxies/{encoded}/delay", self.base_url))
            .map_err(|err| ControlApiError::InvalidUrl(err.to_string()))?;
        url.query_pairs_mut()
            .append_pair("url", test_url)
            .append_pair("timeout", &timeout_ms.to_string());
        let resp = self
            .http
            .get(url)
            .header(AUTHORIZATION, self.auth_header())
            .send()
            .await?;
        let body: DelayResponse = decode_json_status(resp).await?;
        Ok(body.delay)
    }

    pub async fn test_nodes_concurrently(
        &self,
        node_names: &[String],
        test_url: &str,
        timeout_ms: u32,
    ) -> BTreeMap<String, Option<u16>> {
        let sem = Arc::new(Semaphore::new(DELAY_TEST_CONCURRENCY));
        let mut set = tokio::task::JoinSet::new();
        for name in node_names {
            let client = self.clone();
            let sem_clone = Arc::clone(&sem);
            let name_owned = name.clone();
            let url_owned = test_url.to_string();
            set.spawn(async move {
                let Ok(_permit) = sem_clone.acquire_owned().await else {
                    return (name_owned, None);
                };
                let started = std::time::Instant::now();
                let delay = match client
                    .test_proxy_delay(&name_owned, &url_owned, timeout_ms)
                    .await
                {
                    Ok(ms) => {
                        tracing::info!(
                            event = "proxy_delay_probe_ok",
                            proxy = %name_owned,
                            delay_ms = ms,
                            elapsed_ms = started.elapsed().as_millis(),
                            "proxy delay probe succeeded"
                        );
                        Some(ms)
                    }
                    Err(err) => {
                        tracing::warn!(
                            event = "proxy_delay_probe_failed",
                            proxy = %name_owned,
                            elapsed_ms = started.elapsed().as_millis(),
                            error = %err,
                            "proxy delay probe failed"
                        );
                        None
                    }
                };
                (name_owned, delay)
            });
        }

        let mut results = BTreeMap::new();
        while let Some(joined) = set.join_next().await {
            if let Ok((name, delay)) = joined {
                results.insert(name, delay);
            }
        }
        results
    }

    pub async fn get_tsubasa_telemetry(
        &self,
        tag: Option<&str>,
    ) -> Result<Vec<OutboundTelemetry>, ControlApiError> {
        let mut url = Url::parse(&format!("{}/tsubasax/tsubasa/telemetry", self.base_url))
            .map_err(|err| ControlApiError::InvalidUrl(err.to_string()))?;
        if let Some(tag) = tag.filter(|s| !s.is_empty()) {
            url.query_pairs_mut().append_pair("tag", tag);
        }
        let resp = self
            .http
            .get(url)
            .header(AUTHORIZATION, self.auth_header())
            .send()
            .await?;
        let envelope: TelemetryEnvelope = decode_json_status(resp).await?;
        Ok(envelope.outbounds)
    }

    pub async fn get_rulesets(&self) -> Result<RulesetsSnapshot, ControlApiError> {
        let url = format!("{}/tsubasax/rulesets", self.base_url);
        let resp = self
            .http
            .get(&url)
            .header(AUTHORIZATION, self.auth_header())
            .send()
            .await?;
        decode_json_status(resp).await
    }

    /// Triggers `.srs` ruleset update via `POST /tsubasax/rulesets/update` (up to 90s timeout).
    /// Handles both single-tag (`{"ruleset": Record}`) and all-tags (`{"rulesets": [...]}`) responses.
    pub async fn update_rulesets(
        &self,
        tag: Option<&str>,
    ) -> Result<RulesetUpdateOutcome, ControlApiError> {
        let mut url = Url::parse(&format!("{}/tsubasax/rulesets/update", self.base_url))
            .map_err(|err| ControlApiError::InvalidUrl(err.to_string()))?;
        let single_tag = tag.filter(|s| !s.is_empty());
        if let Some(t) = single_tag {
            url.query_pairs_mut().append_pair("tag", t);
        }
        let resp = self
            .http
            .post(url)
            .timeout(RULESET_UPDATE_TIMEOUT)
            .header(AUTHORIZATION, self.auth_header())
            .send()
            .await?;
        let status = resp.status();
        let text = resp.text().await?;
        if !status.is_success() {
            return Err(ControlApiError::Status {
                status: status.as_u16(),
                body: text,
            });
        }
        if single_tag.is_some()
            && let Ok(single) = serde_json::from_str::<SingleRulesetEnvelope>(&text)
        {
            return Ok(RulesetUpdateOutcome::Single(single.ruleset));
        }
        let snap: RulesetsSnapshot = serde_json::from_str(&text)?;
        Ok(RulesetUpdateOutcome::All(snap))
    }

    pub async fn get_connections(&self) -> Result<ConnectionsSnapshot, ControlApiError> {
        let url = format!("{}/connections", self.base_url);
        let resp = self
            .http
            .get(&url)
            .header(AUTHORIZATION, self.auth_header())
            .send()
            .await?;
        decode_json_status(resp).await
    }

    pub async fn close_connection(&self, id: &str) -> Result<(), ControlApiError> {
        let encoded = encode_path_segment(id);
        let url = format!("{}/connections/{encoded}", self.base_url);
        let resp = self
            .http
            .delete(&url)
            .header(AUTHORIZATION, self.auth_header())
            .send()
            .await?;
        check_empty_status(resp).await
    }

    pub async fn close_all_connections(&self) -> Result<(), ControlApiError> {
        let url = format!("{}/connections", self.base_url);
        let resp = self
            .http
            .delete(&url)
            .header(AUTHORIZATION, self.auth_header())
            .send()
            .await?;
        check_empty_status(resp).await
    }

    pub async fn close_connections_by_rule(
        &self,
        req: &CloseConnectionsByRuleRequest,
    ) -> Result<CloseConnectionsByRuleResponse, ControlApiError> {
        let url = format!("{}/tsubasax/connections/close-by-rule", self.base_url);
        let resp = self
            .http
            .post(&url)
            .header(AUTHORIZATION, self.auth_header())
            .json(req)
            .send()
            .await?;
        decode_json_status(resp).await
    }

    pub async fn try_rule(
        &self,
        domain: &str,
        ip: &str,
        port: u16,
        network: &str,
        process: &str,
    ) -> Result<RuleTryResult, ControlApiError> {
        let mut url = Url::parse(&format!("{}/tsubasax/rules/try", self.base_url))
            .map_err(|err| ControlApiError::InvalidUrl(err.to_string()))?;
        {
            let mut pairs = url.query_pairs_mut();
            if !domain.trim().is_empty() {
                pairs.append_pair("domain", domain.trim());
            }
            if !ip.trim().is_empty() {
                pairs.append_pair("ip", ip.trim());
            }
            if port > 0 {
                pairs.append_pair("port", &port.to_string());
            }
            if !network.trim().is_empty() {
                pairs.append_pair("network", network.trim());
            }
            if !process.trim().is_empty() {
                pairs.append_pair("process", process.trim());
            }
        }
        let resp = self
            .http
            .get(url)
            .header(AUTHORIZATION, self.auth_header())
            .send()
            .await?;
        decode_json_status(resp).await
    }

    pub async fn get_dns_decisions(
        &self,
        limit: Option<usize>,
        query: Option<&str>,
    ) -> Result<DnsDecisionsSnapshot, ControlApiError> {
        let mut url = Url::parse(&format!("{}/tsubasax/dns/decisions", self.base_url))
            .map_err(|err| ControlApiError::InvalidUrl(err.to_string()))?;
        {
            let mut pairs = url.query_pairs_mut();
            if let Some(lim) = limit {
                pairs.append_pair("limit", &lim.to_string());
            }
            if let Some(q) = query.map(str::trim).filter(|s| !s.is_empty()) {
                pairs.append_pair("q", q);
            }
        }
        let resp = self
            .http
            .get(url)
            .header(AUTHORIZATION, self.auth_header())
            .send()
            .await?;
        decode_json_status(resp).await
    }

    pub async fn clear_dns_decisions(&self) -> Result<(), ControlApiError> {
        let url = format!("{}/tsubasax/dns/decisions", self.base_url);
        let resp = self
            .http
            .delete(&url)
            .header(AUTHORIZATION, self.auth_header())
            .send()
            .await?;
        check_empty_status(resp).await
    }

    pub async fn sync_rulesets(
        &self,
        payload: &RulesetSyncPayload,
    ) -> Result<RulesetSyncResponse, ControlApiError> {
        let url = format!("{}/tsubasax/rulesets/sync", self.base_url);
        let resp = self
            .http
            .post(&url)
            .timeout(RULESET_UPDATE_TIMEOUT)
            .header(AUTHORIZATION, self.auth_header())
            .json(payload)
            .send()
            .await?;
        decode_json_status(resp).await
    }

    pub async fn delete_custom_ruleset(&self, tag: &str) -> Result<(), ControlApiError> {
        let mut url = Url::parse(&format!("{}/tsubasax/rulesets", self.base_url))
            .map_err(|err| ControlApiError::InvalidUrl(err.to_string()))?;
        url.query_pairs_mut().append_pair("tag", tag.trim());
        let resp = self
            .http
            .delete(url)
            .header(AUTHORIZATION, self.auth_header())
            .send()
            .await?;
        check_empty_status(resp).await
    }

    pub async fn get_mesh_status(&self) -> Result<MeshStatusResponse, ControlApiError> {
        let resp = self
            .http
            .get(format!("{}/tsubasax/mesh/status", self.base_url))
            .header(AUTHORIZATION, self.auth_header())
            .send()
            .await?;
        decode_json_status_redacted(resp).await
    }

    pub async fn mesh_create(
        &self,
        req: &MeshCreateRequest,
    ) -> Result<MeshCreateResponse, ControlApiError> {
        let resp = self
            .http
            .post(format!("{}/tsubasax/mesh/create", self.base_url))
            .header(AUTHORIZATION, self.auth_header())
            .json(req)
            .send()
            .await?;
        decode_json_status_redacted(resp).await
    }

    pub async fn mesh_join(
        &self,
        req: &MeshJoinRequest,
    ) -> Result<MeshJoinResponse, ControlApiError> {
        let resp = self
            .http
            .post(format!("{}/tsubasax/mesh/join", self.base_url))
            .header(AUTHORIZATION, self.auth_header())
            .json(req)
            .send()
            .await?;
        decode_json_status_redacted(resp).await
    }

    pub async fn mesh_invite(
        &self,
        req: &MeshInviteRequest,
    ) -> Result<MeshLineResponse, ControlApiError> {
        let resp = self
            .http
            .post(format!("{}/tsubasax/mesh/invite", self.base_url))
            .header(AUTHORIZATION, self.auth_header())
            .json(req)
            .send()
            .await?;
        decode_json_status_redacted(resp).await
    }

    pub async fn mesh_share(
        &self,
        req: &MeshShareRequest,
    ) -> Result<MeshLineResponse, ControlApiError> {
        let resp = self
            .http
            .post(format!("{}/tsubasax/mesh/share", self.base_url))
            .header(AUTHORIZATION, self.auth_header())
            .json(req)
            .send()
            .await?;
        decode_json_status_redacted(resp).await
    }

    pub async fn mesh_change(&self, req: &MeshChangeRequest) -> Result<(), ControlApiError> {
        let resp = self
            .http
            .post(format!("{}/tsubasax/mesh/change", self.base_url))
            .header(AUTHORIZATION, self.auth_header())
            .json(req)
            .send()
            .await?;
        check_empty_status_redacted(resp).await
    }

    pub async fn mesh_revoke(
        &self,
        req: &MeshRevokeRequest,
    ) -> Result<MeshRevokeResponse, ControlApiError> {
        let resp = self
            .http
            .post(format!("{}/tsubasax/mesh/revoke", self.base_url))
            .header(AUTHORIZATION, self.auth_header())
            .json(req)
            .send()
            .await?;
        decode_json_status_redacted(resp).await
    }

    pub async fn mesh_leave(
        &self,
        req: &MeshLeaveRequest,
    ) -> Result<MeshLeaveResponse, ControlApiError> {
        let resp = self
            .http
            .post(format!("{}/tsubasax/mesh/leave", self.base_url))
            .header(AUTHORIZATION, self.auth_header())
            .json(req)
            .send()
            .await?;
        decode_json_status_redacted(resp).await
    }

    pub async fn get_mesh_node_things(
        &self,
        node_name: &str,
        network: Option<&str>,
    ) -> Result<MeshNodeThingsResponse, ControlApiError> {
        let mut url = Url::parse(&format!("{}/tsubasax/mesh/nodes", self.base_url))
            .map_err(|err| ControlApiError::InvalidUrl(err.to_string()))?;
        if let Ok(mut segments) = url.path_segments_mut() {
            segments.push(node_name.trim());
            segments.push("things");
        }
        if let Some(net) = network.map(str::trim).filter(|s| !s.is_empty()) {
            url.query_pairs_mut().append_pair("network", net);
        }
        let resp = self
            .http
            .get(url)
            .header(AUTHORIZATION, self.auth_header())
            .send()
            .await?;
        decode_json_status_redacted(resp).await
    }

    fn build_mesh_remote_url(
        &self,
        node_name: &str,
        action: &str,
        network: Option<&str>,
    ) -> Result<Url, ControlApiError> {
        let mut url = Url::parse(&format!("{}/tsubasax/mesh/remote", self.base_url))
            .map_err(|err| ControlApiError::InvalidUrl(err.to_string()))?;
        if let Ok(mut segments) = url.path_segments_mut() {
            segments.push(node_name.trim());
            segments.push(action);
        }
        if let Some(net) = network.map(str::trim).filter(|s| !s.is_empty()) {
            url.query_pairs_mut().append_pair("network", net);
        }
        Ok(url)
    }

    pub async fn mesh_remote_status(
        &self,
        node_name: &str,
        network: Option<&str>,
    ) -> Result<MeshRemoteStatusResponse, ControlApiError> {
        let url = self.build_mesh_remote_url(node_name, "status", network)?;
        let resp = self
            .http
            .get(url)
            .header(AUTHORIZATION, self.auth_header())
            .send()
            .await?;
        decode_json_status_redacted(resp).await
    }

    pub async fn mesh_remote_proxies(
        &self,
        node_name: &str,
        network: Option<&str>,
    ) -> Result<MeshRemoteProxiesResponse, ControlApiError> {
        let url = self.build_mesh_remote_url(node_name, "proxies", network)?;
        let resp = self
            .http
            .get(url)
            .header(AUTHORIZATION, self.auth_header())
            .send()
            .await?;
        decode_json_status_redacted(resp).await
    }

    pub async fn mesh_remote_connections(
        &self,
        node_name: &str,
        network: Option<&str>,
    ) -> Result<MeshRemoteConnectionsResponse, ControlApiError> {
        let url = self.build_mesh_remote_url(node_name, "connections", network)?;
        let resp = self
            .http
            .get(url)
            .header(AUTHORIZATION, self.auth_header())
            .send()
            .await?;
        decode_json_status_redacted(resp).await
    }

    pub async fn mesh_remote_switch(
        &self,
        node_name: &str,
        network: Option<&str>,
        req: &MeshRemoteSwitchRequest,
    ) -> Result<MeshRemoteSwitchResponse, ControlApiError> {
        let url = self.build_mesh_remote_url(node_name, "switch", network)?;
        let resp = self
            .http
            .post(url)
            .header(AUTHORIZATION, self.auth_header())
            .json(req)
            .send()
            .await?;
        decode_json_status_redacted(resp).await
    }

    pub async fn mesh_remote_server_summary(
        &self,
        node_name: &str,
        network: Option<&str>,
    ) -> Result<MeshRemoteServerSummary, ControlApiError> {
        let mut users_url = Url::parse(&format!("{}/tsubasax/mesh/remote", self.base_url))
            .map_err(|err| ControlApiError::InvalidUrl(err.to_string()))?;
        if let Ok(mut segments) = users_url.path_segments_mut() {
            segments.push(node_name.trim());
            segments.push("v1");
            segments.push("users");
        }
        let mut flows_url = Url::parse(&format!("{}/tsubasax/mesh/remote", self.base_url))
            .map_err(|err| ControlApiError::InvalidUrl(err.to_string()))?;
        if let Ok(mut segments) = flows_url.path_segments_mut() {
            segments.push(node_name.trim());
            segments.push("v1");
            segments.push("flows");
        }
        if let Some(net) = network.map(str::trim).filter(|s| !s.is_empty()) {
            users_url.query_pairs_mut().append_pair("network", net);
            flows_url.query_pairs_mut().append_pair("network", net);
        }

        let (users_res, flows_res) = tokio::join!(
            self.http
                .get(users_url)
                .header(AUTHORIZATION, self.auth_header())
                .send(),
            self.http
                .get(flows_url)
                .header(AUTHORIZATION, self.auth_header())
                .send(),
        );
        let users_val: serde_json::Value = decode_json_status_redacted(users_res?).await?;
        let flows_val: serde_json::Value = match flows_res {
            Ok(resp) => decode_json_status_redacted(resp)
                .await
                .unwrap_or(serde_json::Value::Null),
            Err(_) => serde_json::Value::Null,
        };
        Ok(MeshRemoteServerSummary {
            users_count: count_json_items(&users_val, &["users", "items"]),
            flows_count: count_json_items(&flows_val, &["flows", "items"]),
        })
    }

    pub async fn get_traffic_history(&self) -> Result<TrafficHistoryResponse, ControlApiError> {
        let url = format!("{}/tsubasax/traffic-history", self.base_url);
        let resp = self
            .http
            .get(&url)
            .header(AUTHORIZATION, self.auth_header())
            .send()
            .await?;
        decode_json_status_redacted(resp).await
    }

    pub async fn stream_traffic(
        &self,
        tx: mpsc::Sender<TrafficTick>,
    ) -> Result<(), ControlApiError> {
        let ws_url = self.build_ws_url("/traffic", &[])?;
        let (mut ws, _) = connect_async(ws_url.as_str())
            .await
            .map_err(|err| ControlApiError::WebSocket(err.to_string()))?;

        while let Some(msg) = ws.next().await {
            let msg = msg.map_err(|err| ControlApiError::WebSocket(err.to_string()))?;
            match msg {
                Message::Text(text) => {
                    if let Ok(tick) = serde_json::from_str::<TrafficTick>(&text)
                        && tx.send(tick).await.is_err()
                    {
                        break;
                    }
                }
                Message::Close(_) => break,
                _ => {}
            }
        }
        Ok(())
    }

    pub async fn stream_logs(
        &self,
        level: &str,
        tx: mpsc::Sender<StreamLogEvent>,
    ) -> Result<(), ControlApiError> {
        let ws_url = self.build_ws_url("/logs", &[("level", level)])?;
        let (mut ws, _) = connect_async(ws_url.as_str())
            .await
            .map_err(|err| ControlApiError::WebSocket(err.to_string()))?;

        while let Some(msg) = ws.next().await {
            let msg = msg.map_err(|err| ControlApiError::WebSocket(err.to_string()))?;
            match msg {
                Message::Text(text) => {
                    if let Ok(event) = serde_json::from_str::<StreamLogEvent>(&text)
                        && tx.send(event).await.is_err()
                    {
                        break;
                    }
                }
                Message::Close(_) => break,
                _ => {}
            }
        }
        Ok(())
    }

    fn build_ws_url(
        &self,
        path: &str,
        extra_params: &[(&str, &str)],
    ) -> Result<Url, ControlApiError> {
        let mut url = Url::parse(&format!("{}{path}", self.ws_base_url))
            .map_err(|err| ControlApiError::InvalidUrl(err.to_string()))?;
        {
            let mut pairs = url.query_pairs_mut();
            pairs.append_pair("token", &self.bearer_token);
            for (k, v) in extra_params {
                pairs.append_pair(k, v);
            }
        }
        Ok(url)
    }
}

#[derive(Debug, Clone, Deserialize, Serialize, Default, PartialEq)]
pub struct MeshShareGrant {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub of: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub what: String,
}

#[derive(Debug, Clone, Deserialize, Serialize, Default, PartialEq)]
pub struct MeshPeerLink {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub to: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub name: String,
    #[serde(default)]
    pub rtt_ms: f64,
    #[serde(default)]
    pub loss: f64,
    #[serde(default)]
    pub rate_mbps: f64,
    #[serde(default)]
    pub via: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub by: String,
}

#[derive(Debug, Clone, Deserialize, Serialize, Default, PartialEq)]
pub struct MeshPeerNode {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub id: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub name: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub can: String,
    #[serde(default)]
    pub rank: i64,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub by: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub inside: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub behind: Vec<String>,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub signed_at: Vec<String>,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub at: Vec<String>,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub runs: String,
    #[serde(default)]
    pub said: u64,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub links: Vec<MeshPeerLink>,
    #[serde(default)]
    pub guest: bool,
    #[serde(default)]
    pub revoked: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub only: Vec<MeshShareGrant>,
}

impl MeshPeerNode {
    #[must_use]
    pub fn can_has_token(&self, token: &str) -> bool {
        self.can
            .split(|c: char| c.is_whitespace() || c == ',')
            .any(|part| !part.is_empty() && part.eq_ignore_ascii_case(token))
    }

    #[must_use]
    pub fn is_revoked(&self) -> bool {
        // Upstream tsubasa/mesh serializes mesh.Revoked as "out".
        self.revoked || self.can_has_token("out") || self.can_has_token("revoked")
    }

    #[must_use]
    pub fn has_synced_name(&self) -> bool {
        !self.name.trim().is_empty()
    }

    #[must_use]
    pub fn short_id(&self) -> String {
        self.id.trim().chars().take(8).collect()
    }
}

#[derive(Debug, Clone, Deserialize, Serialize, Default, PartialEq)]
pub struct MeshInvitation {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub id: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub can: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub until: String,
    #[serde(default)]
    pub guest: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub only: Vec<MeshShareGrant>,
}

#[derive(Debug, Clone, Deserialize, Serialize, Default, PartialEq, Eq)]
pub struct MeshExitSummary {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub id: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub name: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub network: String,
    #[serde(default)]
    pub relay_eligible: bool,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq)]
pub struct MeshNetworkView {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub id: String,
    #[serde(default)]
    pub is_share: bool,
    #[serde(
        rename = "self",
        default,
        deserialize_with = "deserialize_null_default"
    )]
    pub self_id: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub self_name: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub digest: String,
    #[serde(default)]
    pub sent: u64,
    #[serde(default)]
    pub handed_on_bytes: u64,
    #[serde(rename = "in", default = "default_true")]
    pub is_in: bool,
    #[serde(default)]
    pub late: bool,
    #[serde(default)]
    pub has_public_anchor: Option<bool>,
    #[serde(default)]
    pub can_manage: Option<bool>,
    #[serde(default)]
    pub pending_peer_count: usize,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub inside: Vec<String>,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub nodes: Vec<MeshPeerNode>,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub invitations: Vec<MeshInvitation>,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub exits: Vec<MeshExitSummary>,
}

impl Default for MeshNetworkView {
    fn default() -> Self {
        Self {
            id: String::new(),
            is_share: false,
            self_id: String::new(),
            self_name: String::new(),
            digest: String::new(),
            sent: 0,
            handed_on_bytes: 0,
            is_in: true,
            late: false,
            has_public_anchor: None,
            can_manage: None,
            pending_peer_count: 0,
            inside: Vec::new(),
            nodes: Vec::new(),
            invitations: Vec::new(),
            exits: Vec::new(),
        }
    }
}

impl MeshNetworkView {
    pub fn active_nodes(&self) -> impl Iterator<Item = &MeshPeerNode> {
        self.nodes.iter().filter(|n| !n.is_revoked())
    }

    #[must_use]
    pub fn self_node(&self) -> Option<&MeshPeerNode> {
        if self.self_id.is_empty() {
            return None;
        }
        self.nodes.iter().find(|n| n.id == self.self_id)
    }

    #[must_use]
    pub fn effective_has_public_anchor(&self) -> bool {
        self.has_public_anchor.unwrap_or_else(|| {
            self.nodes
                .iter()
                .any(|n| !n.is_revoked() && (!n.at.is_empty() || !n.signed_at.is_empty()))
        })
    }

    #[must_use]
    pub fn effective_can_manage(&self) -> bool {
        self.can_manage.unwrap_or_else(|| {
            self.is_in
                && self.self_node().is_some_and(|n| {
                    !n.is_revoked()
                        && !n.can_has_token("invited")
                        && (n.can_has_token("admit")
                            || n.can_has_token("admin")
                            || n.can_has_token("own"))
                })
        })
    }

    #[must_use]
    pub fn effective_pending_peer_count(&self) -> usize {
        if self.pending_peer_count > 0 {
            return self.pending_peer_count;
        }
        self.nodes
            .iter()
            .filter(|n| {
                n.id != self.self_id
                    && !n.is_revoked()
                    && (n.name.trim().is_empty() || n.inside.trim().is_empty())
            })
            .count()
    }
}

#[derive(Debug, Clone, Deserialize, Serialize, Default, PartialEq)]
#[allow(clippy::struct_excessive_bools)]
pub struct MeshStatusResponse {
    #[serde(default)]
    pub configured: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub endpoint: String,
    #[serde(default)]
    pub running: bool,
    #[serde(default)]
    pub provider_mode: bool,
    #[serde(default)]
    pub low_memory: bool,
    #[serde(default)]
    pub enable_dht: bool,
    #[serde(default)]
    pub primary: Option<MeshNetworkView>,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub shares: Vec<MeshNetworkView>,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub exits: Vec<MeshExitSummary>,
}

#[derive(Debug, Clone, Serialize, Default)]
pub struct MeshCreateRequest {
    #[serde(skip_serializing_if = "String::is_empty")]
    pub name: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub can: String,
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct MeshCreateResponse {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub owner_key: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub network: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub name: String,
    #[serde(
        rename = "self",
        default,
        deserialize_with = "deserialize_null_default"
    )]
    pub self_id: String,
}

#[derive(Debug, Clone, Serialize, Default)]
pub struct MeshJoinRequest {
    pub line: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub name: String,
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct MeshJoinResponse {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub kind: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub id: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub name: String,
}

#[derive(Debug, Clone, Serialize, Default)]
pub struct MeshInviteRequest {
    #[serde(skip_serializing_if = "String::is_empty")]
    pub can: String,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub at: Vec<String>,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub owner_key: String,
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct MeshLineResponse {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub line: String,
}

#[derive(Debug, Clone, Serialize, Default)]
pub struct MeshShareRequest {
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub targets: Vec<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub only: Vec<MeshShareGrant>,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub owner_key: String,
}

#[derive(Debug, Clone, Serialize, Default)]
pub struct MeshChangeRequest {
    pub who: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub name: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub can: String,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub behind: Vec<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub at: Vec<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub only: Vec<MeshShareGrant>,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub owner_key: String,
}

#[derive(Debug, Clone, Serialize, Default)]
pub struct MeshRevokeRequest {
    pub who: String,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub stay: Vec<String>,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub owner_key: String,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub dry_run: bool,
}

#[derive(Debug, Clone, Deserialize, Default, PartialEq, Eq)]
pub struct MeshRevokedMachine {
    #[serde(rename = "ID", default, deserialize_with = "deserialize_null_default")]
    pub id: String,
    #[serde(
        rename = "Name",
        default,
        deserialize_with = "deserialize_null_default"
    )]
    pub name: String,
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct MeshRevokeResponse {
    #[serde(default)]
    pub ok: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub with: Vec<MeshRevokedMachine>,
}

#[derive(Debug, Clone, Serialize, Default)]
pub struct MeshLeaveRequest {
    #[serde(skip_serializing_if = "String::is_empty")]
    pub id: String,
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct MeshLeaveResponse {
    #[serde(default)]
    pub ok: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub id: String,
}

#[derive(Debug, Clone, Deserialize, Serialize, Default, PartialEq, Eq)]
pub struct MeshServiceThing {
    #[serde(default)]
    pub port: u16,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub program: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub speaks: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub title: String,
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct MeshNodeThingsResponse {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub node: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub things: Vec<MeshServiceThing>,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct MeshRemoteStatusResponse {
    #[serde(default)]
    pub running: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub self_name: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub version: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub mode: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub selected_default: String,
    #[serde(default)]
    pub active_connections: usize,
    #[serde(default)]
    pub upload_total: u64,
    #[serde(default)]
    pub download_total: u64,
    #[serde(default)]
    pub allow_remote_manage: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub pending_commit_id: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub groups: Vec<GroupInfo>,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct MeshRemoteProxiesResponse {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub groups: Vec<GroupInfo>,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct MeshRemoteConnectionsResponse {
    #[serde(default, alias = "totalCount")]
    pub total_count: usize,
    #[serde(default, alias = "uploadTotal")]
    pub upload_total: u64,
    #[serde(default, alias = "downloadTotal")]
    pub download_total: u64,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub connections: Vec<ActiveConnection>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct MeshRemoteSwitchRequest {
    pub group: String,
    pub target: String,
    #[serde(default = "default_true")]
    pub prewarm: bool,
    #[serde(default)]
    pub force: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timeout_ms: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default, PartialEq, Eq)]
pub struct MeshRemoteSwitchResponse {
    #[serde(default)]
    pub switched: bool,
    #[serde(default)]
    pub confirmed: bool,
    #[serde(default)]
    pub rolled_back: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub commit_id: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub previous: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub target: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub reason: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default, PartialEq, Eq)]
pub struct MeshRemoteServerSummary {
    pub users_count: usize,
    pub flows_count: usize,
}

fn count_json_items(val: &serde_json::Value, keys: &[&str]) -> usize {
    if let Some(arr) = val.as_array() {
        return arr.len();
    }
    if let Some(obj) = val.as_object() {
        for key in keys {
            if let Some(arr) = obj.get(*key).and_then(serde_json::Value::as_array) {
                return arr.len();
            }
            if let Some(n) = obj.get(*key).and_then(serde_json::Value::as_u64) {
                return usize::try_from(n).unwrap_or(usize::MAX);
            }
        }
    }
    0
}

#[derive(Debug, Clone, PartialEq)]
pub enum SubscriptionFetchOutcome {
    NotModified {
        user_info: Option<SubscriptionUserInfo>,
    },
    Updated {
        nodes: Vec<TsubasaNode>,
        etag: Option<String>,
        user_info: Option<SubscriptionUserInfo>,
    },
}

/// Fetches and parses a remote subscription URL (compatible with `tsubasax-control` `/sub/<token>`),
/// enforcing strict scheme checks, no HTTPS->HTTP downgrade, max 5 redirects, and 4 MiB body cap.
pub async fn fetch_subscription(
    raw_url: &str,
    etag: Option<&str>,
) -> Result<SubscriptionFetchOutcome, ControlApiError> {
    let parsed =
        Url::parse(raw_url.trim()).map_err(|err| ControlApiError::InvalidUrl(err.to_string()))?;
    if !matches!(parsed.scheme(), "http" | "https") {
        return Err(ControlApiError::InvalidUrl(format!(
            "不支持的订阅协议: {}",
            parsed.scheme()
        )));
    }
    let Some(host) = parsed.host_str() else {
        return Err(ControlApiError::InvalidUrl(
            "订阅链接缺少主机名".to_string(),
        ));
    };
    let is_loopback = matches!(host, "127.0.0.1" | "localhost" | "::1" | "[::1]");

    let initial_https = parsed.scheme() == "https";
    let redirect_policy = Policy::custom(move |attempt| {
        if attempt.previous().len() >= MAX_SUBSCRIPTION_REDIRECTS {
            return attempt.error("重定向次数超过限制");
        }
        let next_scheme = attempt.url().scheme();
        if !matches!(next_scheme, "http" | "https") {
            return attempt.error("重定向到不支持的协议");
        }
        if initial_https && next_scheme != "https" {
            return attempt.error("拒绝 HTTPS 到 HTTP 的降级重定向");
        }
        attempt.follow()
    });

    let mut builder = reqwest::Client::builder()
        .timeout(SUBSCRIPTION_FETCH_TIMEOUT)
        .redirect(redirect_policy);
    if is_loopback {
        builder = builder.no_proxy();
    }
    let client = builder
        .build()
        .map_err(|err| ControlApiError::ClientInit(err.to_string()))?;

    let mut req = client.get(parsed).header(
        USER_AGENT,
        format!("tsubasax-windows-ui/{}", env!("CARGO_PKG_VERSION")),
    );
    if let Some(tag) = etag.filter(|s| !s.is_empty()) {
        req = req.header(IF_NONE_MATCH, tag);
    }

    // Strip the subscription URL from reqwest transport errors so tokens or private paths
    // never leak into logs or UI error notifications.
    let mut resp = req.send().await.map_err(reqwest::Error::without_url)?;
    let status = resp.status();
    let user_info = resp
        .headers()
        .get("subscription-userinfo")
        .and_then(|v| v.to_str().ok())
        .and_then(SubscriptionUserInfo::parse);
    if status == reqwest::StatusCode::NOT_MODIFIED {
        return Ok(SubscriptionFetchOutcome::NotModified { user_info });
    }
    if !status.is_success() {
        return Err(ControlApiError::Status {
            status: status.as_u16(),
            body: format!("HTTP {}", status.as_u16()),
        });
    }

    let new_etag = resp
        .headers()
        .get(ETAG)
        .and_then(|v| v.to_str().ok())
        .map(ToString::to_string);

    let mut body = Vec::new();
    while let Some(chunk) = resp.chunk().await.map_err(reqwest::Error::without_url)? {
        if body.len().saturating_add(chunk.len()) > MAX_SUBSCRIPTION_BODY {
            return Err(ControlApiError::SubscriptionParse(
                TsubasaUriError::SubscriptionTooLarge,
            ));
        }
        body.extend_from_slice(&chunk);
    }

    let nodes = if let Some(ssot) = CoreSsotClient::discover() {
        match ssot.parse_subscription_async(&body).await {
            Ok(nodes) => nodes,
            Err(err) if err.should_fallback_to_local() => parse_subscription_body(&body)?,
            Err(err) => {
                return Err(ControlApiError::CoreSsot(crate::diagnostics::redact_text(
                    &err.to_string(),
                )));
            }
        }
    } else {
        parse_subscription_body(&body)?
    };
    Ok(SubscriptionFetchOutcome::Updated {
        nodes,
        etag: new_etag,
        user_info,
    })
}

async fn check_empty_status(resp: reqwest::Response) -> Result<(), ControlApiError> {
    let status = resp.status();
    if status.is_success() {
        return Ok(());
    }
    let body = resp.text().await.unwrap_or_default();
    Err(ControlApiError::Status {
        status: status.as_u16(),
        body,
    })
}

async fn decode_json_status<T: serde::de::DeserializeOwned>(
    resp: reqwest::Response,
) -> Result<T, ControlApiError> {
    let status = resp.status();
    let text = resp.text().await?;
    if !status.is_success() {
        return Err(ControlApiError::Status {
            status: status.as_u16(),
            body: text,
        });
    }
    Ok(serde_json::from_str(&text)?)
}

async fn check_empty_status_redacted(resp: reqwest::Response) -> Result<(), ControlApiError> {
    let status = resp.status();
    if status.is_success() {
        return Ok(());
    }
    let body = crate::diagnostics::redact_text(&resp.text().await.unwrap_or_default());
    tracing::warn!(
        component = "control_api",
        event = "mesh_api_error_status",
        status = status.as_u16(),
        err = %body,
        "mesh control api returned non-success status"
    );
    Err(ControlApiError::Status {
        status: status.as_u16(),
        body,
    })
}

async fn decode_json_status_redacted<T: serde::de::DeserializeOwned>(
    resp: reqwest::Response,
) -> Result<T, ControlApiError> {
    let status = resp.status();
    let text = resp.text().await?;
    if !status.is_success() {
        let safe = crate::diagnostics::redact_text(&text);
        tracing::warn!(
            component = "control_api",
            event = "mesh_api_error_status",
            status = status.as_u16(),
            err = %safe,
            "mesh control api returned non-success status"
        );
        return Err(ControlApiError::Status {
            status: status.as_u16(),
            body: safe,
        });
    }
    Ok(serde_json::from_str(&text)?)
}

fn encode_path_segment(segment: &str) -> String {
    let mut encoded = String::with_capacity(segment.len());
    for byte in segment.as_bytes() {
        let is_unreserved =
            byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'~');
        if is_unreserved {
            encoded.push(*byte as char);
        } else {
            encoded.push('%');
            let _ = std::fmt::Write::write_fmt(&mut encoded, format_args!("{byte:02X}"));
        }
    }
    encoded
}
