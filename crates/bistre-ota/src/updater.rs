//! Zero-telemetry Track-A & Track-B Signed OTA Update Client (Spec 10, ADR-0008).
//!
//! Invariants:
//! - Plain HTTPS GET of static `manifest.json` (+ mandatory `.minisig` preserving query strings).
//! - Offline Ed25519 signature verification via `bistre_crypto::verify_minisign_bytes`, signed
//!   manifest expiry, and SHA-256 verification streamed in 64 KiB chunks (256 MiB cap).
//! - Strict `SemVer` 2.0 precedence including prereleases (`semver_util`).
//! - External ownership (Flatpak/Snap/system pkg) and `active_runs > 0` guards apply to ALL tracks.
//! - Signed `manifest_json` + `manifest_sig` are persisted in `staged.json` so `ota_verify`
//!   re-verifies Ed25519 + expiry + FD-pinned SHA-256 before any privileged install.

use bistre_crypto::verify_minisign_bytes;
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, UpdateCheckResult};
use bistre_runtime::errors::err_ota_check;

pub use super::ota_stage::{
    StagedUpdateReceipt, UpdateProgress, stage_update_artifact, stage_update_artifact_with_mode,
    stage_update_artifact_with_progress,
};
pub use super::semver_util::{
    is_same_semver, is_semver_newer, is_update_available_for_channel, minisig_url_for,
    parse_semver_strict,
};
use crate::OtaHttpTransport;

/// Hard cap on a manifest or signature document.
const MAX_OTA_MANIFEST_BYTES: usize = 1024 * 1024;

/// Public Ed25519 Minisign verification key for official Bistre releases (key id `84A60109283936B3`).
pub const OFFICIAL_RELEASE_PUBKEY_B64: &str =
    "RWSzNjkoCQGmhPhmWgUEVRju0AEHELP3evLMpoKRKRvhlpCZAL43T2Yb";

/// A manifest whose minisign signature and expiry verified against the release key.
///
/// Only [`check_for_updates_on_channel`] constructs it (module-private fields, no `Deserialize`),
/// so staging never acts on a URL or digest that did not come from a signed manifest.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VerifiedManifest {
    pub(crate) latest_version: String,
    pub(crate) track: String,
    pub(crate) ownership_mode: String,
    pub(crate) download_url: String,
    pub(crate) sha256_hex: String,
    pub(crate) download_size_bytes: u64,
    pub(crate) manifest_json: String,
    pub(crate) manifest_sig: String,
}

impl VerifiedManifest {
    /// The version this signed manifest offers.
    pub fn latest_version(&self) -> &str {
        &self.latest_version
    }

    /// Download URL from the verified manifest.
    pub fn download_url(&self) -> &str {
        &self.download_url
    }

    /// Raw verified manifest JSON.
    pub fn manifest_json(&self) -> &str {
        &self.manifest_json
    }

    /// Overrides the download URL and expected SHA-256 digest in integration tests.
    #[doc(hidden)]
    pub fn set_download_override(&mut self, download_url: String, sha256_hex: String) {
        self.download_url = download_url;
        self.sha256_hex = sha256_hex;
    }

    /// Returns a copy with an overridden `latest_version` for integration tests.
    #[doc(hidden)]
    #[must_use]
    pub fn with_version(mut self, latest_version: String) -> Self {
        self.latest_version = latest_version;
        self
    }

    /// Returns a copy with an overridden `sha256_hex` for integration tests.
    #[doc(hidden)]
    #[must_use]
    pub fn with_sha256_hex(mut self, sha256_hex: String) -> Self {
        self.sha256_hex = sha256_hex;
        self
    }

    /// Constructs a [`VerifiedManifest`] directly for integration tests exercising staging/verify.
    #[doc(hidden)]
    pub fn from_verified_parts(
        latest_version: String,
        track: String,
        ownership_mode: String,
        download_url: String,
        sha256_hex: String,
        download_size_bytes: u64,
        manifest_json: String,
        manifest_sig: String,
    ) -> Self {
        Self {
            latest_version,
            track,
            ownership_mode,
            download_url,
            sha256_hex,
            download_size_bytes,
            manifest_json,
            manifest_sig,
        }
    }
}

/// Detects whether the current executable is owned by an external package manager (Spec 10).
/// Bistre's own `.deb` and `.rpm` (in `/opt/bistre`) update themselves through the system's
/// password prompt; a Flatpak, a Snap, or another package under `/usr` or `/opt` does not.
pub fn detect_ownership_mode() -> &'static str {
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
pub fn resolve_release_key_with<'a>(
    release_key: Option<&'a str>,
    embedded_default: &'a str,
) -> BistreResult<&'a str> {
    let selected = release_key.unwrap_or(embedded_default).trim();
    if selected.is_empty() {
        return Err(BistreError::new(DiagnosticKey::OtaSigningKeyMissing));
    }
    Ok(selected)
}

pub fn resolve_release_key(release_key: Option<&str>) -> BistreResult<&str> {
    resolve_release_key_with(release_key, OFFICIAL_RELEASE_PUBKEY_B64)
}

pub use bistre_protocol::normalize_ota_feed_url;

/// Performs a zero-telemetry check against `feed_url` on the `stable` channel.
pub async fn check_for_updates(
    http: &dyn OtaHttpTransport,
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
/// signed manifest expiry.
pub async fn check_for_updates_on_channel(
    http: &dyn OtaHttpTransport,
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
    let trimmed = require_secure_url(http, &normalized, "invalid_feed_url")?;

    let manifest_bytes = http
        .fetch_bytes(
            trimmed,
            Some("application/json"),
            MAX_OTA_MANIFEST_BYTES,
            "connect",
            "read_manifest",
            false,
        )
        .await?;

    let sig_url = minisig_url_for(trimmed)?;
    let sig_bytes = http
        .fetch_bytes(
            &sig_url,
            None,
            MAX_OTA_MANIFEST_BYTES,
            "sig_fetch",
            "read_signature",
            true,
        )
        .await?;
    let sig_text = String::from_utf8(sig_bytes)
        .map_err(|_| BistreError::new(DiagnosticKey::CryptoSignatureInvalid))?;
    verify_minisign_bytes(pk, &manifest_bytes, &sig_text)?;

    let parsed = crate::ota_manifest::OtaManifestV2::parse(&manifest_bytes)?;
    let now_ms = bistre_runtime::time::utc_now_unix_ms();
    parsed.validate_freshness(now_ms, true)?;
    let manifest_json =
        String::from_utf8(manifest_bytes).map_err(|_| err_ota_check("manifest_utf8"))?;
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

/// Requires public `https://` (or `http://` strictly for loopback test feeds).
pub(crate) fn require_secure_url<'a>(
    http: &dyn OtaHttpTransport,
    raw: &'a str,
    detail: &'static str,
) -> BistreResult<&'a str> {
    let url = raw.trim();
    let parsed = bistre_protocol::url_parse::Url::parse(url).map_err(|_| err_ota_check(detail))?;
    http.validate_initial_url(&parsed)
        .map_err(|_| err_ota_check(detail))?;
    Ok(url)
}

/// Accepts `<64 hex>` or GitHub's `sha256:<64 hex>` digest form; returns lowercase hex.
pub fn normalize_sha256(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    let hex_part = trimmed
        .strip_prefix("sha256:")
        .or_else(|| trimmed.strip_prefix("SHA256:"))
        .unwrap_or(trimmed);
    (hex_part.len() == 64 && hex_part.bytes().all(|b| b.is_ascii_hexdigit()))
        .then(|| hex_part.to_ascii_lowercase())
}
