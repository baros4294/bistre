//! One backoff per provider shared by every run: when one run is told to
//! wait, the others sending to the same provider wait too instead of each retrying it on its
//! own. Bounded: one entry per provider id, expired entries dropped on each note.

use std::collections::HashMap;
use std::sync::Mutex;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use reqwest::header::HeaderMap;

use crate::error_policy::MAX_ERROR_BODY_SCAN_BYTES;

/// The most providers tracked at once (entries are dropped when they expire).
const MAX_TRACKED_PROVIDERS: usize = 256;
const MIN_HINT_MS: u64 = 1_000;
/// Sane ceiling on server-supplied `Retry-After` hints (120 s) so one huge header never stalls runs.
pub(crate) const MAX_HINT_MS: u64 = 120_000;

/// Extracts `retry_after_ms=N` from a failure detail code.
pub(crate) fn retry_after_from_detail(detail: Option<&str>) -> Option<u64> {
    let raw = detail?
        .split(';')
        .find_map(|part| part.strip_prefix("retry_after_ms="))?;
    let Ok(ms) = raw.parse() else {
        return None;
    };
    Some(ms)
}

/// Parses the server retry hint in milliseconds, clamped to `1 s..=120 s`.
pub(crate) fn parse_retry_hint(headers: &HeaderMap, body: &str, now: SystemTime) -> Option<u64> {
    let header = |name: &str| {
        let Ok(s) = headers.get(name)?.to_str() else {
            return None;
        };
        Some(s.trim())
    };
    let header_ms = header("retry-after-ms").and_then(|v| {
        let Ok(ms) = v.parse::<u64>() else {
            return None;
        };
        (ms > 0).then_some(ms)
    });
    let raw_ms = header_ms
        .or_else(|| header("retry-after").and_then(|v| parse_retry_after_value(v, now)))
        .or_else(|| parse_gemini_retry_delay(body))?;
    Some(raw_ms.clamp(MIN_HINT_MS, MAX_HINT_MS))
}

/// `Retry-After`: delta-seconds or an RFC 7231 IMF-fixdate.
pub(crate) fn parse_retry_after_value(value: &str, now: SystemTime) -> Option<u64> {
    if let Ok(secs) = value.parse::<u64>() {
        return Some(secs.saturating_mul(1000));
    }
    let target = parse_imf_fixdate(value)?;
    let now_secs = match now.duration_since(UNIX_EPOCH) {
        Ok(dur) => dur.as_secs(),
        Err(_) => return None,
    };
    Some(target.saturating_sub(now_secs).saturating_mul(1000))
}

/// Parses `Sun, 06 Nov 1994 08:49:37 GMT` into Unix seconds.
pub(crate) fn parse_imf_fixdate(value: &str) -> Option<u64> {
    let parts: Vec<&str> = value.split_whitespace().collect();
    let [dow, day_s, mon_s, year_s, hms_s, tz] = parts.as_slice() else {
        return None;
    };
    if *tz != "GMT" || !dow.ends_with(',') {
        return None;
    }
    let Ok(day) = day_s.parse::<u64>() else {
        return None;
    };
    let month = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ]
    .iter()
    .position(|m| m == mon_s)?;
    let Ok(year) = year_s.parse::<i64>() else {
        return None;
    };
    let mut hms = hms_s.split(':');
    let (Ok(hh), Ok(mm), Ok(ss), None) = (
        hms.next()?.parse::<u64>(),
        hms.next()?.parse::<u64>(),
        hms.next()?.parse::<u64>(),
        hms.next(),
    ) else {
        return None;
    };
    if !(1970..=9999).contains(&year) || !(1..=31).contains(&day) || hh > 23 || mm > 59 || ss > 60 {
        return None;
    }
    let (Ok(month_u32), Ok(day_u32)) = (u32::try_from(month + 1), u32::try_from(day)) else {
        return None;
    };
    let epoch_days = days_from_civil(year, month_u32, day_u32);
    let Ok(time_secs) = i64::try_from(hh * 3600 + mm * 60 + ss) else {
        return None;
    };
    let secs = epoch_days.checked_mul(86_400)? + time_secs;
    let Ok(secs) = u64::try_from(secs) else {
        return None;
    };
    Some(secs)
}

/// Days since 1970-01-01 for a proleptic Gregorian date (Howard Hinnant's algorithm).
pub(crate) fn days_from_civil(year: i64, month: u32, day: u32) -> i64 {
    let y = if month <= 2 { year - 1 } else { year };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let m = i64::from(month);
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + i64::from(day) - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

/// Finds `"retryDelay": "12.5s"` (Gemini `google.rpc.RetryInfo`) in the bounded body.
pub(crate) fn parse_gemini_retry_delay(body: &str) -> Option<u64> {
    let end = body.floor_char_boundary(MAX_ERROR_BODY_SCAN_BYTES);
    let lower = body.get(..end).unwrap_or(body).to_ascii_lowercase();
    let (_, rest) = lower.split_once("\"retrydelay\"")?;
    let (_, value) = rest.split_once('"')?;
    let (raw, _) = value.split_once('"')?;
    let text = raw.trim().strip_suffix('s')?;
    let (whole, frac) = text.split_once('.').unwrap_or((text, ""));
    let Ok(secs) = whole.parse::<u64>() else {
        return None;
    };
    let frac_padded = format!("{frac:0<3}");
    let Ok(frac_ms) = frac_padded.get(..3)?.parse::<u64>() else {
        return None;
    };
    Some(secs.saturating_mul(1000).saturating_add(frac_ms))
}

#[derive(Debug, Default)]
pub(crate) struct ProviderBackoff {
    not_before: Mutex<HashMap<String, Instant>>,
}

impl ProviderBackoff {
    /// Builds a scoped cooldown key (`provider:model:key_hash`) so rate limits on one key or model
    /// do not needlessly block unrelated keys or models on the same provider without storing raw keys.
    #[must_use]
    pub(crate) fn scope_key(
        provider_id: &str,
        model_id: &str,
        key_material: Option<&str>,
    ) -> String {
        let m = model_id.trim();
        let k = match key_material.map(str::trim).filter(|s| !s.is_empty()) {
            Some(raw) => {
                let hex = blake3::hash(raw.as_bytes()).to_hex();
                hex.get(..12).unwrap_or(hex.as_str()).to_owned()
            }
            None => "*".to_owned(),
        };
        format!("{provider_id}:{m}:{k}")
    }

    /// Records that `scope` should not be sent to for `wait`, from `now`.
    pub(crate) fn note(&self, provider_id: &str, now: Instant, wait: Duration) {
        let until = now + wait;
        let mut map = bistre_protocol::lock_or_recover(&self.not_before, "provider_backoff");
        map.retain(|_, t| *t > now);
        if map.len() >= MAX_TRACKED_PROVIDERS && !map.contains_key(provider_id) {
            return;
        }
        let slot = map.entry(provider_id.to_owned()).or_insert(until);
        if *slot < until {
            *slot = until;
        }
    }

    /// How long a new request to `provider_id` should wait, if at all.
    pub(crate) fn remaining(&self, provider_id: &str, now: Instant) -> Option<Duration> {
        let map = bistre_protocol::lock_or_recover(&self.not_before, "provider_backoff");
        map.get(provider_id)
            .and_then(|t| t.checked_duration_since(now))
            .filter(|d| !d.is_zero())
    }

    /// `Retry now`: the user asked to send again at once.
    pub(crate) fn clear(&self, provider_id: &str) {
        bistre_protocol::lock_or_recover(&self.not_before, "provider_backoff").remove(provider_id);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_run_sees_the_longest_wait_for_its_provider() {
        let backoff = ProviderBackoff::default();
        let now = Instant::now();
        backoff.note("p1", now, Duration::from_secs(30));
        backoff.note("p1", now, Duration::from_secs(5));
        assert_eq!(backoff.remaining("p1", now), Some(Duration::from_secs(30)));
        assert_eq!(
            backoff.remaining("p2", now),
            None,
            "other providers are not held"
        );
        assert_eq!(backoff.remaining("p1", now + Duration::from_secs(31)), None);
        backoff.clear("p1");
        assert_eq!(backoff.remaining("p1", now), None);
    }
}
