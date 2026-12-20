//! Strict `SemVer` 2.0 parsing, query-preserving `.minisig` URL derivation, and
//! bounded Windows sharing-violation retry helpers shared across OTA modules (`D5-8`).

use std::cmp::Ordering;
use std::path::Path;
use std::time::Duration;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

/// Parsed `SemVer` 2.0 version (build metadata validated at parse time, ignored for precedence).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct SemVer {
    pub(crate) core: (u64, u64, u64),
    pub(crate) pre: Vec<PreId>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum PreId {
    Num(u64),
    Alpha(String),
}

impl PartialOrd for PreId {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl Ord for PreId {
    fn cmp(&self, other: &Self) -> Ordering {
        match (self, other) {
            (Self::Num(a), Self::Num(b)) => a.cmp(b),
            (Self::Num(_), Self::Alpha(_)) => Ordering::Less,
            (Self::Alpha(_), Self::Num(_)) => Ordering::Greater,
            (Self::Alpha(a), Self::Alpha(b)) => a.cmp(b),
        }
    }
}

impl PartialOrd for SemVer {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl Ord for SemVer {
    fn cmp(&self, other: &Self) -> Ordering {
        self.core
            .cmp(&other.core)
            .then_with(|| match (self.pre.is_empty(), other.pre.is_empty()) {
                (true, true) => Ordering::Equal,
                // A release outranks any of its prereleases (SemVer 2.0.0 section 11).
                (true, false) => Ordering::Greater,
                (false, true) => Ordering::Less,
                (false, false) => self.pre.cmp(&other.pre),
            })
    }
}

fn parse_numeric_part(part: &str) -> Option<u64> {
    if part.is_empty() || !part.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    if part.len() > 1 && part.starts_with('0') {
        return None;
    }
    match part.parse::<u64>() {
        Ok(val) => Some(val),
        Err(_) => None,
    }
}

fn is_valid_semver_ident(ident: &str) -> bool {
    !ident.is_empty()
        && ident
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-')
}

/// Strictly parses a `SemVer` 2.0 string (optional single leading `'v'`), rejecting trailing
/// garbage, missing/extra core components, leading zeros, or empty prerelease/build segments.
pub(crate) fn parse_semver_strict(raw: &str) -> Option<SemVer> {
    let trimmed = raw.trim();
    let stripped = trimmed.strip_prefix('v').unwrap_or(trimmed);
    if stripped.is_empty() {
        return None;
    }
    let (without_build, build_opt) = match stripped.split_once('+') {
        Some((head, build)) => (head, Some(build)),
        None => (stripped, None),
    };
    if let Some(build) = build_opt
        && (build.is_empty() || !build.split('.').all(is_valid_semver_ident))
    {
        return None;
    }
    let (core_str, pre_opt) = match without_build.split_once('-') {
        Some((core, pre)) => (core, Some(pre)),
        None => (without_build, None),
    };
    let mut core_parts = core_str.split('.');
    let major = parse_numeric_part(core_parts.next()?)?;
    let minor = parse_numeric_part(core_parts.next()?)?;
    let patch = parse_numeric_part(core_parts.next()?)?;
    if core_parts.next().is_some() {
        return None;
    }
    let mut pre = Vec::new();
    if let Some(pre_str) = pre_opt {
        if pre_str.is_empty() {
            return None;
        }
        for id in pre_str.split('.') {
            if !is_valid_semver_ident(id) {
                return None;
            }
            if id.bytes().all(|b| b.is_ascii_digit()) {
                let num = parse_numeric_part(id)?;
                pre.push(PreId::Num(num));
            } else {
                pre.push(PreId::Alpha(id.to_owned()));
            }
        }
    }
    Some(SemVer {
        core: (major, minor, patch),
        pre,
    })
}

/// `SemVer` 2.0 precedence check guarding against downgrade attacks (fails closed on malformed input).
pub(crate) fn is_semver_newer(candidate: &str, current: &str) -> bool {
    match (parse_semver_strict(candidate), parse_semver_strict(current)) {
        (Some(cand), Some(curr)) => cand > curr,
        _ => false,
    }
}

/// Returns `true` when both strings parse as valid `SemVer` 2.0 with identical precedence.
pub(crate) fn is_same_semver(a: &str, b: &str) -> bool {
    match (parse_semver_strict(a), parse_semver_strict(b)) {
        (Some(va), Some(vb)) => va == vb,
        _ => false,
    }
}

/// Returns `true` when `version` parses as a valid `SemVer` prerelease (e.g. `0.2.0-beta.1`).
pub(crate) fn is_prerelease(version: &str) -> bool {
    parse_semver_strict(version).is_some_and(|v| !v.pre.is_empty())
}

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

fn days_from_civil(year: i64, month: u32, day: u32) -> i64 {
    let y = if month <= 2 { year - 1 } else { year };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let m = i64::from(month);
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + i64::from(day) - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}
