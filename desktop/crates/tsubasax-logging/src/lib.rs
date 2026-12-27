use std::borrow::Cow;
use std::fmt::{self, Write as _};
use std::io::{self, IsTerminal};
use std::path::PathBuf;
use std::str::FromStr;
use std::time::{SystemTime, UNIX_EPOCH};

use tracing::field::{Field, Visit};
use tracing::{Event, Level, Subscriber};
use tracing_appender::non_blocking::WorkerGuard;
use tracing_appender::rolling::{RollingFileAppender, Rotation};
use tracing_subscriber::field::RecordFields;
use tracing_subscriber::fmt::format::Writer;
use tracing_subscriber::fmt::{FmtContext, FormatEvent, FormatFields, FormattedFields, MakeWriter};
use tracing_subscriber::layer::SubscriberExt;
use tracing_subscriber::registry::LookupSpan;
use tracing_subscriber::util::SubscriberInitExt;
use tracing_subscriber::{EnvFilter, Layer, Registry};

pub const REDACTED_PLACEHOLDER: &str = "[REDACTED]";

pub mod fields {
    pub const COMPONENT: &str = "component";
    pub const EVENT: &str = "event";
    pub const NODE_ID: &str = "node_id";
    pub const CONN_ID: &str = "conn_id";
    pub const INBOUND: &str = "inbound";
    pub const OUTBOUND: &str = "outbound";
    pub const RULE: &str = "rule";
    pub const MODE: &str = "mode";
    pub const ERR: &str = "err";
}

const SENSITIVE_KEY_TOKENS: &[&str] = &[
    "password",
    "passwd",
    "pwd",
    "psk",
    "token",
    "secret",
    "authorization",
    "credential",
    "credentials",
    "apikey",
    "privatekey",
    "passphrase",
    "cookie",
    "via",
    "lankey",
    "sockskey",
];

const RESERVED_JSON_KEYS: &[&str] = &[
    "time",
    "level",
    "target",
    "component",
    "file",
    "line",
    "spans",
    "msg",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LogFormat {
    Auto,
    Json,
    Pretty,
}

impl FromStr for LogFormat {
    type Err = InitError;

    fn from_str(raw: &str) -> Result<Self, Self::Err> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "auto" => Ok(Self::Auto),
            "json" => Ok(Self::Json),
            "pretty" => Ok(Self::Pretty),
            other => Err(InitError::InvalidFormat(other.to_string())),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FileRotationConfig {
    pub directory: PathBuf,
    pub file_prefix: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Config {
    pub component: String,
    pub format: LogFormat,
    pub filter: String,
    pub add_source: bool,
    pub no_color: bool,
    pub file_rotation: Option<FileRotationConfig>,
}

impl Default for Config {
    fn default() -> Self {
        let filter = std::env::var("RUST_LOG").unwrap_or_else(|_| "info".to_string());
        let no_color = std::env::var_os("NO_COLOR").is_some();
        Self {
            component: String::new(),
            format: LogFormat::Auto,
            filter,
            add_source: true,
            no_color,
            file_rotation: None,
        }
    }
}

// Guards must stay alive in the caller's main scope so non-blocking writers flush on shutdown.
#[must_use]
pub struct LogGuard {
    _guards: Vec<WorkerGuard>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum InitError {
    InvalidFormat(String),
    InvalidFilter(String),
    FileAppender(String),
    AlreadyInitialized,
}

impl fmt::Display for InitError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidFormat(v) => write!(f, "invalid log format: {v}"),
            Self::InvalidFilter(v) => write!(f, "invalid log filter: {v}"),
            Self::FileAppender(v) => write!(f, "failed to initialize rolling file appender: {v}"),
            Self::AlreadyInitialized => {
                f.write_str("global tracing subscriber already initialized")
            }
        }
    }
}

impl std::error::Error for InitError {}

// Type-driven redaction guarantees secrets never leak regardless of Display or Debug formatting.
#[derive(Clone, PartialEq, Eq)]
pub struct Secret<T>(T);

impl<T> Secret<T> {
    #[must_use]
    pub const fn new(value: T) -> Self {
        Self(value)
    }

    #[must_use]
    pub const fn expose(&self) -> &T {
        &self.0
    }
}

impl<T> fmt::Debug for Secret<T> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(REDACTED_PLACEHOLDER)
    }
}

impl<T> fmt::Display for Secret<T> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(REDACTED_PLACEHOLDER)
    }
}

#[must_use]
pub fn resolve_format(requested: LogFormat, is_tty: bool) -> LogFormat {
    match requested {
        LogFormat::Json => LogFormat::Json,
        LogFormat::Pretty => LogFormat::Pretty,
        LogFormat::Auto => {
            if is_tty {
                LogFormat::Pretty
            } else {
                LogFormat::Json
            }
        }
    }
}

#[must_use]
pub fn is_sensitive_key(key: &str) -> bool {
    let trimmed = key.trim();
    if trimmed.is_empty() {
        return false;
    }
    // Zero-allocation ASCII fast path for the overwhelming majority of tracing field names.
    if trimmed.is_ascii() && trimmed.len() <= 64 {
        let mut stack_buf = [0u8; 64];
        let mut has_delim_or_upper = false;
        for (idx, &b) in trimmed.as_bytes().iter().enumerate() {
            if matches!(b, b'_' | b'-' | b'.' | b' ' | b'\t') || b.is_ascii_uppercase() {
                has_delim_or_upper = true;
            }
            stack_buf[idx] = b.to_ascii_lowercase();
        }
        if let Ok(lower) = std::str::from_utf8(&stack_buf[..trimmed.len()]) {
            if SENSITIVE_KEY_TOKENS.contains(&lower) {
                return true;
            }
            if !has_delim_or_upper {
                return false;
            }
        }
    }
    let tokens = split_identifier_tokens(trimmed);
    if tokens.is_empty() {
        return false;
    }
    let mut joined = String::new();
    for (idx, tok) in tokens.iter().enumerate() {
        if SENSITIVE_KEY_TOKENS.contains(&tok.as_str()) {
            return true;
        }
        if idx > 0 {
            let pair = format!("{}{}", tokens[idx - 1], tok);
            if SENSITIVE_KEY_TOKENS.contains(&pair.as_str()) {
                return true;
            }
        }
        joined.push_str(tok);
    }
    SENSITIVE_KEY_TOKENS.contains(&joined.as_str())
}

fn split_identifier_tokens(raw: &str) -> Vec<String> {
    let chars: Vec<char> = raw.chars().collect();
    let mut tokens = Vec::new();
    let mut cur = String::new();

    for (i, &c) in chars.iter().enumerate() {
        if matches!(c, '_' | '-' | '.') || c.is_whitespace() {
            if !cur.is_empty() {
                tokens.push(std::mem::take(&mut cur));
            }
            continue;
        }
        if !cur.is_empty() && c.is_uppercase() {
            let prev = chars[i - 1];
            let next_is_lower = chars.get(i + 1).copied().is_some_and(char::is_lowercase);
            if prev.is_lowercase()
                || prev.is_ascii_digit()
                || (prev.is_uppercase() && next_is_lower)
            {
                tokens.push(std::mem::take(&mut cur));
            }
        }
        for lc in c.to_lowercase() {
            cur.push(lc);
        }
    }
    if !cur.is_empty() {
        tokens.push(cur);
    }
    tokens
}

const PREFIXED_CREDENTIAL_MARKERS: &[&str] = &[
    "tsubasa-owner:",
    "tsubasa-join:",
    "tsubasa-share:",
    "txlan_",
];

#[must_use]
pub fn redact_uri_cow(raw: &str) -> Cow<'_, str> {
    match redact_uri_schemes(raw) {
        Cow::Borrowed(s) => redact_prefixed_credentials(s),
        Cow::Owned(owned) => match redact_prefixed_credentials(&owned) {
            Cow::Borrowed(_) => Cow::Owned(owned),
            Cow::Owned(redacted) => Cow::Owned(redacted),
        },
    }
}

#[must_use]
pub fn redact_uri(raw: &str) -> String {
    redact_uri_cow(raw).into_owned()
}

fn redact_uri_schemes(raw: &str) -> Cow<'_, str> {
    if !raw.contains("://") {
        return Cow::Borrowed(raw);
    }

    let bytes = raw.as_bytes();
    let mut out = String::new();
    let mut changed = false;
    let mut cursor = 0;

    while cursor < raw.len() {
        let Some(rel) = raw[cursor..].find("://") else {
            break;
        };
        let sep_pos = cursor + rel;
        let scheme_start = find_scheme_start(bytes, sep_pos);
        if scheme_start < cursor || scheme_start == sep_pos {
            cursor = sep_pos + 3;
            continue;
        }

        let uri_end = find_uri_end(bytes, sep_pos + 3);
        let candidate = &raw[scheme_start..uri_end];
        if let Some(redacted) = redact_single_uri(candidate) {
            if changed {
                out.push_str(&raw[cursor..scheme_start]);
            } else {
                out.reserve(raw.len() + 16);
                out.push_str(&raw[..scheme_start]);
                changed = true;
            }
            out.push_str(&redacted);
            cursor = uri_end;
            continue;
        }

        if changed {
            out.push_str(&raw[cursor..uri_end]);
        }
        cursor = uri_end;
    }

    if !changed {
        return Cow::Borrowed(raw);
    }
    out.push_str(&raw[cursor..]);
    Cow::Owned(out)
}

fn find_ascii_ignore_case(haystack: &[u8], start: usize, needle_lower: &[u8]) -> Option<usize> {
    if needle_lower.is_empty() || haystack.len().saturating_sub(start) < needle_lower.len() {
        return None;
    }
    let first_lower = needle_lower[0];
    let first_upper = first_lower.to_ascii_uppercase();
    let limit = haystack.len() - needle_lower.len();
    let mut i = start;
    while i <= limit {
        let b = haystack[i];
        if (b == first_lower || b == first_upper)
            && haystack[i..i + needle_lower.len()].eq_ignore_ascii_case(needle_lower)
        {
            return Some(i);
        }
        i += 1;
    }
    None
}

fn redact_prefixed_credentials(raw: &str) -> Cow<'_, str> {
    let bytes = raw.as_bytes();
    if find_ascii_ignore_case(bytes, 0, b"tsubasa-").is_none()
        && find_ascii_ignore_case(bytes, 0, b"txlan_").is_none()
    {
        return Cow::Borrowed(raw);
    }

    let mut out = String::new();
    let mut changed = false;
    let mut cursor = 0;

    while cursor < raw.len() {
        let mut best: Option<(usize, usize)> = None;
        for prefix in PREFIXED_CREDENTIAL_MARKERS {
            if let Some(abs) = find_ascii_ignore_case(bytes, cursor, prefix.as_bytes())
                && best.is_none_or(|(best_idx, _)| abs < best_idx)
            {
                best = Some((abs, prefix.len()));
            }
        }
        let Some((best_idx, pfx_len)) = best else {
            break;
        };

        let val_start = best_idx + pfx_len;
        if raw[val_start..].starts_with(REDACTED_PLACEHOLDER) {
            let val_end = val_start + REDACTED_PLACEHOLDER.len();
            if changed {
                out.push_str(&raw[cursor..val_end]);
            }
            cursor = val_end;
            continue;
        }
        let val_end = find_mesh_token_end(bytes, val_start);
        if val_end > val_start {
            if changed {
                out.push_str(&raw[cursor..val_start]);
            } else {
                out.reserve(raw.len() + 16);
                out.push_str(&raw[..val_start]);
                changed = true;
            }
            out.push_str(REDACTED_PLACEHOLDER);
            cursor = val_end;
            continue;
        }

        if changed {
            out.push_str(&raw[cursor..val_end]);
        }
        cursor = val_end.max(val_start);
    }

    if !changed {
        return Cow::Borrowed(raw);
    }
    out.push_str(&raw[cursor..]);
    Cow::Owned(out)
}

fn find_mesh_token_end(bytes: &[u8], start: usize) -> usize {
    let mut end = start;
    while end < bytes.len() {
        let b = bytes[end];
        if b <= 0x20
            || b == 0x7f
            || matches!(
                b,
                b'"' | b'\''
                    | b'<'
                    | b'>'
                    | b'`'
                    | b','
                    | b';'
                    | b')'
                    | b']'
                    | b'}'
                    | b'&'
                    | b'#'
                    | b'?'
                    | b'/'
            )
        {
            break;
        }
        end += 1;
    }
    end
}

fn find_scheme_start(bytes: &[u8], sep_pos: usize) -> usize {
    let mut start = sep_pos;
    while start > 0 && is_scheme_char(bytes[start - 1]) {
        start -= 1;
    }
    while start < sep_pos && !bytes[start].is_ascii_alphabetic() {
        start += 1;
    }
    start
}

fn find_uri_end(bytes: &[u8], after_sep: usize) -> usize {
    let mut end = after_sep;
    while end < bytes.len() {
        let b = bytes[end];
        if b <= 0x20 || b == 0x7f || matches!(b, b'"' | b'\'' | b'<' | b'>' | b'`') {
            break;
        }
        end += 1;
    }
    while end > after_sep {
        if matches!(
            bytes[end - 1],
            b',' | b'.' | b')' | b']' | b'}' | b';' | b':'
        ) {
            end -= 1;
        } else {
            break;
        }
    }
    end
}

const fn is_scheme_char(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.')
}

fn redact_single_uri(uri: &str) -> Option<String> {
    let sep_idx = uri.find("://")?;
    let rest = &uri[sep_idx + 3..];
    let (without_fragment, fragment) = match rest.find('#') {
        Some(idx) => (&rest[..idx], Some(&rest[idx..])),
        None => (rest, None),
    };
    let (before_query, query) = match without_fragment.find('?') {
        Some(idx) => (&without_fragment[..idx], Some(&without_fragment[idx + 1..])),
        None => (without_fragment, None),
    };
    let (authority, path) = match before_query.find('/') {
        Some(idx) => (&before_query[..idx], &before_query[idx..]),
        None => (before_query, ""),
    };

    let mut changed = false;
    let redacted_authority = match authority.rfind('@') {
        Some(at_idx) => {
            changed = true;
            format!("{REDACTED_PLACEHOLDER}@{}", &authority[at_idx + 1..])
        }
        None => authority.to_string(),
    };

    let redacted_path = if path.contains("://") {
        let scrubbed = redact_uri(path);
        if scrubbed != path {
            changed = true;
        }
        scrubbed
    } else {
        path.to_string()
    };

    let redacted_query = query.map(|q| match redact_query_string(q) {
        Some(scrubbed) => {
            changed = true;
            scrubbed
        }
        None => q.to_string(),
    });

    let redacted_fragment = fragment.map(|frag| {
        if frag.contains("://") {
            let scrubbed = redact_uri(frag);
            if scrubbed != frag {
                changed = true;
            }
            scrubbed
        } else {
            frag.to_string()
        }
    });

    if !changed {
        return None;
    }

    let mut out = String::with_capacity(uri.len() + 16);
    out.push_str(&uri[..sep_idx + 3]);
    out.push_str(&redacted_authority);
    out.push_str(&redacted_path);
    if let Some(q) = redacted_query {
        out.push('?');
        out.push_str(&q);
    }
    if let Some(frag) = redacted_fragment {
        out.push_str(&frag);
    }
    Some(out)
}

fn redact_query_string(query: &str) -> Option<String> {
    let bytes = query.as_bytes();
    let mut out = String::new();
    let mut changed = false;
    let mut start = 0;

    while start <= query.len() {
        let mut end = start;
        while end < bytes.len() && bytes[end] != b'&' && bytes[end] != b';' {
            end += 1;
        }
        let pair = &query[start..end];
        if let Some(eq_idx) = pair.find('=') {
            let key = &pair[..eq_idx];
            let val = &pair[eq_idx + 1..];
            if is_sensitive_key(key) {
                if !changed {
                    out.reserve(query.len() + 16);
                    out.push_str(&query[..start]);
                    changed = true;
                }
                out.push_str(key);
                out.push('=');
                out.push_str(REDACTED_PLACEHOLDER);
            } else if val.contains("://") {
                let scrubbed_val = redact_uri(val);
                if scrubbed_val != val {
                    if !changed {
                        out.reserve(query.len() + 16);
                        out.push_str(&query[..start]);
                        changed = true;
                    }
                    out.push_str(key);
                    out.push('=');
                    out.push_str(&scrubbed_val);
                } else if changed {
                    out.push_str(pair);
                }
            } else if changed {
                out.push_str(pair);
            }
        } else if pair.contains("://") {
            let scrubbed_pair = redact_uri(pair);
            if scrubbed_pair != pair {
                if !changed {
                    out.reserve(query.len() + 16);
                    out.push_str(&query[..start]);
                    changed = true;
                }
                out.push_str(&scrubbed_pair);
            } else if changed {
                out.push_str(pair);
            }
        } else if changed {
            out.push_str(pair);
        }

        if end >= bytes.len() {
            break;
        }
        if changed {
            out.push(bytes[end] as char);
        }
        start = end + 1;
    }

    changed.then_some(out)
}

struct FieldCollector {
    message: Option<String>,
    fields: Vec<(&'static str, String)>,
}

impl FieldCollector {
    fn new() -> Self {
        Self {
            message: None,
            fields: Vec::new(),
        }
    }

    fn record_value(&mut self, field: &Field, raw: &str) {
        let name = field.name();
        let scrubbed = if is_sensitive_key(name) {
            REDACTED_PLACEHOLDER.to_string()
        } else {
            redact_uri_cow(raw).into_owned()
        };
        if name == "message" {
            self.message = Some(scrubbed);
        } else {
            self.fields.push((name, scrubbed));
        }
    }
}

impl Visit for FieldCollector {
    fn record_str(&mut self, field: &Field, value: &str) {
        self.record_value(field, value);
    }

    fn record_error(&mut self, field: &Field, value: &(dyn std::error::Error + 'static)) {
        let mut chain = value.to_string();
        let mut src = value.source();
        while let Some(cause) = src {
            let _ = write!(chain, ": {cause}");
            src = cause.source();
        }
        self.record_value(field, &chain);
    }

    fn record_debug(&mut self, field: &Field, value: &dyn fmt::Debug) {
        let formatted = format!("{value:?}");
        self.record_value(field, &formatted);
    }
}

#[derive(Default)]
struct RedactingFields;

impl<'writer> FormatFields<'writer> for RedactingFields {
    fn format_fields<R: RecordFields>(
        &self,
        mut writer: Writer<'writer>,
        fields: R,
    ) -> fmt::Result {
        let mut collector = FieldCollector::new();
        fields.record(&mut collector);
        let mut first = true;
        for (k, v) in &collector.fields {
            if !first {
                writer.write_char(' ')?;
            }
            first = false;
            write_pretty_kv(&mut writer, k, v)?;
        }
        Ok(())
    }
}

fn write_pretty_kv(w: &mut Writer<'_>, key: &str, val: &str) -> fmt::Result {
    let needs_quote = val.is_empty()
        || val
            .chars()
            .any(|c| c.is_whitespace() || c.is_control() || c == '"');
    if needs_quote {
        write!(w, "{key}={val:?}")
    } else {
        write!(w, "{key}={val}")
    }
}

struct RedactingEventFormatter {
    json: bool,
    ansi: bool,
    add_source: bool,
    component: String,
}

impl RedactingEventFormatter {
    fn format_json(
        &self,
        writer: &mut Writer<'_>,
        ts: &str,
        meta: &tracing::Metadata<'_>,
        spans: &[String],
        collector: &FieldCollector,
    ) -> fmt::Result {
        writer.write_str("{\"time\":\"")?;
        write_json_escaped(writer, ts)?;
        writer.write_str("\",\"level\":\"")?;
        writer.write_str(meta.level().as_str())?;
        writer.write_str("\",\"target\":\"")?;
        write_json_escaped(writer, meta.target())?;
        writer.write_char('"')?;

        if !self.component.is_empty() {
            writer.write_str(",\"component\":\"")?;
            write_json_escaped(writer, &self.component)?;
            writer.write_char('"')?;
        }
        if self.add_source {
            if let Some(file) = meta.file() {
                writer.write_str(",\"file\":\"")?;
                write_json_escaped(writer, file)?;
                writer.write_char('"')?;
            }
            if let Some(line) = meta.line() {
                write!(writer, ",\"line\":{line}")?;
            }
        }
        if !spans.is_empty() {
            writer.write_str(",\"spans\":[")?;
            for (i, sp) in spans.iter().enumerate() {
                if i > 0 {
                    writer.write_char(',')?;
                }
                writer.write_char('"')?;
                write_json_escaped(writer, sp)?;
                writer.write_char('"')?;
            }
            writer.write_char(']')?;
        }
        if let Some(msg) = &collector.message {
            writer.write_str(",\"msg\":\"")?;
            write_json_escaped(writer, msg)?;
            writer.write_char('"')?;
        }
        for (k, v) in &collector.fields {
            writer.write_str(",\"")?;
            if RESERVED_JSON_KEYS.contains(k) {
                writer.write_str("field_")?;
            }
            write_json_escaped(writer, k)?;
            writer.write_str("\":\"")?;
            write_json_escaped(writer, v)?;
            writer.write_char('"')?;
        }
        writeln!(writer, "}}")
    }

    fn format_pretty(
        &self,
        writer: &mut Writer<'_>,
        ts: &str,
        meta: &tracing::Metadata<'_>,
        spans: &[String],
        collector: &FieldCollector,
    ) -> fmt::Result {
        if self.ansi {
            write!(writer, "\x1b[2m{ts}\x1b[0m {}", color_level(*meta.level()))?;
        } else {
            write!(writer, "{ts} {:<5}", meta.level().as_str())?;
        }
        if !self.component.is_empty() {
            write!(writer, " [{}]", self.component)?;
        }
        if self.add_source {
            if let (Some(file), Some(line)) = (meta.file(), meta.line()) {
                write!(writer, " {file}:{line}")?;
            }
        }
        if !spans.is_empty() {
            writer.write_char(' ')?;
            for (i, sp) in spans.iter().enumerate() {
                if i > 0 {
                    writer.write_char(':')?;
                }
                writer.write_str(sp)?;
            }
        }
        if let Some(msg) = &collector.message {
            if !msg.is_empty() {
                write!(writer, " {msg}")?;
            }
        }
        for (k, v) in &collector.fields {
            writer.write_char(' ')?;
            write_pretty_kv(writer, k, v)?;
        }
        writeln!(writer)
    }
}

impl<S, N> FormatEvent<S, N> for RedactingEventFormatter
where
    S: Subscriber + for<'a> LookupSpan<'a>,
    N: for<'a> FormatFields<'a> + 'static,
{
    fn format_event(
        &self,
        ctx: &FmtContext<'_, S, N>,
        mut writer: Writer<'_>,
        event: &Event<'_>,
    ) -> fmt::Result {
        let meta = event.metadata();
        let mut collector = FieldCollector::new();
        event.record(&mut collector);
        let ts = utc_timestamp_rfc3339();

        let mut spans = Vec::new();
        if let Some(scope) = ctx.event_scope() {
            for span in scope.from_root() {
                let ext = span.extensions();
                let rendered_fields = ext
                    .get::<FormattedFields<N>>()
                    .map_or("", |f| f.fields.as_str());
                if rendered_fields.is_empty() {
                    spans.push(span.name().to_string());
                } else {
                    spans.push(format!("{}{{{rendered_fields}}}", span.name()));
                }
            }
        }

        if self.json {
            self.format_json(&mut writer, &ts, meta, &spans, &collector)
        } else {
            self.format_pretty(&mut writer, &ts, meta, &spans, &collector)
        }
    }
}

const fn color_level(level: Level) -> &'static str {
    match level {
        Level::ERROR => "\x1b[91mERROR\x1b[0m",
        Level::WARN => "\x1b[93mWARN \x1b[0m",
        Level::INFO => "\x1b[92mINFO \x1b[0m",
        Level::DEBUG => "\x1b[94mDEBUG\x1b[0m",
        Level::TRACE => "\x1b[95mTRACE\x1b[0m",
    }
}

fn write_json_escaped(w: &mut Writer<'_>, input: &str) -> fmt::Result {
    for ch in input.chars() {
        match ch {
            '"' => w.write_str("\\\"")?,
            '\\' => w.write_str("\\\\")?,
            '\n' => w.write_str("\\n")?,
            '\r' => w.write_str("\\r")?,
            '\t' => w.write_str("\\t")?,
            c if (c as u32) < 0x20 => write!(w, "\\u{:04x}", c as u32)?,
            c => w.write_char(c)?,
        }
    }
    Ok(())
}

fn utc_timestamp_rfc3339() -> String {
    let dur = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    let total_secs = dur.as_secs();
    let millis = dur.subsec_millis();
    let days = total_secs / 86_400;
    let secs_of_day = total_secs % 86_400;
    let hour = secs_of_day / 3_600;
    let minute = (secs_of_day % 3_600) / 60;
    let second = secs_of_day % 60;
    let (year, month, day) = civil_from_days(days);
    format!("{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}.{millis:03}Z")
}

// Howard Hinnant's civil-from-days algorithm in unsigned arithmetic for timestamps >= 1970-01-01.
const fn civil_from_days(days_since_epoch: u64) -> (u64, u64, u64) {
    let z = days_since_epoch + 719_468;
    let era = z / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    (year, m, d)
}

fn build_layer<W>(
    writer: W,
    formatter: RedactingEventFormatter,
) -> Box<dyn Layer<Registry> + Send + Sync>
where
    W: for<'a> MakeWriter<'a> + Send + Sync + 'static,
{
    tracing_subscriber::fmt::layer()
        .fmt_fields(RedactingFields)
        .event_format(formatter)
        .with_writer(writer)
        .boxed()
}

pub fn init(cfg: &Config) -> Result<LogGuard, InitError> {
    let env_filter =
        EnvFilter::try_new(&cfg.filter).map_err(|e| InitError::InvalidFilter(e.to_string()))?;

    let is_tty = io::stderr().is_terminal();
    let effective = resolve_format(cfg.format, is_tty);
    let mut guards = Vec::new();
    let mut layers: Vec<Box<dyn Layer<Registry> + Send + Sync>> = Vec::new();

    match effective {
        LogFormat::Json => {
            let (writer, guard) = tracing_appender::non_blocking(io::stderr());
            guards.push(guard);
            layers.push(build_layer(
                writer,
                RedactingEventFormatter {
                    json: true,
                    ansi: false,
                    add_source: cfg.add_source,
                    component: cfg.component.clone(),
                },
            ));
        }
        LogFormat::Pretty | LogFormat::Auto => {
            layers.push(build_layer(
                io::stderr,
                RedactingEventFormatter {
                    json: false,
                    ansi: !cfg.no_color,
                    add_source: cfg.add_source,
                    component: cfg.component.clone(),
                },
            ));
        }
    }

    if let Some(rot) = &cfg.file_rotation {
        let appender = RollingFileAppender::builder()
            .rotation(Rotation::DAILY)
            .filename_prefix(&rot.file_prefix)
            .build(&rot.directory)
            .map_err(|e| InitError::FileAppender(e.to_string()))?;
        let (writer, guard) = tracing_appender::non_blocking(appender);
        guards.push(guard);
        layers.push(build_layer(
            writer,
            RedactingEventFormatter {
                json: true,
                ansi: false,
                add_source: cfg.add_source,
                component: cfg.component.clone(),
            },
        ));
    }

    // Attach concrete Registry layers before EnvFilter so Registry type bounds stay aligned.
    tracing_subscriber::registry()
        .with(layers)
        .with(env_filter)
        .try_init()
        .map_err(|_| InitError::AlreadyInitialized)?;

    Ok(LogGuard { _guards: guards })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Arc, Mutex};

    #[derive(Clone, Default)]
    struct SharedBuf(Arc<Mutex<Vec<u8>>>);

    struct SharedBufWriter(Arc<Mutex<Vec<u8>>>);

    impl io::Write for SharedBufWriter {
        fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
            let mut guard = self
                .0
                .lock()
                .map_err(|_| io::Error::other("poisoned test buffer"))?;
            guard.extend_from_slice(buf);
            Ok(buf.len())
        }

        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    impl<'a> MakeWriter<'a> for SharedBuf {
        type Writer = SharedBufWriter;

        fn make_writer(&'a self) -> Self::Writer {
            SharedBufWriter(Arc::clone(&self.0))
        }
    }

    #[test]
    fn resolve_format_respects_tty_and_explicit_overrides() {
        assert_eq!(resolve_format(LogFormat::Auto, false), LogFormat::Json);
        assert_eq!(resolve_format(LogFormat::Auto, true), LogFormat::Pretty);
        assert_eq!(resolve_format(LogFormat::Json, true), LogFormat::Json);
        assert_eq!(resolve_format(LogFormat::Pretty, false), LogFormat::Pretty);
    }

    #[test]
    fn sensitive_keys_cover_camel_case_and_compound_tokens() {
        for k in [
            "psk",
            "subToken",
            "accessToken",
            "nodePassword",
            "x_api_key",
            "tls_private_key",
            "clientSecret",
            "via",
        ] {
            assert!(is_sensitive_key(k), "expected sensitive key: {k}");
        }
        for k in ["node_id", "component", "outbound", ""] {
            assert!(!is_sensitive_key(k), "expected non-sensitive key: {k}");
        }
    }

    #[test]
    fn secret_never_leaks_via_display_or_debug() {
        let s = Secret::new("top-secret-psk-123");
        assert_eq!(format!("{s}"), REDACTED_PLACEHOLDER);
        assert_eq!(format!("{s:?}"), REDACTED_PLACEHOLDER);
        assert_eq!(s.expose(), &"top-secret-psk-123");
    }

    #[test]
    fn redact_uri_handles_embedded_nested_and_prefixed_uris() {
        let raw = "1.https://u:p@ss@198.51.100.10:15300?next=tsubasa://inner-psk@198.51.100.20:443?via=inner-via ...tsubasa://psk2@198.51.100.30:443#Tokyo";
        let redacted = redact_uri(raw);
        for leaked in ["u:p@ss", "inner-psk", "inner-via", "psk2"] {
            assert!(!redacted.contains(leaked), "leaked {leaked} in {redacted}");
        }
        assert!(redacted.contains("1.https://[REDACTED]@198.51.100.10:15300"));
        assert!(redacted.contains("next=tsubasa://[REDACTED]@198.51.100.20:443?via=[REDACTED]"));
        assert!(redacted.contains("...tsubasa://[REDACTED]@198.51.100.30:443#Tokyo"));
        assert_eq!(
            redact_uri("see https://example.com ops@example.com"),
            "see https://example.com ops@example.com"
        );
    }

    #[test]
    fn json_layer_redacts_spans_fields_and_deduplicates_reserved_keys() {
        let buf = SharedBuf::default();
        let layer = build_layer(
            buf.clone(),
            RedactingEventFormatter {
                json: true,
                ansi: false,
                add_source: true,
                component: "tsubasax-helper".to_string(),
            },
        );
        let filter = EnvFilter::new("info");
        let subscriber = tracing_subscriber::registry().with(layer).with(filter);

        tracing::subscriber::with_default(subscriber, || {
            let span = tracing::info_span!("tunnel", node_id = "jp-01", psk = "span-secret");
            let _enter = span.enter();
            tracing::info!(
                psk = "raw-psk-999",
                sub_token = "raw-tok-888",
                component = "user-override",
                "connect tsubasa://inline-psk@198.51.100.10:15300 failed"
            );
        });

        let guard = buf.0.lock().ok();
        let text = guard
            .as_deref()
            .map_or_else(String::new, |b| String::from_utf8_lossy(b).into_owned());
        for leaked in ["span-secret", "raw-psk-999", "raw-tok-888", "inline-psk"] {
            assert!(!text.contains(leaked), "leaked {leaked} in {text}");
        }
        assert!(text.contains("\"component\":\"tsubasax-helper\""));
        assert!(text.contains("\"field_component\":\"user-override\""));
        assert!(text.contains("\"spans\":[\"tunnel{node_id=jp-01 psk=[REDACTED]}\"]"));
        assert!(text.contains("\"psk\":\"[REDACTED]\""));
        assert!(text.contains("[REDACTED]@198.51.100.10:15300"));
    }

    #[test]
    fn pretty_layer_handles_empty_message_and_multiline_values() {
        let buf = SharedBuf::default();
        let layer = build_layer(
            buf.clone(),
            RedactingEventFormatter {
                json: false,
                ansi: false,
                add_source: false,
                component: "tsubasax-helper".to_string(),
            },
        );
        let subscriber = tracing_subscriber::registry()
            .with(layer)
            .with(EnvFilter::new("info"));

        tracing::subscriber::with_default(subscriber, || {
            tracing::info!(detail = "line1\nline2");
        });

        let guard = buf.0.lock().ok();
        let text = guard
            .as_deref()
            .map_or_else(String::new, |b| String::from_utf8_lossy(b).into_owned());
        assert!(!text.contains("  detail="));
        assert!(text.contains("detail=\"line1\\nline2\""));
    }

    #[test]
    fn civil_from_days_matches_known_dates() {
        assert_eq!(civil_from_days(0), (1970, 1, 1));
        assert_eq!(civil_from_days(19_782), (2024, 2, 29));
        assert_eq!(civil_from_days(20_808), (2026, 12, 21));
    }

    #[test]
    fn invalid_format_and_filter_return_errors() {
        assert!(LogFormat::from_str("xml").is_err());
        let bad_cfg = Config {
            filter: "tsubasax_helper=[invalid".to_string(),
            ..Config::default()
        };
        assert!(matches!(init(&bad_cfg), Err(InitError::InvalidFilter(_))));
    }

    #[test]
    fn rolling_file_layer_writes_redacted_json_and_rejects_file_as_dir() {
        let Ok(tmp_dir) = tempfile::tempdir() else {
            panic!("failed to allocate temp dir");
        };
        let Ok(appender) = RollingFileAppender::builder()
            .rotation(Rotation::DAILY)
            .filename_prefix("tsubasax-test")
            .build(tmp_dir.path())
        else {
            panic!("expected rolling appender to build in temp dir");
        };

        let (writer, guard) = tracing_appender::non_blocking(appender);
        let layer = build_layer(
            writer,
            RedactingEventFormatter {
                json: true,
                ansi: false,
                add_source: false,
                component: "tsubasax-helper".to_string(),
            },
        );
        let subscriber = tracing_subscriber::registry()
            .with(layer)
            .with(EnvFilter::new("info"));

        tracing::subscriber::with_default(subscriber, || {
            tracing::info!(
                psk = "disk-secret-psk",
                "dial tsubasa://disk-uri-psk@198.51.100.10:15300"
            );
        });
        drop(guard);

        let Ok(entries) = std::fs::read_dir(tmp_dir.path()) else {
            panic!("failed to read temp dir");
        };
        let mut combined = String::new();
        for entry in entries.flatten() {
            if let Ok(content) = std::fs::read_to_string(entry.path()) {
                combined.push_str(&content);
            }
        }
        assert!(!combined.contains("disk-secret-psk"));
        assert!(!combined.contains("disk-uri-psk"));
        assert!(combined.contains("\"psk\":\"[REDACTED]\""));
        assert!(combined.contains("[REDACTED]@198.51.100.10:15300"));

        let blocker = tmp_dir.path().join("not-a-directory");
        assert!(std::fs::write(&blocker, b"x").is_ok());
        let bad_file_cfg = Config {
            filter: "info".to_string(),
            file_rotation: Some(FileRotationConfig {
                directory: blocker,
                file_prefix: "tsubasax-test".to_string(),
            }),
            ..Config::default()
        };
        assert!(matches!(
            init(&bad_file_cfg),
            Err(InitError::FileAppender(_))
        ));
    }

    #[test]
    fn redact_uri_scrubs_mesh_credentials_case_insensitively_and_idempotently() {
        let input = r#"failed with tsubasa-owner:AbCdEf123456_- and "TSUBASA-JOIN:XyZ987654321" plus tsubasa-share:ShArE000111; net=tsubasa-net:PublicNetKey123"#;
        let redacted = redact_uri(input);
        assert!(!redacted.contains("AbCdEf123456_-"));
        assert!(!redacted.contains("XyZ987654321"));
        assert!(!redacted.contains("ShArE000111"));
        assert!(redacted.contains("tsubasa-owner:[REDACTED]"));
        assert!(redacted.contains("TSUBASA-JOIN:[REDACTED]"));
        assert!(redacted.contains("tsubasa-share:[REDACTED]"));
        assert!(redacted.contains("net=tsubasa-net:PublicNetKey123"));
        assert_eq!(redact_uri(&redacted), redacted);
    }

    #[test]
    fn redact_uri_scrubs_txlan_device_keys_case_insensitively_and_idempotently() {
        let input = r#"lan key txlan_0123456789abcdef0123456789abcdef and "TXLAN_DeadBeef99887766554433221100" plus http://tv:txlan_uri_secret@192.168.1.5:7890"#;
        let redacted = redact_uri(input);
        assert!(!redacted.contains("0123456789abcdef0123456789abcdef"));
        assert!(!redacted.contains("DeadBeef99887766554433221100"));
        assert!(!redacted.contains("txlan_uri_secret"));
        assert!(redacted.contains("txlan_[REDACTED]"));
        assert!(redacted.contains("TXLAN_[REDACTED]"));
        assert!(redacted.contains("http://[REDACTED]@192.168.1.5:7890"));
        assert_eq!(redact_uri(&redacted), redacted);
        assert!(is_sensitive_key("lan_key"));
        assert!(is_sensitive_key("socksKey"));
        assert!(!is_sensitive_key("outbound"));

        // Zero-allocation fast path when input has no credentials and UTF-8 safety with non-ASCII prefixes.
        let clean = "normal log line with utf8 中文 and İstanbul";
        assert!(matches!(redact_uri_cow(clean), Cow::Borrowed(_)));
        let non_ascii_secret = "İstanbul txlan_SecretValue999";
        let scrubbed = redact_uri(non_ascii_secret);
        assert_eq!(scrubbed, "İstanbul txlan_[REDACTED]");

        let embedded = "https://example.com/txlan_PathSecret123/info?line=tsubasa-join:QuerySecret456&x=1#txlan_FragSecret789";
        let scrubbed_embedded = redact_uri(embedded);
        assert_eq!(
            scrubbed_embedded,
            "https://example.com/txlan_[REDACTED]/info?line=tsubasa-join:[REDACTED]&x=1#txlan_[REDACTED]"
        );
        assert_eq!(redact_uri(&scrubbed_embedded), scrubbed_embedded);
    }
}
