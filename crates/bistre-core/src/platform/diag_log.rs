//! Bounded, secret-redacted in-memory diagnostic log for fast bug reporting.
//!
//! Kept strictly in memory (never written to disk, never sent anywhere). Every entry is scrubbed
//! of API keys, bearer tokens, URL query strings, and control characters before storage.

use std::collections::VecDeque;
use std::sync::{LazyLock, Mutex};

use bistre_protocol::lock_or_recover;
use regex::Regex;

/// Maximum entries retained in memory before oldest entries are evicted.
pub(crate) const MAX_DIAG_LOG_ENTRIES: usize = 256;
/// Maximum UTF-8 bytes kept per single log entry message.
pub(crate) const MAX_DIAG_ENTRY_BYTES: usize = 1024;

#[derive(Debug, Clone, PartialEq, Eq)]
struct DiagLogEntry {
    ts_ms: i64,
    level: &'static str,
    category: &'static str,
    message: String,
}

#[derive(Debug, Default)]
struct DiagLog(Mutex<VecDeque<DiagLogEntry>>);

static LOG: LazyLock<DiagLog> = LazyLock::new(DiagLog::default);

struct RedactionRule {
    regex: Regex,
    keep_group_1: bool,
}

static REDACTION_RULES: LazyLock<Vec<RedactionRule>> = LazyLock::new(|| {
    let specs: [(&str, bool); 7] = [
        (r"sk-(?:proj-|ant-)?[A-Za-z0-9_\-]{12,}", false),
        (r"AIzaSy[0-9A-Za-z_\-]{20,}", false),
        (r"ghp_[A-Za-z0-9]{20,}", false),
        (r"github_pat_[A-Za-z0-9_]{20,}", false),
        (r"(?i)(bearer\s+)[A-Za-z0-9._\-+/=]{8,}", true),
        (r#"(?i)([?&]key=)[^\s&;,"'\}]+"#, true),
        (
            r#"(?i)(["']?\b(?:api[_-]?key|x-api-key|x-goog-api-key|authorization|token|secret|password)\b["']?\s*[:=]\s*["']?)[^\s&;,"'\}]+ "#
                .trim_end(),
            true,
        ),
    ];
    let mut compiled = Vec::with_capacity(specs.len());
    for (pattern, keep_group_1) in specs {
        match Regex::new(pattern) {
            Ok(regex) => compiled.push(RedactionRule {
                regex,
                keep_group_1,
            }),
            Err(err) => tracing::warn!(%err, "diag_log redaction pattern failed to compile"),
        }
    }
    compiled
});

/// Strips credentials, bearer tokens, and control characters from a log snippet.
pub(crate) fn redact_secrets(raw: &str) -> String {
    let mut out = raw.to_owned();
    for rule in REDACTION_RULES.iter() {
        out = if rule.keep_group_1 {
            rule.regex.replace_all(&out, "${1}[REDACTED]").into_owned()
        } else {
            rule.regex.replace_all(&out, "[REDACTED]").into_owned()
        };
    }
    out.chars()
        .map(|c| match c {
            '\n' | '\r' | '\t' => ' ',
            c if c.is_control() => ' ',
            other => other,
        })
        .collect::<String>()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

/// Returns `scheme://host[:port]/path` without query strings or embedded credentials.
pub(crate) fn sanitize_url(raw: &str) -> String {
    match reqwest::Url::parse(raw.trim()) {
        Ok(url) => {
            let host = url.host_str().unwrap_or("unknown");
            match url.port() {
                Some(port) => format!("{}://{host}:{port}{}", url.scheme(), url.path()),
                None => format!("{}://{host}{}", url.scheme(), url.path()),
            }
        }
        Err(_) => "[invalid_url]".to_owned(),
    }
}

fn clip_utf8(mut text: String, max_bytes: usize) -> String {
    if text.len() <= max_bytes {
        return text;
    }
    let end = text.floor_char_boundary(max_bytes);
    text.truncate(end);
    text.push_str("...");
    text
}

fn format_utc_hms_ms(ts_ms: i64) -> String {
    let day_ms = ts_ms.rem_euclid(86_400_000);
    let secs = day_ms / 1000;
    let ms = day_ms % 1000;
    let h = secs / 3600;
    let m = (secs % 3600) / 60;
    let s = secs % 60;
    format!("{h:02}:{m:02}:{s:02}.{ms:03}")
}

impl DiagLog {
    fn push(&self, ts_ms: i64, level: &'static str, category: &'static str, message: &str) {
        let clean = clip_utf8(redact_secrets(message), MAX_DIAG_ENTRY_BYTES);
        if clean.is_empty() {
            return;
        }
        let mut guard = lock_or_recover(&self.0, "diag_log");
        if guard.len() >= MAX_DIAG_LOG_ENTRIES {
            guard.pop_front();
        }
        guard.push_back(DiagLogEntry {
            ts_ms,
            level,
            category,
            message: clean,
        });
    }

    fn format_text(&self) -> String {
        let guard = lock_or_recover(&self.0, "diag_log");
        let mut out = String::new();
        for entry in guard.iter() {
            if !out.is_empty() {
                out.push('\n');
            }
            out.push_str(&format_utc_hms_ms(entry.ts_ms));
            out.push_str(" [core] [");
            out.push_str(entry.level);
            out.push_str("] ");
            out.push_str(entry.category);
            out.push_str(": ");
            out.push_str(&entry.message);
        }
        out
    }

    fn clear(&self) {
        lock_or_recover(&self.0, "diag_log").clear();
    }
}

/// Appends one secret-redacted operational entry to the in-memory ring buffer.
pub(crate) fn record(level: &'static str, category: &'static str, message: &str) {
    LOG.push(
        crate::engine_runs::utc_now_unix_ms(),
        level,
        category,
        message,
    );
}

/// Formats all retained core log entries as plain text (oldest first).
#[must_use]
pub(crate) fn snapshot_text() -> String {
    LOG.format_text()
}

/// Clears the in-memory core log ring buffer.
pub(crate) fn clear() {
    LOG.clear();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn redacts_api_keys_bearer_tokens_and_query_keys() {
        let sample = "Authorization: Bearer secret_token_12345 sk-test-abcdefghijklmnop AIzaSyABCDEFGHIJKLMNOPQRSTUV api_key=my_secret_99 https://x.test/v1?key=query_secret_7 diag: key=diag.internal.error failed_key=none";
        let scrubbed = redact_secrets(sample);
        assert!(!scrubbed.contains("secret_token_12345"), "{scrubbed}");
        assert!(!scrubbed.contains("sk-test-"), "{scrubbed}");
        assert!(!scrubbed.contains("AIzaSy"), "{scrubbed}");
        assert!(!scrubbed.contains("my_secret_99"), "{scrubbed}");
        assert!(!scrubbed.contains("query_secret_7"), "{scrubbed}");
        assert!(scrubbed.contains("[REDACTED]"), "{scrubbed}");
        assert!(
            scrubbed.contains("key=diag.internal.error"),
            "diagnostic keys must remain readable: {scrubbed}"
        );
        assert!(
            scrubbed.contains("failed_key=none"),
            "failed_key must not match key= redaction: {scrubbed}"
        );

        assert_eq!(
            sanitize_url(
                "https://user:pass@api.example.com:8443/v1beta/interactions?key=AIzaSy123"
            ),
            "https://api.example.com:8443/v1beta/interactions"
        );
    }

    #[test]
    fn ring_buffer_bounds_count_and_utf8_bytes() {
        let log = DiagLog::default();
        for i in 0..=MAX_DIAG_LOG_ENTRIES {
            log.push(
                i64::try_from(i).unwrap_or(0),
                "info",
                "test",
                &format!("msg-{i}"),
            );
        }
        let text = log.format_text();
        assert!(!text.contains("msg-0\n"), "oldest entry must be evicted");
        assert!(text.contains(&format!("msg-{MAX_DIAG_LOG_ENTRIES}")));

        log.clear();
        assert_eq!(log.format_text(), "");

        let long_utf8 = "\u{00E9}".repeat(MAX_DIAG_ENTRY_BYTES);
        log.push(1000, "warn", "utf8", &long_utf8);
        let clipped = log.format_text();
        assert!(clipped.ends_with("..."));
        assert!(clipped.len() < MAX_DIAG_ENTRY_BYTES + 64);
    }
}
