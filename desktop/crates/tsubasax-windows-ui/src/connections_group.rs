use std::borrow::Cow;
use std::collections::HashMap;

use crate::control_api::ActiveConnection;
use crate::presentation::normalize_logical_node_tag;

pub const UNKNOWN_PROCESS_LABEL: &str = "系统/其他";
const UNKNOWN_PROCESS_KEY: &str = "__system__";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ConnectionProcessGroup {
    pub process_key: String,
    pub display_name: String,
    pub connection_count: usize,
    pub upload_bytes: u64,
    pub download_bytes: u64,
    pub total_bytes: u64,
    pub upload_bps: u64,
    pub download_bps: u64,
    pub primary_outbound: String,
    pub primary_rule: String,
    pub connection_ids: Vec<String>,
}

fn extract_process_identity(conn: &ActiveConnection) -> (Cow<'_, str>, &str) {
    let raw = conn.display_process().trim();
    if raw.is_empty() || raw == "-" {
        (Cow::Borrowed(UNKNOWN_PROCESS_KEY), UNKNOWN_PROCESS_LABEL)
    } else if raw.bytes().all(|b| !b.is_ascii_uppercase()) {
        (Cow::Borrowed(raw), raw)
    } else {
        (Cow::Owned(raw.to_ascii_lowercase()), raw)
    }
}

#[must_use]
pub fn normalized_process_name(conn: &ActiveConnection) -> String {
    extract_process_identity(conn).1.to_string()
}

#[must_use]
pub fn normalized_process_key(conn: &ActiveConnection) -> String {
    extract_process_identity(conn).0.into_owned()
}

fn connection_primary_outbound(conn: &ActiveConnection) -> &str {
    conn.chains
        .first()
        .map_or("-", |tag| normalize_logical_node_tag(tag))
}

fn connection_rule_label(conn: &ActiveConnection) -> Cow<'_, str> {
    if conn.rule_payload.is_empty() {
        let trimmed = conn.rule.trim();
        if trimmed.is_empty() {
            Cow::Borrowed("-")
        } else {
            Cow::Borrowed(trimmed)
        }
    } else {
        Cow::Owned(format!("{} ({})", conn.rule, conn.rule_payload))
    }
}

fn most_frequent_str(counts: &HashMap<&str, usize>) -> String {
    counts
        .iter()
        .max_by(|(a_label, a_cnt), (b_label, b_cnt)| {
            a_cnt.cmp(b_cnt).then_with(|| b_label.cmp(a_label))
        })
        .map_or_else(|| "-".to_string(), |(label, _)| (*label).to_string())
}

fn most_frequent_cow(counts: &HashMap<Cow<'_, str>, usize>) -> String {
    counts
        .iter()
        .max_by(|(a_label, a_cnt), (b_label, b_cnt)| {
            a_cnt
                .cmp(b_cnt)
                .then_with(|| b_label.as_ref().cmp(a_label.as_ref()))
        })
        .map_or_else(|| "-".to_string(), |(label, _)| label.as_ref().to_string())
}

#[must_use]
pub fn aggregate_connections_by_process<S: std::hash::BuildHasher>(
    connections: &[&ActiveConnection],
    prev_bytes: &HashMap<String, (u64, u64), S>,
    elapsed_ms: u64,
) -> Vec<ConnectionProcessGroup> {
    struct Acc<'a> {
        display_name: &'a str,
        connection_count: usize,
        upload_bytes: u64,
        download_bytes: u64,
        delta_up: u64,
        delta_down: u64,
        outbound_counts: HashMap<&'a str, usize>,
        rule_counts: HashMap<Cow<'a, str>, usize>,
        conns: Vec<(u64, &'a str)>,
    }

    let mut groups: HashMap<Cow<'_, str>, Acc<'_>> =
        HashMap::with_capacity(connections.len().min(64));
    for &conn in connections {
        let (key, display_name) = extract_process_identity(conn);
        let (prev_up, prev_down) = prev_bytes
            .get(&conn.id)
            .copied()
            .unwrap_or((conn.upload, conn.download));
        let delta_up = conn.upload.saturating_sub(prev_up);
        let delta_down = conn.download.saturating_sub(prev_down);

        let entry = groups.entry(key).or_insert_with(|| Acc {
            display_name,
            connection_count: 0,
            upload_bytes: 0,
            download_bytes: 0,
            delta_up: 0,
            delta_down: 0,
            outbound_counts: HashMap::new(),
            rule_counts: HashMap::new(),
            conns: Vec::new(),
        });

        entry.connection_count += 1;
        entry.upload_bytes = entry.upload_bytes.saturating_add(conn.upload);
        entry.download_bytes = entry.download_bytes.saturating_add(conn.download);
        entry.delta_up = entry.delta_up.saturating_add(delta_up);
        entry.delta_down = entry.delta_down.saturating_add(delta_down);

        *entry
            .outbound_counts
            .entry(connection_primary_outbound(conn))
            .or_insert(0) += 1;
        *entry
            .rule_counts
            .entry(connection_rule_label(conn))
            .or_insert(0) += 1;
        entry
            .conns
            .push((conn.upload.saturating_add(conn.download), conn.id.as_str()));
    }

    let mut result: Vec<ConnectionProcessGroup> = groups
        .into_iter()
        .map(|(process_key, mut acc)| {
            acc.conns.sort_by(|(a_bytes, a_id), (b_bytes, b_id)| {
                b_bytes.cmp(a_bytes).then_with(|| a_id.cmp(b_id))
            });
            let connection_ids = acc
                .conns
                .into_iter()
                .map(|(_, id)| id.to_string())
                .collect();
            let total_bytes = acc.upload_bytes.saturating_add(acc.download_bytes);
            let upload_bps = acc
                .delta_up
                .saturating_mul(1000)
                .checked_div(elapsed_ms)
                .unwrap_or(0);
            let download_bps = acc
                .delta_down
                .saturating_mul(1000)
                .checked_div(elapsed_ms)
                .unwrap_or(0);
            ConnectionProcessGroup {
                process_key: process_key.into_owned(),
                display_name: acc.display_name.to_string(),
                connection_count: acc.connection_count,
                upload_bytes: acc.upload_bytes,
                download_bytes: acc.download_bytes,
                total_bytes,
                upload_bps,
                download_bps,
                primary_outbound: most_frequent_str(&acc.outbound_counts),
                primary_rule: most_frequent_cow(&acc.rule_counts),
                connection_ids,
            }
        })
        .collect();

    result.sort_by(|a, b| {
        b.total_bytes
            .cmp(&a.total_bytes)
            .then_with(|| b.connection_count.cmp(&a.connection_count))
            .then_with(|| a.display_name.cmp(&b.display_name))
    });
    result
}

#[derive(Debug, Clone, Default)]
pub struct ConnectionOrderFreeze {
    frozen: bool,
    frozen_ids: Vec<String>,
    frozen_groups: Vec<String>,
}

impl ConnectionOrderFreeze {
    #[must_use]
    pub const fn is_frozen(&self) -> bool {
        self.frozen
    }

    pub fn freeze(&mut self, ordered_ids: Vec<String>, ordered_groups: Vec<String>) {
        self.frozen = true;
        self.frozen_ids = ordered_ids;
        self.frozen_groups = ordered_groups;
    }

    pub fn unfreeze(&mut self) {
        self.frozen = false;
        self.frozen_ids.clear();
        self.frozen_groups.clear();
    }

    #[must_use]
    pub fn apply_to_connections<'a>(
        &self,
        sorted_live: &[&'a ActiveConnection],
    ) -> Vec<&'a ActiveConnection> {
        if !self.frozen {
            return sorted_live.to_vec();
        }
        let by_id: HashMap<&str, &'a ActiveConnection> =
            sorted_live.iter().map(|c| (c.id.as_str(), *c)).collect();
        self.frozen_ids
            .iter()
            .filter_map(|id| by_id.get(id.as_str()).copied())
            .collect()
    }

    #[must_use]
    pub fn apply_to_groups(
        &self,
        sorted_live: Vec<ConnectionProcessGroup>,
    ) -> Vec<ConnectionProcessGroup> {
        if !self.frozen {
            return sorted_live;
        }
        let mut by_key: HashMap<String, ConnectionProcessGroup> = sorted_live
            .into_iter()
            .map(|g| (g.process_key.clone(), g))
            .collect();
        self.frozen_groups
            .iter()
            .filter_map(|key| by_key.remove(key))
            .collect()
    }
}
