//! The raw request body and response stream of the latest chat requests, kept in memory only
//! (never saved, gone when the core stops) so a reply's More menu can show what was sent and
//! what came back. Keys are never in it: they travel in headers, which are not kept, and a
//! query key is added to the URL only when the request is sent.

use std::collections::VecDeque;
use std::sync::{LazyLock, Mutex};

use bistre_protocol::lock_or_recover;
use serde::{Deserialize, Serialize};

/// Requests kept; the oldest is dropped first.
pub(crate) const MAX_RAW_EXCHANGES: usize = 16;
/// Bytes kept of each request body and each response, in UTF-8.
pub(crate) const MAX_RAW_BYTES: usize = 256 * 1024;

/// One request as it was built and the bytes its response streamed.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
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

static SHARE_CODE_RE: LazyLock<Option<regex_lite::Regex>> = LazyLock::new(|| {
    crate::compile_static_regex!(r"ai-provider:v1:[A-Za-z0-9+/=_-]+", "raw_exchange")
});

fn scrub_share_codes(text: &str) -> String {
    match SHARE_CODE_RE.as_ref() {
        Some(re) => re.replace_all(text, "[REDACTED]").into_owned(),
        None => text.to_owned(),
    }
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
    let Ok(mut parsed) = crate::url_parse::Url::parse(raw) else {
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

impl RawLog {
    fn record_request(&self, request_id: &str, url: &str, body: &serde_json::Value) {
        let mut request_body = match serde_json::to_string_pretty(body) {
            Ok(text) => scrub_share_codes(&text),
            Err(err) => {
                tracing::warn!(%err, "raw request not kept");
                return;
            }
        };
        let truncated = clip(&mut request_body, MAX_RAW_BYTES);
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

    fn append_response(&self, request_id: &str, bytes: &[u8]) {
        let mut log = lock_or_recover(&self.0, "raw_exchanges");
        let Some(entry) = log.iter_mut().rev().find(|e| e.request_id == request_id) else {
            return;
        };
        if entry.response.len() >= MAX_RAW_BYTES {
            entry.truncated = true;
            return;
        }
        entry.response.push_str(&String::from_utf8_lossy(bytes));
        entry.truncated |= clip(&mut entry.response, MAX_RAW_BYTES);
    }

    fn get(&self, request_id: &str) -> Option<RawExchange> {
        lock_or_recover(&self.0, "raw_exchanges")
            .iter()
            .rev()
            .find(|e| e.request_id == request_id)
            .cloned()
    }

    fn clear(&self) {
        lock_or_recover(&self.0, "raw_exchanges").clear();
    }
}

/// Starts the record of `request_id` only when `private_requests` is `false`.
/// Under `Private requests` / ZDR this fails closed and records nothing in memory.
pub fn record_request_if_allowed(
    request_id: &str,
    url: &str,
    body: &serde_json::Value,
    private_requests: bool,
) {
    if private_requests {
        return;
    }
    LOG.record_request(request_id, url, body);
}

/// Starts the record of `request_id` from a [`crate::privacy_policy::WireBody`] when
/// `private_requests` is `false`.
pub(crate) fn record_wire_body_if_allowed(
    request_id: &str,
    url: &str,
    body: &crate::privacy_policy::WireBody,
    private_requests: bool,
) {
    if private_requests {
        return;
    }
    let val = body.to_value();
    LOG.record_request(request_id, url, &val);
}

/// Adds streamed response bytes to `request_id`'s record, up to [`MAX_RAW_BYTES`].
/// Ignored when `private_requests` is `true` or no matching request was recorded.
pub(crate) fn append_response_if_allowed(request_id: &str, bytes: &[u8], private_requests: bool) {
    if private_requests {
        return;
    }
    LOG.append_response(request_id, bytes);
}

/// Clears all in-memory raw exchange records (invoked on thread delete and data wipe).
pub fn clear() {
    LOG.clear();
}

/// The kept record of `request_id`, if it is still among the latest [`MAX_RAW_EXCHANGES`].
#[must_use]
pub fn get(request_id: &str) -> Option<RawExchange> {
    LOG.get(request_id)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Records are bounded in count and size, cut on a character boundary, and a retry
    /// replaces its earlier record.
    #[test]
    fn records_are_bounded_and_a_retry_replaces_its_record() -> Result<(), &'static str> {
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
        log.append_response(&id(1), "data: \u{e9}".repeat(MAX_RAW_BYTES).as_bytes());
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
}
