use std::collections::{BTreeMap, HashSet};
use std::time::Duration;

use url::Url;

use crate::control_api::{GroupInfo, OutboundTelemetry, PathTelemetry};
use crate::model::{
    AppConfig, GROUP_AI, GROUP_AUTO, GROUP_DEFAULT, GROUP_FALLBACK, OUTBOUND_DIRECT,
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

        if matches!(telemetry.active_transport.as_str(), "tcp" | "tcp_tls") {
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

impl ChannelIndicator {
    #[must_use]
    pub fn from_telemetry(telemetry: &OutboundTelemetry) -> Option<Self> {
        if telemetry.quiesced {
            return Some(Self::Quiesced);
        }
        if telemetry.active_transport == "faketcp" {
            return Some(Self::FakeTcp);
        }
        match telemetry.channel_mode.as_str() {
            "idle" => Some(Self::Idle),
            "udp_streams_bbr" | "udp_packet" => Some(Self::Udp),
            "tcp_tls" | "tcp" => Some(Self::TcpFallback),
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

/// SI (1000-based) byte formatting ported from `DesktopByteFormat`: totals keep three
/// significant digits (2.48 GB, 318 MB) while rates keep one decimal below 100 (12.8 MB/s).
#[must_use]
pub fn format_si_bytes(bytes: u64) -> String {
    let (value, unit) = scale_si(bytes, 2);
    format!("{value} {unit}")
}

#[must_use]
pub fn format_si_rate(bytes_per_sec: u64) -> String {
    let (value, unit) = scale_si(bytes_per_sec, 1);
    format!("{value} {unit}/s")
}

/// Splits a rate into its numeric part and unit, for large metric typography.
#[must_use]
pub fn split_si_rate(bytes_per_sec: u64) -> (String, String) {
    let (value, unit) = scale_si(bytes_per_sec, 1);
    (value, format!("{unit}/s"))
}

const SI_UNITS: [&str; 6] = ["B", "KB", "MB", "GB", "TB", "PB"];

#[allow(
    clippy::cast_precision_loss,
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss
)]
fn scale_si(raw: u64, max_decimals: usize) -> (String, &'static str) {
    let mut value = raw as f64;
    let mut index = 0;
    while value >= 1000.0 && index < SI_UNITS.len() - 1 {
        value /= 1000.0;
        index += 1;
    }
    if index == 0 {
        return (format!("{}", value.round() as u64), SI_UNITS[0]);
    }
    let mut decimals = si_decimals(value, max_decimals);
    let scale = 10f64.powi(i32::try_from(decimals).unwrap_or(0));
    let rounded = (value * scale).round() / scale;
    if rounded >= 1000.0 && index < SI_UNITS.len() - 1 {
        value = rounded / 1000.0;
        index += 1;
        decimals = max_decimals;
    } else {
        value = rounded;
        decimals = si_decimals(value, max_decimals);
    }
    (format!("{value:.decimals$}"), SI_UNITS[index])
}

fn si_decimals(value: f64, max_decimals: usize) -> usize {
    let natural = usize::from(value < 10.0) + usize::from(value < 100.0);
    natural.min(max_decimals)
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
    if tag.eq_ignore_ascii_case(OUTBOUND_DIRECT) {
        "Direct".to_string()
    } else {
        tag.to_string()
    }
}

/// Synthesizes fallback members for a built-in selector group when live core snapshots are absent.
#[must_use]
pub fn default_group_members(group_tag: &str, cfg: &AppConfig) -> Vec<String> {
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

/// Follows nested group `now` links with cycle protection and returns the resolved leaf tag.
#[must_use]
pub fn resolve_leaf_outbound(start: &str, groups: &[GroupInfo]) -> String {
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

/// Resolves a member into `(display_chain, leaf_tag)` (e.g. `"自动选择 › Tokyo-01"`).
#[must_use]
pub fn resolve_member_chain(member: &str, groups: &[GroupInfo]) -> (String, String) {
    let leaf = resolve_leaf_outbound(member, groups);
    let top_display = display_outbound_tag(member);
    if leaf == member {
        (top_display, leaf)
    } else {
        let leaf_display = display_outbound_tag(&leaf);
        (format!("{top_display} › {leaf_display}"), leaf)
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
    let (_, leaf) = resolve_member_chain(member, groups);
    if leaf.eq_ignore_ascii_case(OUTBOUND_DIRECT) {
        return DelayReading::Direct;
    }
    if let Some(recorded) = node_delays.get(&leaf).copied() {
        return match recorded {
            Some(ms) if ms > 0 => DelayReading::Measured(ms),
            _ => DelayReading::Timeout,
        };
    }

    let mut current = member;
    let mut visited = HashSet::new();
    visited.insert(current);
    while let Some(nested) = groups.iter().find(|g| g.tag == current) {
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
            assert!(eval.evaluate(Some(&telemetry(0.30, 30))).is_degraded());
        }
        assert_eq!(
            eval.evaluate(Some(&telemetry(0.30, 30))),
            LinkHealthStatus::Healthy
        );

        let quiesced = OutboundTelemetry {
            quiesced: true,
            ..telemetry(0.5, 99)
        };
        assert_eq!(eval.evaluate(Some(&quiesced)), LinkHealthStatus::Healthy);
        assert_eq!(eval.evaluate(None), LinkHealthStatus::Healthy);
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
    fn si_formatting_matches_desktop_typography() {
        assert_eq!(format_si_bytes(0), "0 B");
        assert_eq!(format_si_bytes(999), "999 B");
        assert_eq!(format_si_bytes(2_480_000_000), "2.48 GB");
        assert_eq!(format_si_bytes(318_000_000), "318 MB");
        assert_eq!(format_si_bytes(999_999), "1.00 MB");
        assert_eq!(format_si_rate(12_800_000), "12.8 MB/s");
        assert_eq!(format_si_rate(3_200_000), "3.2 MB/s");
        assert_eq!(format_si_rate(512), "512 B/s");
        assert_eq!(
            split_si_rate(12_800_000),
            ("12.8".to_string(), "MB/s".to_string())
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
    fn valid_http_url_accepts_case_insensitive_scheme_and_rejects_empty_host() {
        assert!(is_valid_http_url("HTTPS://Example.COM/sub"));
        assert!(is_valid_http_url("http://127.0.0.1:8080/sub"));
        assert!(!is_valid_http_url("https://"));
        assert!(!is_valid_http_url("ftp://example.com/file"));
        assert!(!is_valid_http_url("not a url"));
    }
}
