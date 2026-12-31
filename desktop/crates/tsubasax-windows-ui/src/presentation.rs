use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::time::Duration;

use url::Url;

use crate::control_api::{
    ControlApiError, GroupInfo, MeshNetworkView, MeshPeerNode, OutboundTelemetry, PathTelemetry,
};
use crate::i18n::{TextKey, t};
use crate::model::{
    AppConfig, GROUP_AI, GROUP_AUTO, GROUP_DEFAULT, GROUP_DIRECT_CN, GROUP_FALLBACK, Language,
    MeshExitConfig, OUTBOUND_DIRECT, TsubasaNode,
};

/// Link quality classification ported from
/// `apple/Sources/TsubasaXShared/Presentation/LinkHealthEvaluator.swift`.
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub enum LinkHealthStatus {
    #[default]
    Healthy,
    MildLoss(f64),
    DegradedLoss(f64),
    TcpFallback,
}

impl LinkHealthStatus {
    #[must_use]
    pub const fn is_degraded(self) -> bool {
        matches!(self, Self::DegradedLoss(_) | Self::TcpFallback)
    }

    #[must_use]
    pub const fn has_elevated_loss(self) -> bool {
        matches!(self, Self::MildLoss(_) | Self::DegradedLoss(_))
    }
}

pub const MILD_LOSS_THRESHOLD: f64 = 0.05;
pub const DEGRADED_ENTER_THRESHOLD: f64 = 0.15;
pub const DEGRADED_EXIT_THRESHOLD: f64 = 0.08;
pub const REQUIRED_CONSECUTIVE_DEGRADED_SAMPLES: u32 = 3;
pub const MAX_IDLE_DEGRADED_POLLS: u32 = 6;

/// Hysteresis evaluator that ignores BBR probing loss under bandwidth pressure, uses only the
/// current window's FEC repair share, and expires a frozen loss peak once traffic stops.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct LinkHealthEvaluator {
    last_tag: Option<String>,
    consecutive_high_loss_samples: u32,
    sustained_loss_degraded: bool,
    consecutive_idle_polls_while_degraded: u32,
    last_fec: Option<(u64, u64)>,
    last_progress_bytes: u64,
}

impl LinkHealthEvaluator {
    pub fn reset(&mut self) {
        *self = Self::default();
    }

    /// Returns the active outbound's real loss rate directly so the top-level summary stays
    /// consistent with the detail sheet and per-path telemetry, returning `0.0` only when no
    /// telemetry is present or the outbound is quiesced.
    #[must_use]
    pub fn display_loss_rate(&self, telemetry: Option<&OutboundTelemetry>) -> f64 {
        let Some(telemetry) = telemetry.filter(|t| !t.quiesced) else {
            return 0.0;
        };
        telemetry.loss_rate.max(0.0)
    }

    pub fn evaluate(&mut self, telemetry: Option<&OutboundTelemetry>) -> LinkHealthStatus {
        let Some(telemetry) = telemetry.filter(|t| !t.quiesced) else {
            self.reset();
            return LinkHealthStatus::Healthy;
        };

        if self.last_tag.as_deref() != Some(telemetry.tag.as_str()) {
            self.reset();
            self.last_tag = Some(telemetry.tag.clone());
        }

        let progress_bytes = telemetry.bytes_down.wrapping_add(telemetry.bytes_up);
        let has_traffic_progress = progress_bytes > self.last_progress_bytes;
        self.last_progress_bytes = progress_bytes;

        if telemetry.fallback_active
            || matches!(
                telemetry.active_transport.as_str(),
                "tcp" | "tcp_tls" | "anytls"
            )
        {
            self.clear_degraded();
            self.update_fec_baseline(telemetry);
            return LinkHealthStatus::TcpFallback;
        }

        let effective_loss = self.effective_window_loss(telemetry);

        if is_bandwidth_pressed(telemetry) {
            self.clear_degraded();
            return mild_or_healthy(effective_loss);
        }

        if !has_traffic_progress {
            if self.sustained_loss_degraded {
                self.consecutive_idle_polls_while_degraded += 1;
                if self.consecutive_idle_polls_while_degraded >= MAX_IDLE_DEGRADED_POLLS {
                    self.clear_degraded();
                    return LinkHealthStatus::Healthy;
                }
                return LinkHealthStatus::DegradedLoss(effective_loss);
            }
            self.consecutive_high_loss_samples = 0;
            return LinkHealthStatus::Healthy;
        }

        self.consecutive_idle_polls_while_degraded = 0;

        if self.sustained_loss_degraded {
            if effective_loss < DEGRADED_EXIT_THRESHOLD {
                self.sustained_loss_degraded = false;
                self.consecutive_high_loss_samples = 0;
            } else {
                return LinkHealthStatus::DegradedLoss(effective_loss);
            }
        } else if effective_loss >= DEGRADED_ENTER_THRESHOLD {
            self.consecutive_high_loss_samples += 1;
            if self.consecutive_high_loss_samples >= REQUIRED_CONSECUTIVE_DEGRADED_SAMPLES {
                self.sustained_loss_degraded = true;
                return LinkHealthStatus::DegradedLoss(effective_loss);
            }
        } else {
            self.consecutive_high_loss_samples = 0;
        }

        mild_or_healthy(effective_loss)
    }

    fn clear_degraded(&mut self) {
        self.consecutive_high_loss_samples = 0;
        self.sustained_loss_degraded = false;
        self.consecutive_idle_polls_while_degraded = 0;
    }

    #[allow(clippy::cast_precision_loss)]
    fn effective_window_loss(&mut self, telemetry: &OutboundTelemetry) -> f64 {
        let raw_loss = telemetry.loss_rate.max(0.0);
        let previous = self.last_fec;
        self.update_fec_baseline(telemetry);
        let Some((prev_delivered, prev_recovered)) = previous.filter(|_| telemetry.fec_enabled)
        else {
            return raw_loss;
        };
        if telemetry.fec_delivered <= prev_delivered || telemetry.fec_recovered < prev_recovered {
            return raw_loss;
        }
        let delta_delivered = telemetry.fec_delivered - prev_delivered;
        let delta_recovered = telemetry.fec_recovered - prev_recovered;
        let window_repair_share = delta_recovered as f64 / delta_delivered as f64;
        (raw_loss - window_repair_share).max(0.0)
    }

    fn update_fec_baseline(&mut self, telemetry: &OutboundTelemetry) {
        self.last_fec = telemetry
            .fec_enabled
            .then_some((telemetry.fec_delivered, telemetry.fec_recovered));
    }
}

fn mild_or_healthy(loss: f64) -> LinkHealthStatus {
    if loss >= MILD_LOSS_THRESHOLD {
        LinkHealthStatus::MildLoss(loss)
    } else {
        LinkHealthStatus::Healthy
    }
}

/// The active path the core reports as carrying traffic, preferring known paths with the
/// highest loss so a degraded path is never hidden behind a healthy one.
#[must_use]
pub fn primary_active_path(telemetry: &OutboundTelemetry) -> Option<&PathTelemetry> {
    let mut best: Option<&PathTelemetry> = None;
    for path in telemetry.paths.iter().filter(|p| p.active) {
        best = match best {
            None => Some(path),
            Some(current)
                if path.known && (!current.known || path.loss_rate > current.loss_rate) =>
            {
                Some(path)
            }
            keep => keep,
        };
    }
    best
}

#[must_use]
pub fn is_bandwidth_pressed(telemetry: &OutboundTelemetry) -> bool {
    primary_active_path(telemetry).is_some_and(|p| p.pressed)
}

/// Channel indicator shown next to the session clock, mirroring `TsubasaXChannelIndicator`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ChannelIndicator {
    Quiesced,
    FakeTcp,
    Idle,
    Udp,
    TcpFallback,
}

pub const SUB_OUTBOUND_SUFFIX_TSUBASA: &str = "::tsubasa";
pub const SUB_OUTBOUND_SUFFIX_ANYTLS: &str = "::anytls";

#[must_use]
pub fn normalize_logical_node_tag(tag: &str) -> &str {
    tag.strip_suffix(SUB_OUTBOUND_SUFFIX_TSUBASA)
        .or_else(|| tag.strip_suffix(SUB_OUTBOUND_SUFFIX_ANYTLS))
        .unwrap_or(tag)
}

impl ChannelIndicator {
    #[must_use]
    pub fn from_telemetry(telemetry: &OutboundTelemetry) -> Option<Self> {
        if telemetry.quiesced {
            return Some(Self::Quiesced);
        }
        if telemetry.active_transport == "faketcp" {
            return Some(Self::FakeTcp);
        }
        if telemetry.fallback_active
            || matches!(
                telemetry.active_transport.as_str(),
                "tcp_tls" | "tcp" | "anytls"
            )
        {
            return Some(Self::TcpFallback);
        }
        match telemetry.channel_mode.as_str() {
            "idle" => Some(Self::Idle),
            "udp_streams_bbr" | "udp_packet" => Some(Self::Udp),
            "tcp_tls" | "tcp" | "anytls" => Some(Self::TcpFallback),
            _ => None,
        }
    }

    #[must_use]
    pub const fn title(self) -> &'static str {
        match self {
            Self::Quiesced => "休眠",
            Self::FakeTcp => "伪装",
            Self::Idle => "空闲",
            Self::Udp => "UDP",
            Self::TcpFallback => "兼容",
        }
    }
}

/// Summary of the previous proxy session, captured when the core stops.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LastSessionSummary {
    pub duration: Duration,
    pub ended_at_local: String,
    pub download_bytes: u64,
    pub upload_bytes: u64,
    pub peak_connections: usize,
}

impl LastSessionSummary {
    /// Returns `None` for sessions that never carried traffic, matching the macOS client.
    #[must_use]
    pub fn capture(
        duration: Duration,
        ended_at_local: String,
        download_bytes: u64,
        upload_bytes: u64,
        peak_connections: usize,
    ) -> Option<Self> {
        (download_bytes > 0 || upload_bytes > 0).then_some(Self {
            duration,
            ended_at_local,
            download_bytes,
            upload_bytes,
            peak_connections,
        })
    }
}

/// Binary (1024-based) byte formatting with cross-platform unit labels (`B`, `KB`, `MB`, `GB`):
/// totals keep up to three significant digits while rates keep one decimal below 100 (`12.8 MB/s`).
#[must_use]
pub fn format_si_bytes(bytes: u64) -> String {
    let (value, unit) = scale_binary(bytes, 2);
    format!("{value} {unit}")
}

#[must_use]
pub fn format_si_rate(bytes_per_sec: u64) -> String {
    let (value, unit) = scale_binary(bytes_per_sec, 1);
    format!("{value} {unit}/s")
}

/// Splits a rate into its numeric part and lowercase `/s` unit, for large metric typography.
#[must_use]
pub fn split_si_rate(bytes_per_sec: u64) -> (String, String) {
    let (value, unit) = scale_binary(bytes_per_sec, 1);
    (value, format!("{unit}/s"))
}

const BYTE_UNITS: [&str; 6] = ["B", "KB", "MB", "GB", "TB", "PB"];
const BYTE_UNIT_BASE: f64 = 1024.0;

#[allow(
    clippy::cast_precision_loss,
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss
)]
fn scale_binary(raw: u64, max_decimals: usize) -> (String, &'static str) {
    let mut value = raw as f64;
    let mut index = 0;
    while value >= BYTE_UNIT_BASE && index < BYTE_UNITS.len() - 1 {
        value /= BYTE_UNIT_BASE;
        index += 1;
    }
    if index == 0 {
        return (format!("{}", value.round() as u64), BYTE_UNITS[0]);
    }
    let mut decimals = scaled_decimals(value, max_decimals);
    let scale = 10f64.powi(i32::try_from(decimals).unwrap_or(0));
    let rounded = (value * scale).round() / scale;
    if rounded >= BYTE_UNIT_BASE && index < BYTE_UNITS.len() - 1 {
        value = rounded / BYTE_UNIT_BASE;
        index += 1;
        decimals = max_decimals;
    } else {
        value = rounded;
        decimals = scaled_decimals(value, max_decimals);
    }
    (format!("{value:.decimals$}"), BYTE_UNITS[index])
}

fn scaled_decimals(value: f64, max_decimals: usize) -> usize {
    let natural = usize::from(value < 10.0) + usize::from(value < 100.0);
    natural.min(max_decimals)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ScorecardGrade {
    Excellent,
    Good,
    Fair,
    Poor,
}

#[must_use]
pub const fn classify_scorecard_points(points: i32) -> ScorecardGrade {
    if points >= 85 {
        ScorecardGrade::Excellent
    } else if points >= 70 {
        ScorecardGrade::Good
    } else if points >= 50 {
        ScorecardGrade::Fair
    } else {
        ScorecardGrade::Poor
    }
}

#[must_use]
pub const fn format_scorecard_grade_label(grade: ScorecardGrade, lang: Language) -> &'static str {
    match (lang, grade) {
        (Language::ZhCn, ScorecardGrade::Excellent) => "优秀",
        (Language::ZhCn | Language::Ja, ScorecardGrade::Good) => "良好",
        (Language::ZhCn, ScorecardGrade::Fair) => "波动",
        (Language::ZhCn, ScorecardGrade::Poor) => "受限",
        (Language::En, ScorecardGrade::Excellent) => "Excellent",
        (Language::En, ScorecardGrade::Good) => "Good",
        (Language::En, ScorecardGrade::Fair) => "Fluctuating",
        (Language::En, ScorecardGrade::Poor) => "Degraded",
        (Language::Ja, ScorecardGrade::Excellent) => "優秀",
        (Language::Ja, ScorecardGrade::Fair) => "不安定",
        (Language::Ja, ScorecardGrade::Poor) => "制限あり",
    }
}

/// Formats an RFC3339 scorecard timestamp into a short readable local time (`HH:MM` when on the
/// same local date, or `MM-DD HH:MM` across dates), falling back to the raw string on parse error.
#[must_use]
pub fn format_scorecard_timestamp(raw: &str) -> String {
    let offset = time::UtcOffset::current_local_offset().unwrap_or(time::UtcOffset::UTC);
    let today = time::OffsetDateTime::now_utc().to_offset(offset).date();
    format_scorecard_timestamp_with_context(raw, offset, today)
}

#[must_use]
pub fn format_scorecard_timestamp_with_context(
    raw: &str,
    target_offset: time::UtcOffset,
    today: time::Date,
) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let Ok(parsed) =
        time::OffsetDateTime::parse(trimmed, &time::format_description::well_known::Rfc3339)
    else {
        return trimmed.to_string();
    };
    let local = parsed.to_offset(target_offset);
    if local.date() == today {
        format!("{:02}:{:02}", local.hour(), local.minute())
    } else {
        format!(
            "{:02}-{:02} {:02}:{:02}",
            u8::from(local.month()),
            local.day(),
            local.hour(),
            local.minute()
        )
    }
}
/// Session clock used by the overview headline (`HH:MM:SS`).
#[must_use]
pub fn format_clock(elapsed: Duration) -> String {
    let total = elapsed.as_secs();
    format!(
        "{:02}:{:02}:{:02}",
        total / 3600,
        (total % 3600) / 60,
        total % 60
    )
}

/// Explicit latency measurement state for policy cards, node tiles, and quick-outbound rows.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DelayReading {
    Unknown,
    Direct,
    Timeout,
    Measured(u16),
}

impl DelayReading {
    /// Ordering key for latency sorting: valid measurements ascending, then direct, then timeout/unknown.
    #[must_use]
    pub const fn sort_key(self) -> (u8, u16) {
        match self {
            Self::Measured(ms) => (0, ms),
            Self::Direct => (1, 0),
            Self::Timeout => (2, 0),
            Self::Unknown => (3, 0),
        }
    }
}

/// Validates that `raw` is a well-formed `http` or `https` URL with a non-empty host.
#[must_use]
pub fn is_valid_http_url(raw: &str) -> bool {
    let Ok(parsed) = Url::parse(raw.trim()) else {
        return false;
    };
    matches!(parsed.scheme(), "http" | "https")
        && parsed.host_str().is_some_and(|host| !host.is_empty())
}

/// Canonical display label for an outbound tag (`direct` renders as `Direct`).
#[must_use]
pub fn display_outbound_tag(tag: &str) -> String {
    let logical = normalize_logical_node_tag(tag);
    if logical.eq_ignore_ascii_case(OUTBOUND_DIRECT) {
        "Direct".to_string()
    } else {
        logical.to_string()
    }
}

/// Synthesizes fallback members for a built-in selector group when live core snapshots are absent.
#[must_use]
pub fn default_group_members(group_tag: &str, cfg: &AppConfig) -> Vec<String> {
    if let Some(custom) = cfg.custom_groups.iter().find(|g| g.tag == group_tag) {
        return dedup_preserving_order(custom.outbounds.clone());
    }
    let active_nodes: Vec<String> = cfg
        .active_nodes()
        .into_iter()
        .map(|n| n.name.clone())
        .collect();
    let mut members = Vec::new();
    match group_tag {
        GROUP_DEFAULT => {
            if !active_nodes.is_empty() {
                members.push(GROUP_AUTO.to_string());
                members.push(GROUP_FALLBACK.to_string());
                members.extend(active_nodes);
            }
            members.push(OUTBOUND_DIRECT.to_string());
        }
        GROUP_AI => {
            members.push(GROUP_DEFAULT.to_string());
            members.extend(active_nodes);
        }
        _ => {
            members.push(OUTBOUND_DIRECT.to_string());
            members.push(GROUP_DEFAULT.to_string());
        }
    }
    dedup_preserving_order(members)
}

/// Resolves deduplicated member list for a group from live core snapshots or synthesized defaults.
#[must_use]
pub fn resolve_group_members(
    group_tag: &str,
    groups: &[GroupInfo],
    cfg: &AppConfig,
) -> Vec<String> {
    if let Some(group) = groups.iter().find(|g| g.tag == group_tag)
        && !group.all.is_empty()
    {
        return dedup_preserving_order(group.all.clone());
    }
    default_group_members(group_tag, cfg)
}

/// Resolves the currently selected member of a policy group.
#[must_use]
pub fn resolve_group_selection(group_tag: &str, groups: &[GroupInfo], cfg: &AppConfig) -> String {
    if let Some(group) = groups.iter().find(|g| g.tag == group_tag)
        && !group.now.is_empty()
    {
        return group.now.clone();
    }
    if let Some(saved) = cfg.selected_members.get(group_tag)
        && !saved.is_empty()
    {
        return saved.clone();
    }
    resolve_group_members(group_tag, groups, cfg)
        .into_iter()
        .next()
        .unwrap_or_else(|| OUTBOUND_DIRECT.to_string())
}

/// Follows nested group `now` links with cycle protection and returns the raw leaf outbound tag
/// (preserving internal `::tsubasa`/`::anytls` suffixes when a per-node fallback group is exposed).
#[must_use]
pub fn resolve_raw_leaf_outbound(start: &str, groups: &[GroupInfo]) -> String {
    let mut current = start;
    let mut visited = HashSet::new();
    visited.insert(current);
    while let Some(nested) = groups.iter().find(|g| g.tag == current) {
        if nested.now.is_empty() || !visited.insert(nested.now.as_str()) {
            break;
        }
        current = nested.now.as_str();
    }
    current.to_string()
}

/// Follows nested group `now` links with cycle protection and returns the logical leaf node tag
/// with internal `::tsubasa`/`::anytls` sub-outbound suffixes stripped.
#[must_use]
pub fn resolve_leaf_outbound(start: &str, groups: &[GroupInfo]) -> String {
    let raw = resolve_raw_leaf_outbound(start, groups);
    normalize_logical_node_tag(&raw).to_string()
}

/// Resolves a member into `(display_chain, leaf_tag)` (e.g. `"自动选择 › Tokyo-01"`).
#[must_use]
pub fn resolve_member_chain(member: &str, groups: &[GroupInfo]) -> (String, String) {
    let leaf = resolve_leaf_outbound(member, groups);
    let logical_member = normalize_logical_node_tag(member);
    let top_display = display_outbound_tag(logical_member);
    if leaf == logical_member {
        (top_display, leaf)
    } else {
        let leaf_display = display_outbound_tag(&leaf);
        (format!("{top_display} › {leaf_display}"), leaf)
    }
}

/// Target action when a user clicks a latency reading to refresh it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DelayRefreshTarget {
    SingleNode(String),
    AllNodes,
}

impl DelayRefreshTarget {
    #[must_use]
    pub fn is_testing(&self, testing_nodes: &BTreeSet<String>) -> bool {
        match self {
            Self::SingleNode(name) => testing_nodes.contains(name),
            Self::AllNodes => !testing_nodes.is_empty(),
        }
    }
}

/// Resolves which delay test action clicking `member`'s latency badge should trigger.
/// Returns `None` for `direct` outbounds or when no active nodes exist.
#[must_use]
pub fn resolve_delay_refresh_target(
    member: &str,
    groups: &[GroupInfo],
    selected_members: &BTreeMap<String, String>,
    nodes: &[TsubasaNode],
) -> Option<DelayRefreshTarget> {
    let has_active_nodes = nodes.iter().any(|n| n.enabled);
    if !has_active_nodes {
        return None;
    }

    let mut current = member;
    let mut visited = HashSet::new();
    visited.insert(current);

    loop {
        if current.eq_ignore_ascii_case(OUTBOUND_DIRECT) {
            return None;
        }
        let logical = normalize_logical_node_tag(current);
        if nodes.iter().any(|n| n.enabled && n.name == logical) {
            return Some(DelayRefreshTarget::SingleNode(logical.to_string()));
        }
        if current == GROUP_AUTO || current == GROUP_FALLBACK {
            return Some(DelayRefreshTarget::AllNodes);
        }
        if let Some(nested) = groups.iter().find(|g| g.tag == current) {
            if !nested.group_type.eq_ignore_ascii_case("selector") {
                return Some(DelayRefreshTarget::AllNodes);
            }
            if nested.now.is_empty() || !visited.insert(nested.now.as_str()) {
                return Some(DelayRefreshTarget::AllNodes);
            }
            current = nested.now.as_str();
            continue;
        }
        if let Some(saved) = selected_members.get(current)
            && !saved.is_empty()
            && visited.insert(saved.as_str())
        {
            current = saved.as_str();
            continue;
        }
        // Mirror default_group_members fallback when offline before core groups or user
        // selection entries are populated (e.g. AI -> Default -> Auto).
        let fallback_next = match current {
            GROUP_DEFAULT => Some(GROUP_AUTO),
            GROUP_AI => Some(GROUP_DEFAULT),
            GROUP_DIRECT_CN => Some(OUTBOUND_DIRECT),
            _ => None,
        };
        if let Some(next) = fallback_next
            && visited.insert(next)
        {
            current = next;
            continue;
        }
        return None;
    }
}

/// Resolves the unified latency reading for `member` inside `group_tag` with cycle protection.
#[must_use]
pub fn resolve_member_delay(
    member: &str,
    group_tag: &str,
    groups: &[GroupInfo],
    node_delays: &BTreeMap<String, Option<u16>>,
) -> DelayReading {
    let raw_leaf = resolve_raw_leaf_outbound(member, groups);
    let (_, leaf) = resolve_member_chain(member, groups);
    if leaf.eq_ignore_ascii_case(OUTBOUND_DIRECT) {
        return DelayReading::Direct;
    }
    if let Some(recorded) = node_delays.get(&leaf).copied().or_else(|| {
        (raw_leaf != leaf)
            .then(|| node_delays.get(&raw_leaf).copied())
            .flatten()
    }) {
        return match recorded {
            Some(ms) if ms > 0 => DelayReading::Measured(ms),
            _ => DelayReading::Timeout,
        };
    }

    let mut current = member;
    let mut visited = HashSet::new();
    visited.insert(current);
    while let Some(nested) = groups.iter().find(|g| g.tag == current) {
        if let Some(&ms) = nested.delays.get(&raw_leaf).filter(|&&d| d > 0) {
            return DelayReading::Measured(ms);
        }
        if let Some(&ms) = nested.delays.get(&leaf).filter(|&&d| d > 0) {
            return DelayReading::Measured(ms);
        }
        if !nested.now.is_empty()
            && let Some(&ms) = nested.delays.get(&nested.now).filter(|&&d| d > 0)
        {
            return DelayReading::Measured(ms);
        }
        if nested.delay_ms > 0 {
            return DelayReading::Measured(nested.delay_ms);
        }
        if nested.now.is_empty() || !visited.insert(nested.now.as_str()) {
            break;
        }
        current = nested.now.as_str();
    }

    if let Some(group) = groups.iter().find(|g| g.tag == group_tag) {
        if let Some(&ms) = group.delays.get(&leaf).filter(|&&d| d > 0) {
            return DelayReading::Measured(ms);
        }
        if let Some(&ms) = group.delays.get(&raw_leaf).filter(|&&d| d > 0) {
            return DelayReading::Measured(ms);
        }
        if let Some(&ms) = group.delays.get(member).filter(|&&d| d > 0) {
            return DelayReading::Measured(ms);
        }
    }

    DelayReading::Unknown
}

fn dedup_preserving_order(items: Vec<String>) -> Vec<String> {
    let mut seen = HashSet::with_capacity(items.len());
    let mut out = Vec::with_capacity(items.len());
    for item in items {
        if seen.insert(item.clone()) {
            out.push(item);
        }
    }
    out
}

/// Compact duration for connection age (`mm:ss`, or `h:mm:ss` past one hour).
#[must_use]
pub fn format_elapsed_short(elapsed: Duration) -> String {
    let total = elapsed.as_secs();
    let hours = total / 3600;
    if hours > 0 {
        format!("{hours}:{:02}:{:02}", (total % 3600) / 60, total % 60)
    } else {
        format!("{:02}:{:02}", total / 60, total % 60)
    }
}

#[must_use]
pub fn format_node_look_summary(look: &str, sni: &str, lang: Language) -> Option<String> {
    let look_trimmed = look.trim();
    if look_trimmed.is_empty() {
        return None;
    }
    let sni_trimmed = sni.trim();
    if look_trimmed.eq_ignore_ascii_case("quic") {
        return Some(if sni_trimmed.is_empty() {
            t(lang, TextKey::NodeSummaryLookQuicAuto).to_string()
        } else {
            format!("{} ({sni_trimmed})", t(lang, TextKey::NodeSummaryLookQuic))
        });
    }
    if look_trimmed.eq_ignore_ascii_case("tls") {
        return Some(if sni_trimmed.is_empty() {
            t(lang, TextKey::NodeSummaryLookTlsAuto).to_string()
        } else {
            format!("{} ({sni_trimmed})", t(lang, TextKey::NodeSummaryLookTls))
        });
    }
    Some(format!("look={}", look_trimmed.to_ascii_lowercase()))
}

#[must_use]
pub fn format_node_summary_line(
    transport: &str,
    endpoint: &str,
    look: &str,
    sni: &str,
    lang: Language,
) -> String {
    let base = format!("{} · {endpoint}", transport.to_ascii_uppercase());
    match format_node_look_summary(look, sni, lang) {
        Some(look_text) => format!("{base} · {look_text}"),
        None => base,
    }
}

#[must_use]
pub fn count_look_cut_sites(sites: &[String]) -> usize {
    sites.iter().filter(|s| !s.trim().is_empty()).count()
}

#[must_use]
pub fn format_look_cut_sites_list(sites: &[String]) -> Option<String> {
    let mut joined = String::new();
    for site in sites {
        let trimmed = site.trim();
        if trimmed.is_empty() {
            continue;
        }
        if !joined.is_empty() {
            joined.push_str(", ");
        }
        joined.push_str(trimmed);
    }
    if joined.is_empty() {
        None
    } else {
        Some(joined)
    }
}

#[must_use]
pub fn format_look_cut_sites_pill(count: usize, lang: Language) -> String {
    match lang {
        Language::ZhCn => format!("已规避 {count} 个拦截站"),
        Language::En if count == 1 => "Bypassed 1 blocked site".to_string(),
        Language::En => format!("Bypassed {count} blocked sites"),
        Language::Ja => format!("遮断サイト {count} 件回避"),
    }
}

pub const MESH_NODE_NAME_MAX_LEN: usize = 63;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MeshNodeNameError {
    Empty,
    TooLong,
    InvalidChars,
    LeadingOrTrailingHyphen,
}

fn sanitize_dns_label(raw: &str) -> String {
    let trimmed = raw.trim();
    let host_part = trimmed.split('.').next().unwrap_or("");
    let mut out = String::with_capacity(host_part.len().min(MESH_NODE_NAME_MAX_LEN));
    let mut prev_dash = false;
    for ch in host_part.chars() {
        let lower = ch.to_ascii_lowercase();
        if lower.is_ascii_lowercase() || lower.is_ascii_digit() {
            out.push(lower);
            prev_dash = false;
        } else if !prev_dash && !out.is_empty() {
            out.push('-');
            prev_dash = true;
        }
    }
    let trimmed_dashes = out.trim_matches('-');
    let capped = if trimmed_dashes.len() > MESH_NODE_NAME_MAX_LEN {
        trimmed_dashes[..MESH_NODE_NAME_MAX_LEN].trim_end_matches('-')
    } else {
        trimmed_dashes
    };
    capped.to_string()
}

/// Normalizes a raw hostname or user input into a valid `mesh.GoodName` DNS label.
#[must_use]
pub fn normalize_mesh_node_name(raw: &str, fallback: &str) -> String {
    let candidate = sanitize_dns_label(raw);
    if !candidate.is_empty() {
        return candidate;
    }
    let fallback_clean = sanitize_dns_label(fallback);
    if !fallback_clean.is_empty() {
        return fallback_clean;
    }
    "machine".to_string()
}

fn is_usable_default_host_label(label: &str) -> bool {
    !label.is_empty() && label != "localhost"
}

/// Derives a valid default Windows Mesh node name from a raw host name,
/// falling back to `"windows"` when empty or resolving to `"localhost"`.
#[must_use]
pub fn default_windows_mesh_node_name_from_host(raw: &str) -> String {
    let candidate = sanitize_dns_label(raw);
    if is_usable_default_host_label(&candidate) {
        return candidate;
    }
    "windows".to_string()
}

/// Derives a valid default Mesh node name from `COMPUTERNAME` / `HOSTNAME`, falling back to `"windows"`.
#[must_use]
pub fn default_windows_mesh_node_name() -> String {
    for key in ["COMPUTERNAME", "HOSTNAME"] {
        if let Ok(val) = std::env::var(key) {
            let candidate = sanitize_dns_label(&val);
            if is_usable_default_host_label(&candidate) {
                return candidate;
            }
        }
    }
    "windows".to_string()
}

/// Validates a Mesh node name against upstream `mesh.GoodName`:
/// 1..=63 ASCII bytes, only `[a-z0-9-]`, neither starting nor ending with `'-'`.
pub fn validate_mesh_node_name(name: &str) -> Result<(), MeshNodeNameError> {
    if name.is_empty() {
        return Err(MeshNodeNameError::Empty);
    }
    if name.len() > MESH_NODE_NAME_MAX_LEN {
        return Err(MeshNodeNameError::TooLong);
    }
    if !name
        .bytes()
        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
    {
        return Err(MeshNodeNameError::InvalidChars);
    }
    if name.starts_with('-') || name.ends_with('-') {
        return Err(MeshNodeNameError::LeadingOrTrailingHyphen);
    }
    Ok(())
}

#[must_use]
pub fn format_mesh_node_name_error(raw: &str, err: MeshNodeNameError, lang: Language) -> String {
    let base = match err {
        MeshNodeNameError::Empty => t(lang, TextKey::MeshNodeNameInvalidEmpty),
        MeshNodeNameError::TooLong => t(lang, TextKey::MeshNodeNameInvalidTooLong),
        MeshNodeNameError::InvalidChars => t(lang, TextKey::MeshNodeNameInvalidChars),
        MeshNodeNameError::LeadingOrTrailingHyphen => t(lang, TextKey::MeshNodeNameInvalidHyphen),
    };
    if err == MeshNodeNameError::Empty {
        return base.to_string();
    }
    let suggestion = normalize_mesh_node_name(raw, "windows");
    if suggestion == raw.trim() {
        base.to_string()
    } else {
        format_with_suggestion(base, &suggestion, lang)
    }
}

fn format_with_suggestion(base: &str, suggestion: &str, lang: Language) -> String {
    let trimmed = suggestion.trim();
    if trimmed.is_empty() {
        return base.to_string();
    }
    match lang {
        Language::ZhCn => format!("{base}（建议使用：{trimmed}）"),
        Language::En => format!("{base} (suggested: {trimmed})"),
        Language::Ja => format!("{base}（推奨名：{trimmed}）"),
    }
}

/// Maps structured Mesh Control API errors (Contract 2) and legacy text bodies to user-facing copy,
/// stripping raw HTTP status wrappers and JSON payloads.
#[must_use]
pub fn format_mesh_api_error(err: &ControlApiError, lang: Language) -> String {
    if let Some(structured) = err.parse_structured_error() {
        let code = structured.code.trim().to_ascii_lowercase();
        let suggestion = structured.suggestion.trim();
        let msg = structured.primary_message();
        if let Some(mapped) = map_mesh_error_code(&code, suggestion, lang) {
            return mapped;
        }
        if let Some(mapped) = map_mesh_legacy_message(msg, suggestion, lang) {
            return mapped;
        }
        if !msg.is_empty() {
            return crate::diagnostics::redact_text(msg);
        }
    }

    match err {
        ControlApiError::Status { body, .. } => {
            let clean = crate::diagnostics::redact_text(body.trim());
            if let Some(mapped) = map_mesh_legacy_message(&clean, "", lang) {
                return mapped;
            }
            if !clean.is_empty() && !clean.starts_with('{') {
                return clean;
            }
            t(lang, TextKey::MeshErrInvalidRequest).to_string()
        }
        ControlApiError::Http(_) | ControlApiError::WebSocket(_) => {
            t(lang, TextKey::MeshErrConnectionFailed).to_string()
        }
        _ => crate::diagnostics::redact_text(&err.to_string()),
    }
}

fn map_mesh_error_code(code: &str, suggestion: &str, lang: Language) -> Option<String> {
    let text = match code {
        "invalid_node_name" => {
            return Some(format_with_suggestion(
                t(lang, TextKey::MeshErrInvalidNodeName),
                suggestion,
                lang,
            ));
        }
        "name_conflict" => t(lang, TextKey::MeshErrNameConflict),
        "already_joined" => t(lang, TextKey::MeshErrAlreadyJoined),
        "not_joined" | "network_not_found" => t(lang, TextKey::MeshErrNotJoined),
        "invalid_join_line" => t(lang, TextKey::MeshErrInvalidJoinLine),
        "mesh_not_configured" => t(lang, TextKey::MeshErrNotConfigured),
        "owner_key_required" => t(lang, TextKey::MeshErrOwnerKeyRequired),
        "invalid_request" => t(lang, TextKey::MeshErrInvalidRequest),
        "io_error" => t(lang, TextKey::MeshErrIo),
        _ => return None,
    };
    Some(text.to_string())
}

fn map_mesh_legacy_message(msg: &str, suggestion: &str, lang: Language) -> Option<String> {
    let lower = msg.to_ascii_lowercase();
    if lower.contains("invalid mesh node name") || lower.contains("is no name for a machine") {
        return Some(format_with_suggestion(
            t(lang, TextKey::MeshErrInvalidNodeName),
            suggestion,
            lang,
        ));
    }
    if lower.contains("already joined") {
        return Some(t(lang, TextKey::MeshErrAlreadyJoined).to_string());
    }
    if lower.contains("name already") || lower.contains("name conflict") {
        return Some(t(lang, TextKey::MeshErrNameConflict).to_string());
    }
    if lower.contains("not joined") || lower.contains("network not found") {
        return Some(t(lang, TextKey::MeshErrNotJoined).to_string());
    }
    if lower.contains("invalid mesh invitation") || lower.contains("invalid mesh share") {
        return Some(t(lang, TextKey::MeshErrInvalidJoinLine).to_string());
    }
    if lower.contains("not configured") {
        return Some(t(lang, TextKey::MeshErrNotConfigured).to_string());
    }
    if lower.contains("owner key") || lower.contains("owner_key") {
        return Some(t(lang, TextKey::MeshErrOwnerKeyRequired).to_string());
    }
    None
}

/// Updates configured Mesh exits referencing `old_name` after a node is renamed to `new_name`.
/// Returns `true` if any exit entry was modified.
pub fn rename_mesh_exits_for_node(
    exits: &mut [MeshExitConfig],
    old_name: &str,
    new_name: &str,
) -> bool {
    let old = old_name.trim();
    let next = new_name.trim();
    if old.is_empty() || next.is_empty() || old == next {
        return false;
    }
    let mut changed = false;
    for exit in exits {
        let old_exit = exit.exit_node.clone();
        let old_via = exit.via_node.clone();
        let mut entry_changed = false;
        if exit.exit_node == old {
            exit.exit_node = next.to_string();
            entry_changed = true;
        }
        if exit.via_node == old {
            exit.via_node = next.to_string();
            entry_changed = true;
        }
        if entry_changed {
            let expected_old_tag = if old_via.is_empty() {
                format!("组网出口 · {old_exit}")
            } else {
                format!("组网出口 · {old_via}>{old_exit}")
            };
            if exit.tag == expected_old_tag {
                exit.tag = if exit.via_node.is_empty() {
                    format!("组网出口 · {}", exit.exit_node)
                } else {
                    format!("组网出口 · {}>{}", exit.via_node, exit.exit_node)
                };
            }
            changed = true;
        }
    }
    changed
}

#[derive(Debug, Clone, PartialEq)]
pub enum MeshPeerPresence {
    SelfNode,
    AwaitingHandshake,
    Online {
        via: Option<String>,
        rtt_ms: Option<f64>,
    },
    Offline,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MeshConnectivityDiagnostic {
    NeedsDht,
    SuggestPublicAnchor,
    Healthy,
}

#[must_use]
pub fn classify_mesh_peer_presence(
    network: &MeshNetworkView,
    node: &MeshPeerNode,
) -> MeshPeerPresence {
    if node.is_revoked() {
        return MeshPeerPresence::Offline;
    }
    if !network.self_id.is_empty() && node.id == network.self_id {
        return MeshPeerPresence::SelfNode;
    }
    if let Some(me) = network.self_node()
        && let Some(link) = me.links.iter().find(|l| {
            (!node.id.is_empty() && l.to == node.id)
                || (!node.name.is_empty() && l.name == node.name)
        })
    {
        let via = (!link.by.trim().is_empty()).then(|| link.by.trim().to_string());
        let rtt_ms = (link.rtt_ms > 0.0).then_some(link.rtt_ms);
        return MeshPeerPresence::Online { via, rtt_ms };
    }
    if !network.is_in || node.name.trim().is_empty() || node.inside.trim().is_empty() {
        return MeshPeerPresence::AwaitingHandshake;
    }
    MeshPeerPresence::Offline
}

#[must_use]
pub fn diagnose_mesh_connectivity(
    network: &MeshNetworkView,
    enable_dht: bool,
) -> MeshConnectivityDiagnostic {
    if network.self_node().is_some_and(MeshPeerNode::is_revoked) {
        return MeshConnectivityDiagnostic::Healthy;
    }
    if network.effective_has_public_anchor() {
        return MeshConnectivityDiagnostic::Healthy;
    }
    let pending = network.effective_pending_peer_count();
    let mut has_remote_peer = false;
    let mut has_unconnected_remote = !network.is_in || pending > 0;
    for node in &network.nodes {
        if node.id == network.self_id || node.is_revoked() {
            continue;
        }
        has_remote_peer = true;
        if matches!(
            classify_mesh_peer_presence(network, node),
            MeshPeerPresence::AwaitingHandshake | MeshPeerPresence::Offline
        ) {
            has_unconnected_remote = true;
        }
    }
    if !enable_dht && (has_remote_peer || !network.is_in || pending > 0) {
        return MeshConnectivityDiagnostic::NeedsDht;
    }
    if enable_dht && has_unconnected_remote {
        return MeshConnectivityDiagnostic::SuggestPublicAnchor;
    }
    MeshConnectivityDiagnostic::Healthy
}

#[must_use]
pub fn format_mesh_peer_title(node: &MeshPeerNode, lang: Language) -> String {
    if node.has_synced_name() {
        return format!("{}.internal", node.name.trim());
    }
    let short = node.short_id();
    let prefix = t(lang, TextKey::MeshPeerSyncingName);
    if short.is_empty() {
        prefix.to_string()
    } else {
        format!("{prefix} ({short})")
    }
}

#[must_use]
pub fn format_mesh_peer_presence_label(presence: &MeshPeerPresence, lang: Language) -> String {
    match presence {
        MeshPeerPresence::SelfNode => t(lang, TextKey::MeshPeerStateSelf).to_string(),
        MeshPeerPresence::AwaitingHandshake => {
            t(lang, TextKey::MeshPeerStateAwaitingHandshake).to_string()
        }
        MeshPeerPresence::Offline => t(lang, TextKey::MeshPeerStateOffline).to_string(),
        MeshPeerPresence::Online { via, rtt_ms } => {
            let rtt_suffix = rtt_ms.map_or_else(String::new, |ms| format!(" · {ms:.0} ms"));
            match (lang, via.as_deref()) {
                (Language::ZhCn, Some(relay)) => format!("经 {relay} 中转{rtt_suffix}"),
                (Language::En, Some(relay)) => format!("Via {relay}{rtt_suffix}"),
                (Language::Ja, Some(relay)) => format!("{relay} 経由{rtt_suffix}"),
                (Language::ZhCn, None) => format!("直连{rtt_suffix}"),
                (Language::En, None) => format!("Direct{rtt_suffix}"),
                (Language::Ja, None) => format!("直結{rtt_suffix}"),
            }
        }
    }
}

#[must_use]
pub fn format_mesh_peer_secondary_line(
    network: &MeshNetworkView,
    node: &MeshPeerNode,
    lang: Language,
) -> String {
    let presence = classify_mesh_peer_presence(network, node);
    let ip = if node.inside.trim().is_empty() {
        t(lang, TextKey::MeshPeerAwaitingInsideIp)
    } else {
        node.inside.trim()
    };
    let role = match (lang, presence == MeshPeerPresence::SelfNode, node.guest) {
        (_, true, _) => t(lang, TextKey::MeshPeerStateSelf),
        (Language::ZhCn, false, true) => "临时访客",
        (Language::En, false, true) => "Guest",
        (Language::Ja, false, true) => "ゲスト",
        (Language::ZhCn, false, false) if node.can_has_token("exit") => "可用作出口",
        (Language::En, false, false) if node.can_has_token("exit") => "Exit Node",
        (Language::Ja, false, false) if node.can_has_token("exit") => "出口ノード",
        (Language::ZhCn, false, false) => "成员设备",
        (Language::En, false, false) => "Member",
        (Language::Ja, false, false) => "メンバー",
    };
    format!("{ip} · {role}")
}

#[must_use]
pub fn format_mesh_service_http_url(node_name: &str, port: u16) -> String {
    format!("http://{}.internal:{port}", node_name.trim())
}

#[must_use]
pub fn format_mesh_server_invite_guidance(invite_line: &str, lang: Language) -> String {
    let line = invite_line.trim();
    match lang {
        Language::ZhCn => format!(
            "在公网 VPS 上依次执行以下两条命令加入组网并配置公网地址：\n\
             tsubasax-node mesh join '{line}' -name <node-name>\n\
             tsubasax-node mesh change <node-name> -at <PUBLIC_IP:PORT>\n\
             请将 <node-name> 替换为服务器节点名，<PUBLIC_IP:PORT> 替换为公网地址，并确保 VPS 安全组与防火墙已放行对应的 UDP 端口。"
        ),
        Language::En => format!(
            "Run the following two commands on your public VPS to join and advertise its public endpoint:\n\
             tsubasax-node mesh join '{line}' -name <node-name>\n\
             tsubasax-node mesh change <node-name> -at <PUBLIC_IP:PORT>\n\
             Replace <node-name> and <PUBLIC_IP:PORT>, and make sure the corresponding UDP port is allowed in your VPS firewall."
        ),
        Language::Ja => format!(
            "公開 VPS 上で次の 2 つのコマンドを順に実行して参加し、公開エンドポイントを設定してください：\n\
             tsubasax-node mesh join '{line}' -name <node-name>\n\
             tsubasax-node mesh change <node-name> -at <PUBLIC_IP:PORT>\n\
             <node-name> と <PUBLIC_IP:PORT> を置き換え、VPS のファイアウォールで該当 UDP ポートを許可してください。"
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn telemetry(loss: f64, bytes: u64) -> OutboundTelemetry {
        OutboundTelemetry {
            loss_rate: loss,
            bytes_down: bytes,
            active_transport: "udp".to_string(),
            ..OutboundTelemetry::default()
        }
    }

    #[test]
    fn degraded_requires_three_consecutive_high_loss_samples_and_exits_below_threshold() {
        let mut eval = LinkHealthEvaluator::default();
        assert_eq!(
            eval.evaluate(Some(&telemetry(0.20, 10))),
            LinkHealthStatus::MildLoss(0.20)
        );
        assert_eq!(
            eval.evaluate(Some(&telemetry(0.20, 20))),
            LinkHealthStatus::MildLoss(0.20)
        );
        assert_eq!(
            eval.evaluate(Some(&telemetry(0.20, 30))),
            LinkHealthStatus::DegradedLoss(0.20)
        );
        assert_eq!(
            eval.evaluate(Some(&telemetry(0.10, 40))),
            LinkHealthStatus::DegradedLoss(0.10)
        );
        assert_eq!(
            eval.evaluate(Some(&telemetry(0.07, 50))),
            LinkHealthStatus::MildLoss(0.07)
        );
    }

    #[test]
    fn frozen_loss_expires_after_idle_polls_and_quiesced_resets() {
        let mut eval = LinkHealthEvaluator::default();
        for bytes in [10, 20, 30] {
            let _ = eval.evaluate(Some(&telemetry(0.30, bytes)));
        }
        for _ in 0..MAX_IDLE_DEGRADED_POLLS - 1 {
            let frozen = telemetry(0.30, 30);
            assert!(eval.evaluate(Some(&frozen)).is_degraded());
            assert!((eval.display_loss_rate(Some(&frozen)) - 0.30).abs() < f64::EPSILON);
        }
        let frozen = telemetry(0.30, 30);
        assert_eq!(eval.evaluate(Some(&frozen)), LinkHealthStatus::Healthy);
        // Display loss stays aligned with real telemetry loss_rate so top summary and detail
        // rows never contradict each other; only quiesced / missing telemetry reports 0.0.
        assert!((eval.display_loss_rate(Some(&frozen)) - 0.30).abs() < f64::EPSILON);

        let quiesced = OutboundTelemetry {
            quiesced: true,
            ..telemetry(0.5, 99)
        };
        assert_eq!(eval.evaluate(Some(&quiesced)), LinkHealthStatus::Healthy);
        assert!(eval.display_loss_rate(Some(&quiesced)).abs() < f64::EPSILON);
        assert_eq!(eval.evaluate(None), LinkHealthStatus::Healthy);
        assert!(eval.display_loss_rate(None).abs() < f64::EPSILON);
    }

    #[test]
    fn tcp_transport_and_bandwidth_pressure_override_loss_counting() {
        let mut eval = LinkHealthEvaluator::default();
        let tcp = OutboundTelemetry {
            active_transport: "tcp_tls".to_string(),
            ..telemetry(0.5, 10)
        };
        assert_eq!(eval.evaluate(Some(&tcp)), LinkHealthStatus::TcpFallback);

        let pressed = OutboundTelemetry {
            paths: vec![PathTelemetry {
                active: true,
                pressed: true,
                ..PathTelemetry::default()
            }],
            ..telemetry(0.30, 20)
        };
        for _ in 0..5 {
            assert_eq!(
                eval.evaluate(Some(&pressed)),
                LinkHealthStatus::MildLoss(0.30)
            );
        }
    }

    #[test]
    fn fec_window_repair_share_reduces_effective_loss() {
        let mut eval = LinkHealthEvaluator::default();
        let base = OutboundTelemetry {
            fec_enabled: true,
            fec_delivered: 100,
            fec_recovered: 10,
            ..telemetry(0.12, 10)
        };
        assert_eq!(eval.evaluate(Some(&base)), LinkHealthStatus::MildLoss(0.12));
        let next = OutboundTelemetry {
            fec_enabled: true,
            fec_delivered: 200,
            fec_recovered: 20,
            ..telemetry(0.12, 20)
        };
        let LinkHealthStatus::Healthy = eval.evaluate(Some(&next)) else {
            panic!("window repair share of 10% must bring 12% loss below the mild threshold");
        };
    }

    #[test]
    fn channel_indicator_follows_telemetry_priority() {
        let quiesced = OutboundTelemetry {
            quiesced: true,
            active_transport: "faketcp".to_string(),
            ..OutboundTelemetry::default()
        };
        assert_eq!(
            ChannelIndicator::from_telemetry(&quiesced),
            Some(ChannelIndicator::Quiesced)
        );
        let udp = OutboundTelemetry {
            channel_mode: "udp_streams_bbr".to_string(),
            ..OutboundTelemetry::default()
        };
        assert_eq!(
            ChannelIndicator::from_telemetry(&udp),
            Some(ChannelIndicator::Udp)
        );
        assert_eq!(
            ChannelIndicator::from_telemetry(&OutboundTelemetry::default()),
            None
        );
    }

    #[test]
    fn last_session_requires_traffic() {
        let none = LastSessionSummary::capture(Duration::from_secs(5), String::new(), 0, 0, 3);
        assert!(none.is_none());
        let some = LastSessionSummary::capture(Duration::from_secs(5), String::new(), 1, 0, 3);
        assert!(some.is_some());
    }

    #[test]
    fn binary_formatting_matches_desktop_typography() {
        assert_eq!(format_si_bytes(0), "0 B");
        assert_eq!(format_si_bytes(1023), "1023 B");
        assert_eq!(format_si_bytes(1024), "1.00 KB");
        assert_eq!(format_si_bytes(1024 * 1024 - 1), "1.00 MB");
        assert_eq!(format_si_bytes(318 * 1024 * 1024), "318 MB");
        assert_eq!(format_si_bytes(2 * 1024 * 1024 * 1024), "2.00 GB");
        assert_eq!(format_si_rate(512), "512 B/s");
        assert_eq!(format_si_rate(1536), "1.5 KB/s");
        assert_eq!(format_si_rate(12_800 * 1024), "12.5 MB/s");
        assert_eq!(
            split_si_rate(3 * 1024 * 1024),
            ("3.0".to_string(), "MB/s".to_string())
        );
    }

    #[test]
    fn clock_and_compact_elapsed_formats() {
        assert_eq!(format_clock(Duration::from_secs(6138)), "01:42:18");
        assert_eq!(format_elapsed_short(Duration::from_secs(75)), "01:15");
        assert_eq!(format_elapsed_short(Duration::from_secs(3725)), "1:02:05");
    }

    #[test]
    fn switching_telemetry_tag_resets_degraded_state() {
        let mut eval = LinkHealthEvaluator::default();
        for bytes in [10, 20, 30] {
            let mut t = telemetry(0.30, bytes);
            t.tag = "Tokyo-01".to_string();
            let _ = eval.evaluate(Some(&t));
        }
        let mut switched = telemetry(0.01, 5);
        switched.tag = "HK-02".to_string();
        assert_eq!(eval.evaluate(Some(&switched)), LinkHealthStatus::Healthy);
    }

    #[test]
    fn policy_chain_and_delay_resolution_handle_nesting_and_cycles() {
        let groups = vec![
            GroupInfo {
                tag: GROUP_DEFAULT.to_string(),
                now: GROUP_AUTO.to_string(),
                all: vec![GROUP_AUTO.to_string(), "Tokyo-01".to_string()],
                ..GroupInfo::default()
            },
            GroupInfo {
                tag: GROUP_AUTO.to_string(),
                now: "Tokyo-01".to_string(),
                delay_ms: 42,
                ..GroupInfo::default()
            },
            GroupInfo {
                tag: "LoopA".to_string(),
                now: "LoopB".to_string(),
                ..GroupInfo::default()
            },
            GroupInfo {
                tag: "LoopB".to_string(),
                now: "LoopA".to_string(),
                ..GroupInfo::default()
            },
        ];
        assert_eq!(
            resolve_member_chain(GROUP_DEFAULT, &groups),
            (
                format!("{GROUP_DEFAULT} › Tokyo-01"),
                "Tokyo-01".to_string()
            )
        );
        let (_, cycle_leaf) = resolve_member_chain("LoopA", &groups);
        assert_eq!(cycle_leaf, "LoopB");

        let empty_delays = BTreeMap::new();
        assert_eq!(
            resolve_member_delay(GROUP_AUTO, GROUP_DEFAULT, &groups, &empty_delays),
            DelayReading::Measured(42)
        );
        assert_eq!(
            resolve_member_delay(OUTBOUND_DIRECT, GROUP_DEFAULT, &groups, &empty_delays),
            DelayReading::Direct
        );

        let mut cached = BTreeMap::new();
        cached.insert("Tokyo-01".to_string(), Some(18));
        assert_eq!(
            resolve_member_delay(GROUP_AUTO, GROUP_DEFAULT, &groups, &cached),
            DelayReading::Measured(18)
        );
        cached.insert("Tokyo-01".to_string(), None);
        assert_eq!(
            resolve_member_delay(GROUP_AUTO, GROUP_DEFAULT, &groups, &cached),
            DelayReading::Timeout
        );
    }

    #[test]
    fn sub_outbound_suffixes_are_normalized_across_chain_delay_and_channel() {
        let groups = vec![
            GroupInfo {
                tag: GROUP_DEFAULT.to_string(),
                now: GROUP_AUTO.to_string(),
                all: vec![GROUP_AUTO.to_string(), "Edge-Auto".to_string()],
                ..GroupInfo::default()
            },
            GroupInfo {
                tag: GROUP_AUTO.to_string(),
                now: "Edge-Auto".to_string(),
                all: vec!["Edge-Auto".to_string()],
                ..GroupInfo::default()
            },
            GroupInfo {
                tag: "Edge-Auto".to_string(),
                now: "Edge-Auto::anytls".to_string(),
                all: vec![
                    "Edge-Auto::tsubasa".to_string(),
                    "Edge-Auto::anytls".to_string(),
                ],
                ..GroupInfo::default()
            },
        ];

        assert_eq!(
            resolve_raw_leaf_outbound(GROUP_DEFAULT, &groups),
            "Edge-Auto::anytls"
        );
        assert_eq!(resolve_leaf_outbound(GROUP_DEFAULT, &groups), "Edge-Auto");
        assert_eq!(
            resolve_member_chain(GROUP_DEFAULT, &groups),
            (
                format!("{GROUP_DEFAULT} › Edge-Auto"),
                "Edge-Auto".to_string()
            )
        );
        assert_eq!(
            resolve_member_chain("Edge-Auto", &groups),
            ("Edge-Auto".to_string(), "Edge-Auto".to_string())
        );

        let mut cached = BTreeMap::new();
        cached.insert("Edge-Auto".to_string(), Some(64));
        assert_eq!(
            resolve_member_delay(GROUP_AUTO, GROUP_DEFAULT, &groups, &cached),
            DelayReading::Measured(64)
        );
        assert_eq!(
            resolve_member_delay("Edge-Auto", GROUP_DEFAULT, &groups, &cached),
            DelayReading::Measured(64)
        );

        let anytls_tele = OutboundTelemetry {
            tag: "Edge-Auto::anytls".to_string(),
            active_transport: "anytls".to_string(),
            ..OutboundTelemetry::default()
        };
        assert_eq!(
            ChannelIndicator::from_telemetry(&anytls_tele),
            Some(ChannelIndicator::TcpFallback)
        );
    }

    #[test]
    fn valid_http_url_accepts_case_insensitive_scheme_and_rejects_empty_host() {
        assert!(is_valid_http_url("HTTPS://Example.COM/sub"));
        assert!(is_valid_http_url("http://127.0.0.1:8080/sub"));
        assert!(!is_valid_http_url("https://"));
        assert!(!is_valid_http_url("ftp://example.com/file"));
        assert!(!is_valid_http_url("not a url"));
    }

    #[test]
    fn delay_refresh_target_resolves_nodes_aggregate_groups_selectors_and_direct() {
        let mut node = TsubasaNode::new(
            "Tokyo-01".to_string(),
            "203.0.113.10:8443".to_string(),
            "secret".to_string(),
        );
        node.enabled = true;
        let nodes = vec![node];

        let groups = vec![
            GroupInfo {
                tag: GROUP_DEFAULT.to_string(),
                group_type: "selector".to_string(),
                now: GROUP_AUTO.to_string(),
                ..GroupInfo::default()
            },
            GroupInfo {
                tag: GROUP_AI.to_string(),
                group_type: "selector".to_string(),
                now: "Tokyo-01".to_string(),
                ..GroupInfo::default()
            },
            GroupInfo {
                tag: GROUP_AUTO.to_string(),
                group_type: "urltest".to_string(),
                now: "Tokyo-01::tsubasa".to_string(),
                ..GroupInfo::default()
            },
        ];
        let mut selected = BTreeMap::new();
        selected.insert(GROUP_DEFAULT.to_string(), GROUP_AUTO.to_string());

        assert_eq!(
            resolve_delay_refresh_target("Tokyo-01", &groups, &selected, &nodes),
            Some(DelayRefreshTarget::SingleNode("Tokyo-01".to_string()))
        );
        assert_eq!(
            resolve_delay_refresh_target(GROUP_AUTO, &groups, &selected, &nodes),
            Some(DelayRefreshTarget::AllNodes)
        );
        assert_eq!(
            resolve_delay_refresh_target(GROUP_FALLBACK, &groups, &selected, &nodes),
            Some(DelayRefreshTarget::AllNodes)
        );
        assert_eq!(
            resolve_delay_refresh_target(GROUP_DEFAULT, &groups, &selected, &nodes),
            Some(DelayRefreshTarget::AllNodes)
        );
        assert_eq!(
            resolve_delay_refresh_target(GROUP_AI, &groups, &selected, &nodes),
            Some(DelayRefreshTarget::SingleNode("Tokyo-01".to_string()))
        );
        assert_eq!(
            resolve_delay_refresh_target(OUTBOUND_DIRECT, &groups, &selected, &nodes),
            None
        );
        assert_eq!(
            resolve_delay_refresh_target(GROUP_DEFAULT, &[], &selected, &nodes),
            Some(DelayRefreshTarget::AllNodes)
        );
        // Cold-start offline (empty groups & empty selected_members): AI -> Default -> Auto.
        let empty_selected = BTreeMap::new();
        assert_eq!(
            resolve_delay_refresh_target(GROUP_AI, &[], &empty_selected, &nodes),
            Some(DelayRefreshTarget::AllNodes)
        );
        assert_eq!(
            resolve_delay_refresh_target(GROUP_DIRECT_CN, &[], &empty_selected, &nodes),
            None
        );
        // Cycle protection and disabled node handling.
        let cycle_groups = vec![
            GroupInfo {
                tag: "LoopA".to_string(),
                group_type: "selector".to_string(),
                now: "LoopB".to_string(),
                ..GroupInfo::default()
            },
            GroupInfo {
                tag: "LoopB".to_string(),
                group_type: "selector".to_string(),
                now: "LoopA".to_string(),
                ..GroupInfo::default()
            },
        ];
        assert_eq!(
            resolve_delay_refresh_target("LoopA", &cycle_groups, &empty_selected, &nodes),
            Some(DelayRefreshTarget::AllNodes)
        );
        let mut disabled_node = TsubasaNode::new(
            "Disabled-01".to_string(),
            "203.0.113.11:8443".to_string(),
            "secret".to_string(),
        );
        disabled_node.enabled = false;
        assert_eq!(
            resolve_delay_refresh_target("Disabled-01", &[], &empty_selected, &[disabled_node]),
            None
        );
    }
}
