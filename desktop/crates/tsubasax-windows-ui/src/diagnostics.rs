use std::collections::VecDeque;
use std::fmt::Write as _;
use std::fs::{self, File};
use std::io::Write as _;
use std::path::Path;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use thiserror::Error;
use time::OffsetDateTime;
use time::format_description::well_known::Rfc3339;
use zip::CompressionMethod;
use zip::ZipWriter;
use zip::write::SimpleFileOptions;

use crate::model::{
    AppConfig, DEFAULT_LOG_RETENTION_BYTES, DEFAULT_LOG_RETENTION_DAYS, MAX_DIAGNOSTIC_BUNDLE_BYTES,
};
use crate::storage::{AppPaths, StorageError, enforce_dir_budget};

pub const DEFAULT_LOG_RING_CAPACITY: usize = 2000;
const MAX_SINGLE_LOG_FILE_EXCERPT: usize = 2 * 1024 * 1024;

#[derive(Debug, Error)]
pub enum DiagnosticsError {
    #[error("文件读写失败: {0}")]
    Io(#[from] std::io::Error),
    #[error("ZIP 打包失败: {0}")]
    Zip(#[from] zip::result::ZipError),
    #[error("JSON 序列化失败: {0}")]
    Json(#[from] serde_json::Error),
    #[error("存储治理失败: {0}")]
    Storage(#[from] StorageError),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum LogLevel {
    Debug,
    #[default]
    Info,
    Warning,
    Error,
}

impl LogLevel {
    #[must_use]
    pub fn parse_loose(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "debug" | "trace" => Self::Debug,
            "warn" | "warning" => Self::Warning,
            "error" | "fatal" | "panic" => Self::Error,
            _ => Self::Info,
        }
    }

    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Debug => "DEBUG",
            Self::Info => "INFO",
            Self::Warning => "WARN",
            Self::Error => "ERROR",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LogEntry {
    pub timestamp: String,
    pub level: LogLevel,
    pub source: String,
    pub message: String,
}

#[derive(Debug, Clone)]
pub struct LogRingBuffer {
    entries: VecDeque<LogEntry>,
    capacity: usize,
}

impl Default for LogRingBuffer {
    fn default() -> Self {
        Self::new(DEFAULT_LOG_RING_CAPACITY)
    }
}

impl LogRingBuffer {
    #[must_use]
    pub fn new(capacity: usize) -> Self {
        let cap = capacity.max(64);
        Self {
            entries: VecDeque::with_capacity(cap),
            capacity: cap,
        }
    }

    pub fn push(&mut self, level: LogLevel, source: impl Into<String>, message: impl Into<String>) {
        if self.entries.len() >= self.capacity {
            let _ = self.entries.pop_front();
        }
        let timestamp = OffsetDateTime::now_utc()
            .format(&Rfc3339)
            .unwrap_or_else(|_| "unknown".to_string());
        self.entries.push_back(LogEntry {
            timestamp,
            level,
            source: source.into(),
            message: redact_text(&message.into()),
        });
    }

    pub fn clear(&mut self) {
        self.entries.clear();
    }

    #[must_use]
    pub fn len(&self) -> usize {
        self.entries.len()
    }

    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    #[must_use]
    pub fn snapshot_vec(&self) -> Vec<LogEntry> {
        self.entries.iter().cloned().collect()
    }

    #[must_use]
    pub fn filtered(&self, min_level: LogLevel, keyword: &str) -> Vec<&LogEntry> {
        let needle = keyword.trim().to_ascii_lowercase();
        self.entries
            .iter()
            .filter(|entry| entry.level >= min_level)
            .filter(|entry| {
                needle.is_empty()
                    || entry.message.to_ascii_lowercase().contains(&needle)
                    || entry.source.to_ascii_lowercase().contains(&needle)
            })
            .collect()
    }
}

/// Applies the 50 MiB / 7-day retention policy on the log directory.
pub fn enforce_log_retention(log_dir: &Path) -> Result<usize, DiagnosticsError> {
    let max_age = Duration::from_secs(DEFAULT_LOG_RETENTION_DAYS * 24 * 3600);
    Ok(enforce_dir_budget(
        log_dir,
        DEFAULT_LOG_RETENTION_BYTES,
        Some(max_age),
        &[],
    )?)
}

/// Scrubs credentials, subscription tokens, bearer headers, JSON secret fields, and OS usernames.
#[must_use]
pub fn redact_text(input: &str) -> String {
    let mut s = tsubasax_logging::redact_uri(input);
    s = redact_tsubasa_userinfo(&s);
    s = redact_sub_path_token(&s);
    s = redact_bearer_tokens(&s);
    s = redact_key_value_tokens(&s);
    s = redact_json_secret_fields(&s);
    s = redact_user_home_paths(&s);
    s
}

/// Produces a sanitized copy of `AppConfig` safe for inclusion in diagnostic bundles.
#[must_use]
pub fn redact_config(config: &AppConfig) -> AppConfig {
    let mut copy = config.clone();
    for node in &mut copy.nodes {
        if !node.password.is_empty() {
            node.password = "<redacted>".to_string();
        }
        if !node.via.is_empty() {
            node.via = "<redacted>".to_string();
        }
    }
    for sub in &mut copy.subscriptions {
        sub.url = redact_text(&sub.url);
    }
    for dev in &mut copy.settings.lan_devices {
        if !dev.key.is_empty() {
            dev.key = "<redacted>".to_string();
        }
    }
    copy
}

#[derive(Debug, Clone, Serialize)]
pub struct DiagnosticMetadata {
    pub exported_at_utc: String,
    pub app_version: String,
    pub os: String,
    pub arch: String,
    pub portable_mode: bool,
    pub helper_summary: String,
    pub node_count: usize,
    pub subscription_count: usize,
    pub rule_count: usize,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExportReport {
    pub output_path: std::path::PathBuf,
    pub total_uncompressed_bytes: usize,
    pub archived_files: usize,
    pub truncated: bool,
}

/// Exports a redacted diagnostic ZIP bundle capped strictly at `MAX_DIAGNOSTIC_BUNDLE_BYTES` (20 MiB).
#[allow(clippy::too_many_lines)]
pub fn export_redacted_bundle(
    output_path: &Path,
    paths: &AppPaths,
    config: &AppConfig,
    logs: &LogRingBuffer,
    helper_summary: &str,
) -> Result<ExportReport, DiagnosticsError> {
    if let Some(parent) = output_path.parent() {
        fs::create_dir_all(parent)?;
    }

    let canonical_output = fs::canonicalize(output_path).ok();
    let output_file_name = output_path.file_name().map(std::ffi::OsStr::to_os_string);

    let file = File::create(output_path)?;
    let mut zip = ZipWriter::new(file);
    let options = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);

    let mut budget_remaining = MAX_DIAGNOSTIC_BUNDLE_BYTES;
    let mut total_written = 0_usize;
    let mut archived_files = 0_usize;
    let mut truncated = false;

    let metadata = DiagnosticMetadata {
        exported_at_utc: OffsetDateTime::now_utc()
            .format(&Rfc3339)
            .unwrap_or_else(|_| "unknown".to_string()),
        app_version: env!("CARGO_PKG_VERSION").to_string(),
        os: std::env::consts::OS.to_string(),
        arch: std::env::consts::ARCH.to_string(),
        portable_mode: paths.portable,
        helper_summary: redact_text(helper_summary),
        node_count: config.nodes.len(),
        subscription_count: config.subscriptions.len(),
        rule_count: config.user_rules.len(),
    };
    let meta_bytes = serde_json::to_vec_pretty(&metadata)?;
    write_budgeted_entry(
        &mut zip,
        options,
        "metadata.json",
        &meta_bytes,
        &mut budget_remaining,
        &mut total_written,
        &mut archived_files,
        &mut truncated,
    )?;

    let sanitized_cfg = redact_config(config);
    let cfg_bytes = serde_json::to_vec_pretty(&sanitized_cfg)?;
    write_budgeted_entry(
        &mut zip,
        options,
        "config.redacted.json",
        &cfg_bytes,
        &mut budget_remaining,
        &mut total_written,
        &mut archived_files,
        &mut truncated,
    )?;

    let mut runtime_logs = String::new();
    for entry in logs.filtered(LogLevel::Debug, "") {
        let _ = writeln!(
            runtime_logs,
            "[{}] [{}] [{}] {}",
            entry.timestamp,
            entry.level.as_str(),
            entry.source,
            redact_text(&entry.message)
        );
    }
    write_budgeted_entry(
        &mut zip,
        options,
        "runtime-ring-logs.txt",
        runtime_logs.as_bytes(),
        &mut budget_remaining,
        &mut total_written,
        &mut archived_files,
        &mut truncated,
    )?;

    if paths.log_dir.is_dir() && budget_remaining > 0 {
        let mut disk_logs: Vec<(std::path::PathBuf, std::time::SystemTime)> = Vec::new();
        if let Ok(entries) = fs::read_dir(&paths.log_dir) {
            for entry in entries.flatten() {
                let p = entry.path();
                if p.components()
                    .any(|c| c.as_os_str().eq_ignore_ascii_case("mesh"))
                {
                    continue;
                }
                if p.extension()
                    .is_some_and(|ext| ext.eq_ignore_ascii_case("zip"))
                {
                    continue;
                }
                if canonical_output
                    .as_ref()
                    .is_some_and(|c| fs::canonicalize(&p).ok().as_ref() == Some(c))
                    || (p == output_path)
                    || (output_file_name.as_deref() == p.file_name()
                        && p.parent() == output_path.parent())
                {
                    continue;
                }
                if let Ok(meta) = entry.metadata()
                    && meta.is_file()
                {
                    let modified = meta.modified().unwrap_or(std::time::SystemTime::UNIX_EPOCH);
                    disk_logs.push((p, modified));
                }
            }
        }
        disk_logs.sort_by_key(|a| std::cmp::Reverse(a.1));

        for (log_path, _) in disk_logs {
            if budget_remaining == 0 {
                truncated = true;
                break;
            }
            let Ok(raw) = fs::read(&log_path) else {
                continue;
            };
            let slice = if raw.len() > MAX_SINGLE_LOG_FILE_EXCERPT {
                truncated = true;
                &raw[raw.len() - MAX_SINGLE_LOG_FILE_EXCERPT..]
            } else {
                raw.as_slice()
            };
            let redacted = redact_text(&String::from_utf8_lossy(slice));
            let name = log_path.file_name().map_or_else(
                || "log.txt".to_string(),
                |n| n.to_string_lossy().into_owned(),
            );
            write_budgeted_entry(
                &mut zip,
                options,
                &format!("logs/{name}"),
                redacted.as_bytes(),
                &mut budget_remaining,
                &mut total_written,
                &mut archived_files,
                &mut truncated,
            )?;
        }
    }

    zip.finish()?;

    Ok(ExportReport {
        output_path: output_path.to_path_buf(),
        total_uncompressed_bytes: total_written,
        archived_files,
        truncated,
    })
}

#[allow(clippy::too_many_arguments)]
fn write_budgeted_entry(
    zip: &mut ZipWriter<File>,
    options: SimpleFileOptions,
    entry_name: &str,
    data: &[u8],
    budget_remaining: &mut usize,
    total_written: &mut usize,
    archived_files: &mut usize,
    truncated: &mut bool,
) -> Result<(), DiagnosticsError> {
    if *budget_remaining == 0 {
        *truncated = true;
        return Ok(());
    }
    let slice = if data.len() > *budget_remaining {
        *truncated = true;
        &data[..*budget_remaining]
    } else {
        data
    };
    zip.start_file(entry_name, options)?;
    zip.write_all(slice)?;
    *budget_remaining = budget_remaining.saturating_sub(slice.len());
    *total_written = total_written.saturating_add(slice.len());
    *archived_files += 1;
    Ok(())
}

fn redact_tsubasa_userinfo(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(pos) = find_ascii_case_insensitive(rest, "tsubasa://") {
        let prefix_end = pos + "tsubasa://".len();
        out.push_str(&rest[..prefix_end]);
        let after = &rest[prefix_end..];
        let token_end = after
            .find(|c: char| c.is_whitespace() || matches!(c, '"' | '\'' | '<' | '>' | ')'))
            .unwrap_or(after.len());
        let segment = &after[..token_end];
        if let Some(at_pos) = segment.find('@') {
            out.push_str("<redacted>");
            out.push_str(&segment[at_pos..]);
        } else {
            out.push_str(segment);
        }
        rest = &after[token_end..];
    }
    out.push_str(rest);
    out
}

fn redact_sub_path_token(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(pos) = find_ascii_case_insensitive(rest, "/sub/") {
        let token_start = pos + "/sub/".len();
        out.push_str(&rest[..token_start]);
        let after = &rest[token_start..];
        let token_len = after
            .find(|c: char| !matches!(c, 'A'..='Z' | 'a'..='z' | '0'..='9' | '-' | '_' | '.' | '~'))
            .unwrap_or(after.len());
        if token_len > 0 {
            out.push_str("<redacted>");
        }
        rest = &after[token_len..];
    }
    out.push_str(rest);
    out
}

fn redact_bearer_tokens(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(pos) = find_ascii_case_insensitive(rest, "bearer ") {
        let after_kw = pos + "bearer ".len();
        out.push_str(&rest[..after_kw]);
        let after = &rest[after_kw..];
        let ws_len = after.len() - after.trim_start_matches(' ').len();
        out.push_str(&after[..ws_len]);
        let token_part = &after[ws_len..];
        let token_len = token_part
            .find(|c: char| c.is_whitespace() || matches!(c, '"' | '\'' | ',' | ';'))
            .unwrap_or(token_part.len());
        if token_len > 0 {
            out.push_str("<redacted>");
        }
        rest = &token_part[token_len..];
    }
    out.push_str(rest);
    out
}

fn redact_key_value_tokens(input: &str) -> String {
    let mut result = input.to_string();
    for key in [
        "token=",
        "via_password=",
        "via_psk=",
        "via=",
        "password=",
        "psk=",
        "secret=",
        "bearer_token=",
        "access_token=",
        "api_key=",
        "authorization=",
        "cookie=",
    ] {
        let mut out = String::with_capacity(result.len());
        let mut rest = result.as_str();
        while let Some(pos) = find_ascii_case_insensitive(rest, key) {
            let val_start = pos + key.len();
            out.push_str(&rest[..val_start]);
            let after = &rest[val_start..];
            if let Some(quoted) = after.strip_prefix('"')
                && let Some(end) = find_unescaped_quote(quoted)
            {
                out.push_str("\"<redacted>\"");
                rest = &quoted[end + 1..];
                continue;
            }
            if let Some(quoted) = after.strip_prefix('\'')
                && let Some(end) = quoted.find('\'')
            {
                out.push_str("'<redacted>'");
                rest = &quoted[end + 1..];
                continue;
            }
            let val_len = after
                .find(|c: char| {
                    c.is_whitespace() || matches!(c, '&' | '#' | '"' | '\'' | ')' | ',' | ';')
                })
                .unwrap_or(after.len());
            if val_len > 0 {
                out.push_str("<redacted>");
            }
            rest = &after[val_len..];
        }
        out.push_str(rest);
        result = out;
    }
    result
}

fn redact_json_secret_fields(input: &str) -> String {
    const SECRET_KEYS: &[&str] = &[
        "password",
        "psk",
        "via_password",
        "via_psk",
        "via",
        "secret",
        "bearer_token",
        "token",
        "access_token",
        "authorization",
        "api_key",
    ];

    let mut result = input.to_string();
    for key in SECRET_KEYS {
        let plain_key = format!("\"{key}\"");
        result = redact_json_key_pattern(&result, &plain_key, "\"", false);
        let escaped_key = format!("\\\"{key}\\\"");
        result = redact_json_key_pattern(&result, &escaped_key, "\\\"", true);
    }
    result
}

fn redact_json_key_pattern(input: &str, key_pat: &str, quote: &str, escaped: bool) -> String {
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(pos) = find_ascii_case_insensitive(rest, key_pat) {
        let after_key = pos + key_pat.len();
        out.push_str(&rest[..after_key]);
        let tail = &rest[after_key..];
        let trimmed_ws = tail.trim_start();
        if let Some(after_colon) = trimmed_ws.strip_prefix(':') {
            let val_tail = after_colon.trim_start();
            if let Some(after_quote) = val_tail.strip_prefix(quote) {
                let end_idx = if escaped {
                    after_quote.find("\\\"")
                } else {
                    find_unescaped_quote(after_quote)
                };
                if let Some(end_quote) = end_idx {
                    out.push_str(": ");
                    out.push_str(quote);
                    out.push_str("<redacted>");
                    out.push_str(quote);
                    rest = &after_quote[end_quote + quote.len()..];
                    continue;
                }
            }
        }
        rest = tail;
    }
    out.push_str(rest);
    out
}

fn redact_user_home_paths(input: &str) -> String {
    let mut out = input.to_string();
    for env_var in ["USERPROFILE", "USERNAME", "USER"] {
        if let Ok(val) = std::env::var(env_var)
            && val.len() >= 3
        {
            if env_var == "USERPROFILE" {
                out = replace_ascii_case_insensitive(&out, &val, r"C:\Users\<user>");
                let json_escaped = val.replace('\\', r"\\");
                out = replace_ascii_case_insensitive(&out, &json_escaped, r"C:\\Users\\<user>");
                let slash = val.replace('\\', "/");
                out = replace_ascii_case_insensitive(&out, &slash, "C:/Users/<user>");
            } else {
                out = replace_ascii_case_insensitive(
                    &out,
                    &format!(r"\Users\{val}\"),
                    r"\Users\<user>\",
                );
                out = replace_ascii_case_insensitive(
                    &out,
                    &format!(r"\\Users\\{val}\\"),
                    r"\\Users\\<user>\\",
                );
                out = replace_ascii_case_insensitive(
                    &out,
                    &format!("/Users/{val}/"),
                    "/Users/<user>/",
                );
                out =
                    replace_ascii_case_insensitive(&out, &format!("/home/{val}/"), "/home/<user>/");
            }
        }
    }
    out
}

fn replace_ascii_case_insensitive(input: &str, needle: &str, replacement: &str) -> String {
    if needle.is_empty() {
        return input.to_string();
    }
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(pos) = find_ascii_case_insensitive(rest, needle) {
        out.push_str(&rest[..pos]);
        out.push_str(replacement);
        rest = &rest[pos + needle.len()..];
    }
    out.push_str(rest);
    out
}

fn find_ascii_case_insensitive(haystack: &str, needle: &str) -> Option<usize> {
    let needle_bytes = needle.as_bytes();
    if needle_bytes.is_empty() || haystack.len() < needle_bytes.len() {
        return None;
    }
    haystack
        .as_bytes()
        .windows(needle_bytes.len())
        .position(|window| {
            window
                .iter()
                .zip(needle_bytes)
                .all(|(a, b)| a.eq_ignore_ascii_case(b))
        })
}

fn find_unescaped_quote(s: &str) -> Option<usize> {
    let bytes = s.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'\\' {
            i += 2;
            continue;
        }
        if bytes[i] == b'"' {
            return Some(i);
        }
        i += 1;
    }
    None
}
