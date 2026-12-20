//! Zero-telemetry Track-A & Track-B Signed OTA Update Client (Spec 10, ADR-0008).
//!
//! Invariants:
//! - Plain HTTPS GET of static `manifest.json` (+ mandatory `.minisig` preserving query strings).
//! - Offline Ed25519 signature verification via `bistre_crypto::verify_minisign_bytes`, signed
//!   manifest expiry (`A-104`), and SHA-256 verification streamed in 64 KiB chunks (256 MiB cap).
//! - Strict `SemVer` 2.0 precedence including prereleases (`semver_util`).
//! - External ownership (Flatpak/Snap/system pkg) and `active_runs > 0` guards apply to ALL tracks.
//! - Signed `manifest_json` + `manifest_sig` are persisted in `staged.json` so `ota_verify`
//!   re-verifies Ed25519 + expiry + FD-pinned SHA-256 before any privileged install (`A-031`).

use std::time::{SystemTime, UNIX_EPOCH};

use bistre_crypto::verify_minisign_bytes;
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, UpdateCheckResult};

pub(crate) use super::ota_stage::{StagedUpdateReceipt, stage_update_artifact_with_progress};
#[cfg(test)]
pub(crate) use super::ota_stage::{stage_update_artifact, stage_update_artifact_with_mode};
#[cfg(test)]
pub(crate) use super::semver_util::{is_same_semver, parse_semver_strict};
pub(crate) use super::semver_util::{
    is_semver_newer, is_update_available_for_channel, minisig_url_for,
};

/// Hard cap on a manifest or signature document.
const MAX_OTA_MANIFEST_BYTES: usize = 1024 * 1024;

/// Public Ed25519 Minisign verification key for official Bistre releases (key id `84A60109283936B3`).
pub(crate) const OFFICIAL_RELEASE_PUBKEY_B64: &str =
    "RWSzNjkoCQGmhPhmWgUEVRju0AEHELP3evLMpoKRKRvhlpCZAL43T2Yb";

/// Default official GitHub Releases OTA manifest URL.
pub(crate) const DEFAULT_OTA_FEED_URL: &str = bistre_protocol::DEFAULT_OTA_MANIFEST_URL;

/// A manifest whose minisign signature and expiry verified against the release key.
///
/// Only [`check_for_updates_on_channel`] constructs it (module-private fields, no `Deserialize`),
/// so staging never acts on a URL or digest that did not come from a signed manifest.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct VerifiedManifest {
    pub(super) latest_version: String,
    pub(super) track: String,
    pub(super) ownership_mode: String,
    pub(super) download_url: String,
    pub(super) sha256_hex: String,
    pub(super) download_size_bytes: u64,
    pub(super) manifest_json: String,
    pub(super) manifest_sig: String,
}

impl VerifiedManifest {
    /// The version this signed manifest offers.
    pub(crate) fn latest_version(&self) -> &str {
        &self.latest_version
    }
}

/// Detects whether the current executable is owned by an external package manager (Spec 10).
/// Bistre's own `.deb` and `.rpm` (in `/opt/bistre`) update themselves through the system's
/// password prompt; a Flatpak, a Snap, or another package under `/usr` or `/opt` does not.
pub(crate) fn detect_ownership_mode() -> &'static str {
    if std::env::var_os("FLATPAK_ID").is_some_and(|v| !v.is_empty()) {
        return "flatpak";
    }
    if std::env::var_os("SNAP").is_some_and(|v| !v.is_empty()) {
        return "snap";
    }
    if let Ok(exe) = std::env::current_exe() {
        let ours = exe.starts_with(crate::ota_manifest::LINUX_PACKAGE_DIR);
        let s = exe.to_string_lossy();
        if !ours && (s.starts_with("/usr/") || s.starts_with("/opt/")) {
            return "system_package_manager";
        }
    }
    "self_managed"
}

/// Resolves the release key: an explicit override wins (an explicit empty key fails closed),
/// otherwise uses `embedded_default`. No key means OTA is disabled; the check is never skipped.
fn resolve_release_key_with<'a>(
    release_key: Option<&'a str>,
    embedded_default: &'a str,
) -> BistreResult<&'a str> {
    let selected = match release_key {
        Some(explicit) => explicit.trim(),
        None => embedded_default.trim(),
    };
    if selected.is_empty() {
        return Err(BistreError::new(DiagnosticKey::OtaSigningKeyMissing));
    }
    Ok(selected)
}

fn resolve_release_key(release_key: Option<&str>) -> BistreResult<&str> {
    resolve_release_key_with(release_key, OFFICIAL_RELEASE_PUBKEY_B64)
}

/// Normalizes user-supplied update feed strings into a canonical HTTPS `manifest.json` URL.
pub(crate) fn normalize_ota_feed_url(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return DEFAULT_OTA_FEED_URL.to_owned();
    }
    if !trimmed.contains("://") {
        let slug = trimmed.trim_matches('/');
        if let Some((owner, repo)) = slug.split_once('/')
            && !owner.is_empty()
            && !repo.is_empty()
            && !repo.contains('/')
            && owner
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
            && repo
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
        {
            return format!(
                "https://github.com/{owner}/{repo}/releases/latest/download/manifest.json"
            );
        }
        return trimmed.to_owned();
    }
    if let Ok(parsed) = reqwest::Url::parse(trimmed)
        && parsed
            .host_str()
            .is_some_and(|h| h.eq_ignore_ascii_case("github.com"))
    {
        let segs: Vec<&str> = parsed
            .path()
            .trim_matches('/')
            .split('/')
            .filter(|s| !s.is_empty())
            .collect();
        if let [owner, repo, rest @ ..] = segs.as_slice()
            && (rest.is_empty()
                || matches!(rest, [r] if r.eq_ignore_ascii_case("releases"))
                || matches!(rest, [r, l] if r.eq_ignore_ascii_case("releases") && l.eq_ignore_ascii_case("latest")))
        {
            return format!(
                "https://github.com/{owner}/{repo}/releases/latest/download/manifest.json"
            );
        }
    }
    trimmed.to_owned()
}

/// Performs a zero-telemetry check against `feed_url` on the `stable` channel.
#[cfg(test)]
pub(crate) async fn check_for_updates(
    http: &reqwest::Client,
    feed_url: &str,
    current_version: &str,
    active_runs: u32,
    release_key: Option<&str>,
    target: Option<crate::ota_manifest::OtaTarget>,
) -> BistreResult<(UpdateCheckResult, VerifiedManifest)> {
    check_for_updates_on_channel(
        http,
        feed_url,
        current_version,
        "stable",
        active_runs,
        release_key,
        target,
    )
    .await
}

/// Performs a zero-telemetry check against `feed_url` (static JSON manifest + mandatory `.minisig`),
/// applying `channel` (`"stable"` filters out prereleases; `"beta"` accepts them) and enforcing
/// signed manifest expiry (`A-104`).
pub(crate) async fn check_for_updates_on_channel(
    http: &reqwest::Client,
    feed_url: &str,
    current_version: &str,
    channel: &str,
    active_runs: u32,
    release_key: Option<&str>,
    target: Option<crate::ota_manifest::OtaTarget>,
) -> BistreResult<(UpdateCheckResult, VerifiedManifest)> {
    let pk = resolve_release_key(release_key)?;
    let ownership = detect_ownership_mode();
    let normalized = normalize_ota_feed_url(feed_url);
    let trimmed = require_secure_url(&normalized, "invalid_feed_url")?;

    let resp = http
        .get(trimmed)
        .header(reqwest::header::ACCEPT, "application/json")
        .send()
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::OtaCheckFailed, "connect"))?;
    if !resp.status().is_success() {
        return Err(BistreError::with_detail(
            DiagnosticKey::OtaCheckFailed,
            format!("http_{}", resp.status().as_u16()),
        ));
    }
    let manifest_bytes = read_bounded(resp, MAX_OTA_MANIFEST_BYTES, "read_manifest").await?;

    let sig_url = minisig_url_for(trimmed)?;
    let sig_resp = http
        .get(&sig_url)
        .send()
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::OtaCheckFailed, "sig_fetch"))?;
    if !sig_resp.status().is_success() {
        return Err(BistreError::new(DiagnosticKey::CryptoSignatureInvalid));
    }
    let sig_bytes = read_bounded(sig_resp, MAX_OTA_MANIFEST_BYTES, "read_signature").await?;
    let sig_text = String::from_utf8(sig_bytes)
        .map_err(|_| BistreError::new(DiagnosticKey::CryptoSignatureInvalid))?;
    verify_minisign_bytes(pk, &manifest_bytes, &sig_text)?;

    let parsed = crate::ota_manifest::OtaManifestV2::parse(&manifest_bytes)?;
    let now_ms = now_unix_ms();
    parsed.validate_freshness(now_ms, true)?;
    let manifest_json = String::from_utf8(manifest_bytes)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::OtaCheckFailed, "manifest_utf8"))?;
    let asset = parsed.asset_for(target)?.clone();
    let latest_version = parsed.semver.trim().to_owned();
    let update_available =
        is_update_available_for_channel(&latest_version, current_version, channel);
    let sha256_hex = asset.sha256.as_str().to_owned();
    let download_size_bytes = asset.size_bytes.get();

    let verified = VerifiedManifest {
        latest_version: latest_version.clone(),
        track: parsed.track.clone(),
        ownership_mode: ownership.to_owned(),
        download_url: asset.url.clone(),
        sha256_hex: sha256_hex.clone(),
        download_size_bytes,
        manifest_json,
        manifest_sig: sig_text,
    };
    let summary = UpdateCheckResult {
        current_version: current_version.to_owned(),
        latest_version,
        update_available,
        track: parsed.track,
        ownership_mode: ownership.to_owned(),
        signature_verified: true,
        active_runs_blocking: active_runs > 0,
        release_notes: parsed.release_notes,
        download_url: asset.url,
        sha256_hex,
        download_size_bytes,
        checked_at_ms: now_ms,
    };
    Ok((summary, verified))
}

/// Requires public `https://` (or `http://` strictly for loopback test feeds) (`A-079`).
pub(super) fn require_secure_url<'a>(raw: &'a str, detail: &'static str) -> BistreResult<&'a str> {
    let url = raw.trim();
    let parsed = reqwest::Url::parse(url)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::OtaCheckFailed, detail))?;
    crate::http_clients::validate_ota_initial_url(&parsed)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::OtaCheckFailed, detail))?;
    Ok(url)
}

/// Accepts `<64 hex>` or GitHub's `sha256:<64 hex>` digest form; returns lowercase hex.
pub(crate) fn normalize_sha256(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    let hex_part = trimmed
        .strip_prefix("sha256:")
        .or_else(|| trimmed.strip_prefix("SHA256:"))
        .unwrap_or(trimmed);
    (hex_part.len() == 64 && hex_part.bytes().all(|b| b.is_ascii_hexdigit()))
        .then(|| hex_part.to_ascii_lowercase())
}

async fn read_bounded(
    resp: reqwest::Response,
    max: usize,
    detail: &'static str,
) -> BistreResult<Vec<u8>> {
    let err = BistreError::with_detail(DiagnosticKey::OtaCheckFailed, detail);
    crate::http_clients::read_body_capped(resp, max, err.clone(), err).await
}

pub(crate) fn now_unix_ms() -> i64 {
    let Ok(d) = SystemTime::now().duration_since(UNIX_EPOCH) else {
        return 0;
    };
    let Ok(ms) = i64::try_from(d.as_millis()) else {
        return 0;
    };
    ms
}

#[cfg(test)]
#[path = "ota_tests.rs"]
pub(crate) mod tests;
