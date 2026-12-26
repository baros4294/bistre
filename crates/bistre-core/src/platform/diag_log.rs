//! Bounded, secret-redacted in-memory diagnostic log for fast bug reporting.
//!
//! Kept strictly in memory (never written to disk, never sent anywhere). Every entry is scrubbed
//! of API keys, bearer tokens, URL query strings, and control characters before storage.

use std::collections::VecDeque;
use std::io::Write;
use std::panic::PanicHookInfo;
use std::sync::atomic::{AtomicI64, AtomicU32, AtomicU64, Ordering};
use std::sync::{LazyLock, Mutex};

use bistre_protocol::lock_or_recover;
use regex_lite::Regex;

/// Maximum entries retained in memory before oldest entries are evicted.
pub(crate) const MAX_DIAG_LOG_ENTRIES: usize = 256;
/// Maximum UTF-8 bytes kept per single log entry message.
pub(crate) const MAX_DIAG_ENTRY_BYTES: usize = 1024;
/// Layer 4 runtime watchdog thresholds (cold start, SQLite query latency, sustained RSS growth).
pub(crate) const SLOW_COLD_START_MS: u128 = 250;
pub(crate) const SLOW_SQLITE_QUERY_MS: u128 = 10;
pub(crate) const RSS_GROWTH_WARN_BYTES: u64 = 64 * 1024 * 1024;
const WATCHDOG_MIN_INTERVAL_MS: i64 = 5_000;
const RSS_SUSTAINED_SAMPLES: u32 = 3;

static LAST_SLOW_QUERY_WARN_MS: AtomicI64 = AtomicI64::new(0);
static LAST_RSS_WARN_MS: AtomicI64 = AtomicI64::new(0);
static RSS_BASELINE_BYTES: AtomicU64 = AtomicU64::new(0);
static RSS_GROWTH_STREAK: AtomicU32 = AtomicU32::new(0);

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
    replacement: &'static str,
}

static REDACTION_RULES: LazyLock<Vec<RedactionRule>> = LazyLock::new(|| {
    let specs: [(&str, &'static str); 18] = [
        (
            r"sk-(?:proj-|ant-|or-v1-)?[A-Za-z0-9_\-]{12,}",
            "[REDACTED]",
        ),
        (r"AIzaSy[0-9A-Za-z_\-]{20,}", "[REDACTED]"),
        (r"xai-[A-Za-z0-9_\-]{16,}", "[REDACTED]"),
        (r"gsk_[A-Za-z0-9_\-]{16,}", "[REDACTED]"),
        (r"ghp_[A-Za-z0-9]{20,}", "[REDACTED]"),
        (r"github_pat_[A-Za-z0-9_]{20,}", "[REDACTED]"),
        (r"glpat-[A-Za-z0-9_\-]{16,}", "[REDACTED]"),
        (r"\bAKIA[0-9A-Z]{16}\b", "[REDACTED]"),
        (
            r"\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\b",
            "[REDACTED]",
        ),
        (r"ai-provider:v1:[A-Za-z0-9+/=_-]+", "[REDACTED]"),
        (r"(?i)(bearer\s+)[A-Za-z0-9._\-+/=]{8,}", "${1}[REDACTED]"),
        (r"(?i)(basic\s+)[A-Za-z0-9+/=]{12,}", "${1}[REDACTED]"),
        (r"(?i)(https?://)[^/\s:@]+:[^/\s@]+@", "${1}[REDACTED]@"),
        (r#"(?i)([?&]key=)[^\s&;,"'\}]+"#, "${1}[REDACTED]"),
        (
            r#"(?i)(["']?\b(?:api[_-]?key|x-api-key|x-goog-api-key|authorization|access[_-]?token|refresh[_-]?token|id[_-]?token|client[_-]?secret|token|secret|password|passphrase)\b["']?\s*[:=]\s*["']?)[^\s&;,"'\}]+"#,
            "${1}[REDACTED]",
        ),
        (r#"[A-Za-z]:[\\/]Users[\\/][^\\/\r\n"']+([\\/])"#, "~${1}"),
        (
            r#"(?:[A-Za-z]:[\\/]Users[\\/][^\\/\s"']+|/(?:Users|home)/[^/\s"']+)"#,
            "~",
        ),
        (
            r"\b[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}\b",
            "[REDACTED_EMAIL]",
        ),
    ];
    let mut compiled = Vec::with_capacity(specs.len());
    for (pattern, replacement) in specs {
        if let Some(regex) = crate::compile_static_regex!(pattern, "diag_log") {
            compiled.push(RedactionRule { regex, replacement });
        }
    }
    compiled
});

/// Applies all secret-redaction patterns while preserving newlines and whitespace layout
/// (suitable for wire frames, diffs, and multi-line tool outputs).
#[must_use]
pub(crate) fn redact_secrets_preserving_layout(raw: &str) -> String {
    let mut out = raw.to_owned();
    for rule in REDACTION_RULES.iter() {
        out = rule.regex.replace_all(&out, rule.replacement).into_owned();
    }
    out
}

/// Strips credentials, bearer tokens, `ai-provider:v1:` share codes, home paths, and control
/// characters from a log snippet (aligned with `crash_recorder.dart` [`D4-04`]).
pub fn redact_secrets(raw: &str) -> String {
    redact_secrets_preserving_layout(raw)
        .chars()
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
    match crate::url_parse::Url::parse(raw.trim()) {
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

pub(crate) fn clear() {
    LOG.clear();
}

/// Formats a panic payload and source location through [`redact_secrets`].
#[must_use]
pub fn format_redacted_panic_text(location: Option<(&str, u32)>, payload: &str) -> String {
    let loc = match location {
        Some((file, line)) => format!("{}@{line}", redact_secrets(file)),
        None => "unknown".to_owned(),
    };
    format!("panic at {loc}: {}", redact_secrets(payload))
}

fn format_redacted_panic(info: &PanicHookInfo<'_>) -> String {
    let payload = info
        .payload()
        .downcast_ref::<&str>()
        .copied()
        .or_else(|| info.payload().downcast_ref::<String>().map(String::as_str))
        .unwrap_or("non-string panic payload");
    let loc = info.location().map(|l| (l.file(), l.line()));
    format_redacted_panic_text(loc, payload)
}

/// Installs a process-wide panic hook that scrubs credentials, emails, and home paths before
/// recording to the in-memory diagnostic ring and stderr.
pub fn install_redacted_panic_hook() {
    std::panic::set_hook(Box::new(|info| {
        let scrubbed = format_redacted_panic(info);
        record("error", "panic", &scrubbed);
        let line = format!("bistre-panic: {scrubbed}\n");
        if std::io::stderr().lock().write_all(line.as_bytes()).is_err() {
            tracing::error!("stderr unavailable while writing redacted panic");
        }
    }));
}

fn emit_watchdog(last_ms: Option<&AtomicI64>, msg: &str) -> bool {
    if let Some(gate) = last_ms {
        let now_ms = crate::engine_runs::utc_now_unix_ms();
        let prev = gate.load(Ordering::Acquire);
        if now_ms.saturating_sub(prev) < WATCHDOG_MIN_INTERVAL_MS
            || gate
                .compare_exchange(prev, now_ms, Ordering::AcqRel, Ordering::Acquire)
                .is_err()
        {
            return false;
        }
    }
    tracing::warn!("{msg}");
    record("warn", "watchdog", msg);
    true
}

/// Layer 4 watchdog: logs a typed warning when cold start exceeds [`SLOW_COLD_START_MS`].
pub fn record_slow_cold_start(stage: &str, elapsed_ms: u128) {
    if elapsed_ms > SLOW_COLD_START_MS {
        emit_watchdog(
            None,
            &format!("watchdog.slow_cold_start stage={stage} elapsed_ms={elapsed_ms}"),
        );
    }
}

/// Layer 4 watchdog: rate-limited warning when a hot SQLite query exceeds [`SLOW_SQLITE_QUERY_MS`].
pub fn record_slow_query(query_name: &str, elapsed_ms: u128) {
    if elapsed_ms > SLOW_SQLITE_QUERY_MS {
        emit_watchdog(
            Some(&LAST_SLOW_QUERY_WARN_MS),
            &format!("watchdog.slow_query op={query_name} elapsed_ms={elapsed_ms}"),
        );
    }
}

/// Layer 4 watchdog: tracks RSS baseline and warns on sustained growth (`>= 64 MiB` across 3 samples).
pub fn record_rss_sample(rss_bytes: u64) -> bool {
    let Err(baseline) =
        RSS_BASELINE_BYTES.compare_exchange(0, rss_bytes, Ordering::AcqRel, Ordering::Acquire)
    else {
        return false;
    };
    if rss_bytes.saturating_sub(baseline) < RSS_GROWTH_WARN_BYTES {
        RSS_GROWTH_STREAK.store(0, Ordering::Release);
        return false;
    }
    if RSS_GROWTH_STREAK.fetch_add(1, Ordering::AcqRel) + 1 < RSS_SUSTAINED_SAMPLES {
        return false;
    }
    let delta_mib = rss_bytes.saturating_sub(baseline) / (1024 * 1024);
    emit_watchdog(
        Some(&LAST_RSS_WARN_MS),
        &format!("watchdog.rss_growth delta_mib={delta_mib} rss_bytes={rss_bytes}"),
    )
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

    #[test]
    fn panic_redaction_scrubs_emails_keys_and_home_paths() {
        let msg = format_redacted_panic_text(
            Some((r"C:\Users\alice\repo\src\main.rs", 42)),
            "failed for alice.smith@example.com with Bearer secret_token_98765 and sk-test-abcdefghijklmnop",
        );
        assert!(!msg.contains("alice.smith@example.com"), "{msg}");
        assert!(!msg.contains("secret_token_98765"), "{msg}");
        assert!(!msg.contains("sk-test-"), "{msg}");
        assert!(!msg.contains(r"C:\Users\alice"), "{msg}");
        assert!(msg.contains("[REDACTED_EMAIL]"), "{msg}");
        assert!(msg.contains('~'), "{msg}");
    }

    #[test]
    fn redact_secrets_covers_oauth_params_and_extended_windows_paths() {
        let raw = r"oauth access_token=tok_abc123&client_secret=sec_xyz789 path1=D:\Users\Jane Doe\docs\a.txt path2=E:/Users/Jane Doe/repo/b.rs";
        let out = redact_secrets(raw);
        assert!(!out.contains("tok_abc123"), "{out}");
        assert!(!out.contains("sec_xyz789"), "{out}");
        assert!(!out.contains("Jane Doe"), "{out}");
        assert!(out.contains(r"~\docs\a.txt"), "{out}");
        assert!(out.contains("~/repo/b.rs"), "{out}");
    }

    #[test]
    fn watchdog_records_slow_cold_start_slow_query_and_sustained_rss() {
        clear();
        LAST_SLOW_QUERY_WARN_MS.store(0, Ordering::Release);
        LAST_RSS_WARN_MS.store(0, Ordering::Release);
        RSS_BASELINE_BYTES.store(0, Ordering::Release);
        RSS_GROWTH_STREAK.store(0, Ordering::Release);

        record_slow_cold_start("boot", SLOW_COLD_START_MS + 50);
        record_slow_query("boot_snapshot", SLOW_SQLITE_QUERY_MS + 5);
        assert!(!record_rss_sample(64 * 1024 * 1024));
        assert!(!record_rss_sample(140 * 1024 * 1024));
        assert!(!record_rss_sample(140 * 1024 * 1024));
        assert!(record_rss_sample(140 * 1024 * 1024));

        let snap = snapshot_text();
        assert!(snap.contains("watchdog.slow_cold_start"), "{snap}");
        assert!(snap.contains("watchdog.slow_query"), "{snap}");
        assert!(snap.contains("watchdog.rss_growth"), "{snap}");
    }
}
