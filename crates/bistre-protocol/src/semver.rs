//! Strict `SemVer` 2.0 parsing and precedence comparison shared across OTA and IPC upgrade guards.

use std::cmp::Ordering;

/// Parsed `SemVer` 2.0 version (build metadata validated at parse time, ignored for precedence).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SemVer {
    pub core: (u64, u64, u64),
    pub pre: Vec<PreId>,
}

/// One dot-separated prerelease identifier in a `SemVer` 2.0 string.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PreId {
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
pub fn parse_semver_strict(raw: &str) -> Option<SemVer> {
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
pub fn is_semver_newer(candidate: &str, current: &str) -> bool {
    match (parse_semver_strict(candidate), parse_semver_strict(current)) {
        (Some(cand), Some(curr)) => cand > curr,
        _ => false,
    }
}

/// Returns `true` when both strings parse as valid `SemVer` 2.0 with identical precedence.
pub fn is_same_semver(a: &str, b: &str) -> bool {
    match (parse_semver_strict(a), parse_semver_strict(b)) {
        (Some(va), Some(vb)) => va == vb,
        _ => false,
    }
}

/// Returns `true` when `version` parses as a valid `SemVer` prerelease (e.g. `0.2.0-beta.1`).
pub fn is_prerelease(version: &str) -> bool {
    parse_semver_strict(version).is_some_and(|v| !v.pre.is_empty())
}
