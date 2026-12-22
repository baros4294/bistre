//! Strict `SemVer` 2.0 parsing, query-preserving `.minisig` URL derivation, and
//! bounded Windows sharing-violation retry helpers shared across OTA modules (`D5-8`).

use std::path::Path;
use std::time::Duration;

pub(crate) use bistre_protocol::semver::{
    is_prerelease, is_same_semver, is_semver_newer, parse_semver_strict,
};
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

use crate::platform::civil_date::days_from_civil;

/// Channel-aware update availability check: `"stable"` ignores prereleases while `"beta"` accepts
/// them, always enforcing strict `SemVer` 2.0 monotonicity.
pub(crate) fn is_update_available_for_channel(
    candidate: &str,
    current: &str,
    channel: &str,
) -> bool {
    if parse_semver_strict(candidate).is_none() || parse_semver_strict(current).is_none() {
        return false;
    }
    if channel.eq_ignore_ascii_case("stable") && is_prerelease(candidate) {
        return false;
    }
    is_semver_newer(candidate, current)
}

/// Derives the detached `.minisig` signature URL for `feed_url`, inserting `.minisig` onto the
/// URL path BEFORE any query string (`?token=...`) so signed CDN URLs stay intact (`D5-8`).
pub(crate) fn minisig_url_for(feed_url: &str) -> BistreResult<String> {
    let mut parsed = reqwest::Url::parse(feed_url.trim())
        .map_err(|_| BistreError::with_detail(DiagnosticKey::OtaCheckFailed, "invalid_feed_url"))?;
    let next_path = format!("{}.minisig", parsed.path());
    parsed.set_path(&next_path);
    Ok(parsed.into())
}

/// Bounded retry delays for transient Windows `ERROR_SHARING_VIOLATION` / AV scan locks (`D5-8`).
const SHARING_RETRY_DELAYS_MS: [u64; 5] = [20, 40, 80, 160, 320];

/// Returns `true` when `err` is a transient Windows file-sharing or pending-delete lock error.
pub(crate) fn is_transient_sharing_error(err: &std::io::Error) -> bool {
    // Win32 ERROR_SHARING_VIOLATION (32), ERROR_LOCK_VIOLATION (33), ERROR_ACCESS_DENIED (5).
    matches!(err.raw_os_error(), Some(32 | 33)) || (cfg!(windows) && err.raw_os_error() == Some(5))
}

/// Retries a blocking filesystem operation on transient Windows sharing violations with bounded backoff.
fn retry_sharing_sync<T>(mut op: impl FnMut() -> std::io::Result<T>) -> std::io::Result<T> {
    let mut attempt = 0_usize;
    loop {
        match op() {
            Ok(val) => return Ok(val),
            Err(err) if is_transient_sharing_error(&err) => {
                let Some(&delay_ms) = SHARING_RETRY_DELAYS_MS.get(attempt) else {
                    return Err(err);
                };
                attempt += 1;
                std::thread::park_timeout(Duration::from_millis(delay_ms));
            }
            Err(err) => return Err(err),
        }
    }
}

/// Renames `src` to `dst`, retrying transient Windows sharing violations cleanly.
pub(crate) fn rename_with_sharing_retry_sync(src: &Path, dst: &Path) -> std::io::Result<()> {
    retry_sharing_sync(|| std::fs::rename(src, dst))
}

/// Removes a directory tree, retrying transient Windows sharing violations cleanly.
pub(crate) fn remove_dir_all_with_sharing_retry_sync(dir: &Path) -> std::io::Result<()> {
    retry_sharing_sync(|| match std::fs::remove_dir_all(dir) {
        Ok(()) => Ok(()),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(err) => Err(err),
    })
}

/// Removes a single file, retrying transient Windows sharing violations cleanly.
pub(crate) fn remove_file_with_sharing_retry_sync(path: &Path) -> std::io::Result<()> {
    retry_sharing_sync(|| match std::fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(err) => Err(err),
    })
}

/// Parses a UTC RFC 3339 timestamp (`YYYY-MM-DDTHH:MM:SSZ` or `+00:00`) into Unix milliseconds.
pub(crate) fn parse_rfc3339_utc_ms(raw: &str) -> Option<i64> {
    let trimmed = raw.trim();
    let core = trimmed
        .strip_suffix('Z')
        .or_else(|| trimmed.strip_suffix('z'))
        .or_else(|| trimmed.strip_suffix("+00:00"))
        .or_else(|| trimmed.strip_suffix("-00:00"))?;
    let (date_part, time_part) = core.split_once('T').or_else(|| core.split_once('t'))?;
    let time_whole = time_part.split('.').next()?;
    let (year, month, day) = parse_ymd(date_part)?;
    let (hour, minute, second) = parse_hms(time_whole)?;
    let days = days_from_civil(year, month, day);
    let secs = days
        .checked_mul(86_400)?
        .checked_add(i64::from(hour) * 3_600 + i64::from(minute) * 60 + i64::from(second))?;
    secs.checked_mul(1_000)
}

fn parse_ymd(raw: &str) -> Option<(i64, u32, u32)> {
    let mut it = raw.split('-');
    let y: i64 = match it.next()?.parse() {
        Ok(v) => v,
        Err(_) => return None,
    };
    let mo: u32 = match it.next()?.parse() {
        Ok(v) => v,
        Err(_) => return None,
    };
    let d: u32 = match it.next()?.parse() {
        Ok(v) => v,
        Err(_) => return None,
    };
    if it.next().is_some() || !(1..=12).contains(&mo) || !(1..=31).contains(&d) {
        return None;
    }
    Some((y, mo, d))
}

fn parse_hms(raw: &str) -> Option<(u32, u32, u32)> {
    let mut it = raw.split(':');
    let h: u32 = match it.next()?.parse() {
        Ok(v) => v,
        Err(_) => return None,
    };
    let mi: u32 = match it.next()?.parse() {
        Ok(v) => v,
        Err(_) => return None,
    };
    let s: u32 = match it.next()?.parse() {
        Ok(v) => v,
        Err(_) => return None,
    };
    if it.next().is_some() || h > 23 || mi > 59 || s > 60 {
        return None;
    }
    Some((h, mi, s.min(59)))
}
