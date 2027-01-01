//! The raw request body and response stream of the latest chat requests, kept in memory only
//! (never saved, gone when the core stops) so a reply's More menu can show what was sent and
//! what came back. Keys are never in it: they travel in headers, which are not kept, and a
//! query key is added to the URL only when the request is sent.

use bistre_protocol::ThinDeserialize;
use std::borrow::Cow;
use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{LazyLock, Mutex};

use bistre_protocol::lock_or_recover;
use serde::Serialize;

/// Requests kept; the oldest is dropped first.
pub(crate) const MAX_RAW_EXCHANGES: usize = 16;
/// Bytes kept of each request body and each response, in UTF-8.
pub(crate) const MAX_RAW_BYTES: usize = 256 * 1024;
/// Extra UTF-8 scan margin past [`MAX_RAW_BYTES`] so share codes spanning the cut boundary
/// are still completely scrubbed before final clipping.
const SHARE_CODE_SCRUB_MARGIN: usize = 4 * 1024;

/// One request as it was built and the bytes its response streamed.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ThinDeserialize)]
pub struct RawExchange {
    /// The reply's `request_id` metadata (`<run>:llm:<step>`).
    pub request_id: String,
    pub url: String,
    /// The JSON body, pretty-printed, before any automatic repair of a refused request.
    pub request_body: String,
    pub response: String,
    /// Either side passed [`MAX_RAW_BYTES`] and was cut there.
    pub truncated: bool,
}

/// The kept records, oldest first.
#[derive(Debug, Default)]
struct RawLog(Mutex<VecDeque<RawExchange>>);

static LOG: LazyLock<RawLog> = LazyLock::new(RawLog::default);

static CAPTURE_ENABLED: LazyLock<AtomicBool> = LazyLock::new(|| {
    let enabled = std::env::var("BISTRE_CAPTURE_RAW_EXCHANGE")
        .is_ok_and(|v| v == "1" || v.eq_ignore_ascii_case("true"));
    AtomicBool::new(enabled)
});

/// Returns whether opt-in in-memory raw exchange capture is enabled (default `false`).
#[must_use]
pub fn is_capture_enabled() -> bool {
    CAPTURE_ENABLED.load(Ordering::Relaxed)
}

/// Enables or disables in-memory raw exchange capture. Disabling clears retained entries.
pub fn set_capture_enabled(enabled: bool) {
    CAPTURE_ENABLED.store(enabled, Ordering::Relaxed);
    if !enabled {
        LOG.clear();
    }
}

/// Returns `true` only when opt-in capture is enabled and `private_requests` is `false`.
#[must_use]
pub(crate) fn capture_allowed(private_requests: bool) -> bool {
    !private_requests && is_capture_enabled()
}

fn scrub_share_codes(text: &str) -> String {
    bistre_platform::redact_scan::scrub_share_codes(text)
}

/// Cuts `text` to at most `max` bytes on a character boundary; `true` when it was cut.
fn clip(text: &mut String, max: usize) -> bool {
    if text.len() <= max {
        return false;
    }
    let end = text.floor_char_boundary(max);
    text.truncate(end);
    true
}

fn scrub_url_for_log(raw: &str) -> String {
    let Ok(mut parsed) = bistre_protocol::url_parse::Url::parse(raw) else {
        return raw.to_owned();
    };
    if (!parsed.username().is_empty() || parsed.password().is_some())
        && (parsed.set_username("redacted").is_err() || parsed.set_password(None).is_err())
    {
        return "redacted://url".to_owned();
    }
    if parsed.query().is_some() {
        let pairs: Vec<(String, String)> = parsed
            .query_pairs()
            .map(|(k, v)| {
                let lower = k.to_ascii_lowercase();
                if matches!(
                    lower.as_str(),
                    "key" | "api_key" | "apikey" | "token" | "access_token" | "secret" | "auth"
                ) {
                    (k.into_owned(), "REDACTED".to_owned())
                } else {
                    (k.into_owned(), v.into_owned())
                }
            })
            .collect();
        parsed.query_pairs_mut().clear().extend_pairs(pairs);
    }
    scrub_share_codes(parsed.as_str())
}

/// Extracts a valid UTF-8 prefix of at most `limit` bytes without scanning past `limit`.
/// Returns `(prefix, was_clipped)` where `was_clipped` is `true` when tail bytes were dropped.
fn bounded_utf8_prefix(bytes: &[u8], limit: usize) -> (Cow<'_, str>, bool) {
    let (slice, clipped) = match bytes.get(..limit) {
        Some(prefix) if bytes.len() > limit => (prefix, true),
        _ => (bytes, false),
    };
    match std::str::from_utf8(slice) {
        Ok(text) => (Cow::Borrowed(text), clipped),
        Err(err) if err.error_len().is_none() => {
            let valid = slice.get(..err.valid_up_to()).unwrap_or(&[]);
            match std::str::from_utf8(valid) {
                Ok(text) => (Cow::Borrowed(text), true),
                Err(_) => (String::from_utf8_lossy(slice), clipped),
            }
        }
        Err(_) => (String::from_utf8_lossy(slice), clipped),
    }
}

/// Lazily pretty-prints valid JSON when Raw Exchange is opened in the UI, falling back
/// cleanly to the stored raw text when truncated mid-JSON.
fn pretty_print_if_valid_json(raw: &str) -> String {
    match serde_json::from_str::<serde::de::IgnoredAny>(raw) {
        Ok(_) => bistre_protocol::indent_compact_json(raw.as_bytes()),
        Err(_) => raw.to_owned(),
    }
}

impl RawLog {
    fn record_raw_bytes(&self, request_id: &str, url: &str, bytes: &[u8]) {
        let scan_limit = MAX_RAW_BYTES.saturating_add(SHARE_CODE_SCRUB_MARGIN);
        let (prefix, prefix_clipped) = bounded_utf8_prefix(bytes, scan_limit);
        let mut request_body = scrub_share_codes(prefix.as_ref());
        let truncated = prefix_clipped | clip(&mut request_body, MAX_RAW_BYTES);
        if truncated && request_body.capacity() > MAX_RAW_BYTES {
            request_body.shrink_to(MAX_RAW_BYTES);
        }
        let mut log = lock_or_recover(&self.0, "raw_exchanges");
        log.retain(|e| e.request_id != request_id);
        if log.len() >= MAX_RAW_EXCHANGES {
            log.pop_front();
        }
        log.push_back(RawExchange {
            request_id: request_id.to_owned(),
            url: scrub_url_for_log(url),
            request_body,
            response: String::new(),
            truncated,
        });
    }

    fn record_request(&self, request_id: &str, url: &str, body: &serde_json::Value) {
        match serde_json::to_vec(body) {
            Ok(bytes) => self.record_raw_bytes(request_id, url, &bytes),
            Err(err) => {
                tracing::warn!(%err, "raw request not kept");
            }
        }
    }

    fn commit_response(&self, request_id: &str, mut response: String, truncated: bool) {
        if truncated && response.capacity() > MAX_RAW_BYTES {
            response.shrink_to(MAX_RAW_BYTES);
        }
        let mut log = lock_or_recover(&self.0, "raw_exchanges");
        let Some(entry) = log.iter_mut().rev().find(|e| e.request_id == request_id) else {
            return;
        };
        entry.response = response;
        entry.truncated |= truncated;
    }

    fn get(&self, request_id: &str) -> Option<RawExchange> {
        let mut entry = lock_or_recover(&self.0, "raw_exchanges")
            .iter()
            .rev()
            .find(|e| e.request_id == request_id)
            .cloned()?;
        entry.request_body = pretty_print_if_valid_json(&entry.request_body);
        Some(entry)
    }

    fn clear(&self) {
        let mut log = lock_or_recover(&self.0, "raw_exchanges");
        log.clear();
        log.shrink_to_fit();
    }
}

/// Bounded per-request SSE response buffer that commits into `LOG` at most once on stream end.
/// Inactive (zero allocations, zero locks) unless opt-in capture is enabled and `!private_requests`.
#[derive(Debug, Default)]
pub(crate) struct RawResponseBuffer {
    request_id: Option<String>,
    response: String,
    truncated: bool,
}

impl RawResponseBuffer {
    /// Creates an active response buffer only when `request_id` is present, capture is enabled,
    /// and `private_requests` is `false`.
    #[must_use]
    pub(crate) fn new(request_id: Option<&str>, private_requests: bool) -> Self {
        let Some(id) = request_id else {
            return Self::default();
        };
        if !capture_allowed(private_requests) {
            return Self::default();
        }
        Self {
            request_id: Some(id.to_owned()),
            response: String::new(),
            truncated: false,
        }
    }

    /// Appends raw response bytes locally up to [`MAX_RAW_BYTES`] without locking `LOG`.
    pub(crate) fn push(&mut self, bytes: &[u8]) {
        if self.request_id.is_none() || bytes.is_empty() {
            return;
        }
        let remaining = MAX_RAW_BYTES.saturating_sub(self.response.len());
        if remaining == 0 {
            self.truncated = true;
            return;
        }
        let (prefix, prefix_clipped) = bounded_utf8_prefix(bytes, remaining);
        self.response.push_str(prefix.as_ref());
        let clipped = prefix_clipped | clip(&mut self.response, MAX_RAW_BYTES);
        if clipped && self.response.capacity() > MAX_RAW_BYTES {
            self.response.shrink_to(MAX_RAW_BYTES);
        }
        self.truncated |= clipped;
    }
}

impl Drop for RawResponseBuffer {
    fn drop(&mut self) {
        let Some(request_id) = self.request_id.take() else {
            return;
        };
        if !is_capture_enabled() {
            return;
        }
        if self.response.is_empty() && !self.truncated {
            return;
        }
        let response = std::mem::take(&mut self.response);
        LOG.commit_response(&request_id, response, self.truncated);
    }
}

/// Starts the record of `request_id` only when opt-in capture is enabled and `private_requests`
/// is `false`. Under `Private requests` / ZDR this fails closed and records nothing in memory.
pub fn record_request_if_allowed(
    request_id: &str,
    url: &str,
    body: &serde_json::Value,
    private_requests: bool,
) {
    if !capture_allowed(private_requests) {
        return;
    }
    LOG.record_request(request_id, url, body);
}

/// Starts the record of `request_id` from a [`crate::privacy_policy::WireBody`] when opt-in
/// capture is enabled and `private_requests` is `false`.
pub(crate) fn record_wire_body_if_allowed(
    request_id: &str,
    url: &str,
    body: &crate::privacy_policy::WireBody,
    private_requests: bool,
) {
    if !capture_allowed(private_requests) {
        return;
    }
    match body.as_json_bytes() {
        Ok(bytes) => LOG.record_raw_bytes(request_id, url, &bytes),
        Err(err) => {
            tracing::warn!(%err, "raw request not kept");
        }
    }
}

/// Clears all in-memory raw exchange records (invoked on idle reclaim, thread delete, and wipe).
pub fn clear() {
    LOG.clear();
}

/// The kept record of `request_id`, if it is still among the latest [`MAX_RAW_EXCHANGES`].
#[must_use]
pub fn get(request_id: &str) -> Option<RawExchange> {
    LOG.get(request_id)
}

#[cfg(test)]
pub(crate) fn retained_capacity_for_test() -> usize {
    lock_or_recover(&LOG.0, "raw_exchanges").capacity()
}

#[cfg(test)]
pub(crate) struct CaptureTestGuard {
    _lock: std::sync::MutexGuard<'static, ()>,
    prev: bool,
}

#[cfg(test)]
impl Drop for CaptureTestGuard {
    fn drop(&mut self) {
        set_capture_enabled(self.prev);
        clear();
    }
}

#[cfg(test)]
pub(crate) fn lock_capture_for_test(enabled: bool) -> CaptureTestGuard {
    static TEST_LOCK: LazyLock<Mutex<()>> = LazyLock::new(|| Mutex::new(()));
    let guard = lock_or_recover(&TEST_LOCK, "raw_exchange_test_lock");
    let prev = is_capture_enabled();
    clear();
    set_capture_enabled(enabled);
    CaptureTestGuard { _lock: guard, prev }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::privacy_policy::WireBody;

    /// Records are bounded in count and size, cut on a character boundary, and a retry
    /// replaces its earlier record.
    #[test]
    fn records_are_bounded_a_retry_replaces_its_record() -> Result<(), &'static str> {
        let log = RawLog::default();
        let id = |i: usize| format!("run:llm:{i}");
        for i in 0..=MAX_RAW_EXCHANGES {
            log.record_request(
                &id(i),
                "https://example.test/v1",
                &serde_json::json!({ "n": i }),
            );
        }
        assert_eq!(log.get(&id(0)), None, "the oldest is dropped");
        log.record_request(&id(1), "u", &serde_json::json!({ "retry": true }));
        let mut buf = RawResponseBuffer {
            request_id: Some(id(1)),
            response: String::new(),
            truncated: false,
        };
        buf.push("data: \u{e9}".repeat(MAX_RAW_BYTES).as_bytes());
        let resp = std::mem::take(&mut buf.response);
        let truncated = buf.truncated;
        buf.request_id = None;
        log.commit_response(&id(1), resp, truncated);
        let kept = log.get(&id(1)).ok_or("kept")?;
        assert!(kept.request_body.contains("retry"));
        assert!(kept.truncated);
        assert!(kept.response.len() <= MAX_RAW_BYTES);
        assert_eq!(
            lock_or_recover(&log.0, "raw_exchanges").len(),
            MAX_RAW_EXCHANGES
        );
        Ok(())
    }

    #[test]
    fn lazy_pretty_prints_valid_json_falls_back_when_truncated() -> Result<(), &'static str> {
        let log = RawLog::default();
        let compact = br#"{"model":"test-chat-model","messages":[{"role":"user","content":"hi"}]}"#;
        log.record_raw_bytes("req_compact", "https://api.example.invalid/v1", compact);

        // Stored raw bytes remain compact until get() is called.
        let stored_len = lock_or_recover(&log.0, "raw_exchanges")
            .iter()
            .find(|e| e.request_id == "req_compact")
            .map(|e| e.request_body.len())
            .ok_or("stored entry")?;
        assert_eq!(stored_len, compact.len());

        // get() lazily pretty-prints valid JSON.
        let pretty = log.get("req_compact").ok_or("pretty entry")?;
        assert!(!pretty.truncated);
        assert!(pretty.request_body.contains('\n'));
        assert!(
            pretty
                .request_body
                .contains("\"model\": \"test-chat-model\"")
        );

        // Oversized WireBody::JsonBytes is clipped mid-JSON and falls back cleanly on get().
        let oversized = format!(r#"{{"blob":"{}"}}"#, "x".repeat(MAX_RAW_BYTES + 16_384));
        log.record_raw_bytes(
            "req_large",
            "https://api.example.invalid/v1",
            oversized.as_bytes(),
        );
        let clipped = log.get("req_large").ok_or("clipped entry")?;
        assert!(clipped.truncated);
        assert!(clipped.request_body.len() <= MAX_RAW_BYTES);
        assert!(clipped.request_body.starts_with(r#"{"blob":""#));
        Ok(())
    }

    #[test]
    fn wire_body_fails_closed_scrubs_share_codes_across_boundary() -> Result<(), &'static str> {
        let share_token = [
            "ai-provider:v1:",
            "eyJuYW1lIjoiVGVzdCIsImFwaUtleSI6InNlY3JldCJ9",
        ]
        .concat();

        // Fail-closed under private_requests = true even when opt-in capture is enabled.
        let _cap = lock_capture_for_test(true);
        let private_body =
            WireBody::JsonBytes(format!(r#"{{"note":"{share_token}"}}"#).into_bytes());
        record_wire_body_if_allowed(
            "req_wire_priv_1",
            "https://api.example.invalid/v1",
            &private_body,
            true,
        );
        assert_eq!(get("req_wire_priv_1"), None);

        // Share code spanning the MAX_RAW_BYTES boundary is still scrubbed before final clip.
        let log = RawLog::default();
        let prefix_pad = "a".repeat(MAX_RAW_BYTES - 24);
        let payload = format!(
            r#"{{"p":"{prefix_pad}{share_token}","tail":"{}"}}"#,
            "z".repeat(8192)
        );
        log.record_raw_bytes(
            "req_boundary_scrub",
            "https://api.example.invalid/v1",
            payload.as_bytes(),
        );
        let kept = log.get("req_boundary_scrub").ok_or("boundary entry")?;
        assert!(kept.truncated);
        assert!(kept.request_body.len() <= MAX_RAW_BYTES);
        assert!(!kept.request_body.contains("eyJuYW1l"));
        assert!(!kept.request_body.contains("ai-provider:v1:"));
        assert!(kept.request_body.contains("[REDACTED]"));
        Ok(())
    }

    #[test]
    fn scrub_share_codes_handles_multiple_empty_clean_inputs() {
        assert_eq!(scrub_share_codes("plain text"), "plain text");
        assert_eq!(
            scrub_share_codes("empty prefix ai-provider:v1: only"),
            "empty prefix ai-provider:v1: only"
        );
        assert_eq!(
            scrub_share_codes("a ai-provider:v1:AAA+1/2= b ai-provider:v1:BBB_3-4."),
            "a [REDACTED] b [REDACTED]."
        );
    }

    #[test]
    fn append_response_caps_retained_capacity_clear_releases_ring() -> Result<(), &'static str> {
        let log = RawLog::default();
        log.record_request(
            "req_cap",
            "https://api.example.invalid/v1",
            &serde_json::json!({ "ok": true }),
        );
        let huge_chunk = vec![b'a'; MAX_RAW_BYTES * 4];
        let mut buf = RawResponseBuffer {
            request_id: Some("req_cap".to_owned()),
            response: String::new(),
            truncated: false,
        };
        buf.push(&huge_chunk);
        let resp = std::mem::take(&mut buf.response);
        let truncated = buf.truncated;
        buf.request_id = None;
        log.commit_response("req_cap", resp, truncated);
        {
            let guard = lock_or_recover(&log.0, "raw_exchanges");
            let entry = guard
                .iter()
                .find(|e| e.request_id == "req_cap")
                .ok_or("entry")?;
            assert!(entry.truncated);
            assert_eq!(entry.response.len(), MAX_RAW_BYTES);
            assert!(
                entry.response.capacity() <= MAX_RAW_BYTES + 4096,
                "oversized chunk should not leave multi-MiB capacity retained: {}",
                entry.response.capacity()
            );
        }
        log.clear();
        let guard = lock_or_recover(&log.0, "raw_exchanges");
        assert!(guard.is_empty());
        assert_eq!(guard.capacity(), 0);
        Ok(())
    }

    #[test]
    fn opt_in_capture_gates_recording_and_buffers_response_until_drop() -> Result<(), &'static str>
    {
        let off = lock_capture_for_test(false);
        record_request_if_allowed(
            "req_off",
            "https://api.example.invalid/v1",
            &serde_json::json!({ "ok": true }),
            false,
        );
        assert_eq!(get("req_off"), None);
        drop(off);

        let _on = lock_capture_for_test(true);
        record_request_if_allowed(
            "req_on",
            "https://api.example.invalid/v1?api_key=secret",
            &serde_json::json!({ "ok": true }),
            false,
        );
        {
            let mut buf = RawResponseBuffer::new(Some("req_on"), false);
            buf.push(b"data: chunk1\n\n");
            buf.push(b"data: chunk2\n\n");
            let mid = get("req_on").ok_or("mid entry")?;
            assert!(
                mid.response.is_empty(),
                "response must stay buffered locally until stream finishes"
            );
        }
        let done = get("req_on").ok_or("done entry")?;
        assert_eq!(done.response, "data: chunk1\n\ndata: chunk2\n\n");
        assert!(done.url.contains("REDACTED"));
        assert!(!done.url.contains("secret"));
        Ok(())
    }
}
