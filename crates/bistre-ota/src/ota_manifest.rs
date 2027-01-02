//! OTA manifest v2 (Spec 10): one typed shape, written by the release builder
//! (`src/bin/ota_manifest.rs`) and read by the app with the same types, so the two can never
//! drift. Every digest is 64 hex characters, every size is non-zero, every asset URL is
//! public HTTPS without path traversal, and each platform names the file it can install.

mod parse;
#[cfg(any(feature = "release-cli", test))]
mod release_build;
mod target;

use std::collections::BTreeMap;
use std::num::NonZeroU64;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use serde::Serialize;

#[cfg(test)]
pub(crate) use parse::{validate_asset_url, validate_asset_url_with_hosts};
#[cfg(any(feature = "release-cli", test))]
pub(crate) use release_build::build_release_manifest;
pub(crate) use target::LINUX_PACKAGE_DIR;
pub use target::OtaTarget;

/// The sole permanent OTA manifest format this build reads and writes (locked at v1).
pub(crate) const MANIFEST_FORMAT: u32 = 1;
/// Default signed manifest validity window (`90` days) emitted by release builds.
#[cfg(any(feature = "release-cli", test))]
pub(crate) const DEFAULT_MANIFEST_TTL_MS: i64 = 90 * 86_400_000;

/// A SHA-256 digest: exactly 64 lowercase hex characters.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Sha256Hex(String);

impl Sha256Hex {
    pub(crate) fn as_str(&self) -> &str {
        &self.0
    }
}

impl TryFrom<String> for Sha256Hex {
    type Error = &'static str;
    fn try_from(raw: String) -> Result<Self, Self::Error> {
        if raw.len() == 64 && raw.bytes().all(|b| b.is_ascii_hexdigit()) {
            Ok(Self(raw.to_ascii_lowercase()))
        } else {
            Err("sha256 must be 64 hex characters")
        }
    }
}

impl From<Sha256Hex> for String {
    fn from(value: Sha256Hex) -> Self {
        value.0
    }
}

/// One installable file of a release. Unknown additive fields from newer releases are ignored.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct OtaAsset {
    pub(crate) url: String,
    pub(crate) sha256: Sha256Hex,
    pub(crate) size_bytes: NonZeroU64,
}

/// The signed release manifest. Unknown additive fields from newer releases are ignored while
/// explicit `format`, strict semver, HTTPS URLs, and signed expiry checks remain fail-closed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct OtaManifestV2 {
    pub(crate) format: u32,
    pub(crate) semver: String,
    pub(crate) track: String,
    pub(crate) release_notes: String,
    /// Signed expiry timestamp (Unix milliseconds, or RFC 3339 UTC via `expires_at` alias).
    pub(crate) expires_at_unix_ms: Option<i64>,
    /// A target this build does not know is skipped, so a later release may add one.
    pub(crate) targets: BTreeMap<OtaTarget, OtaAsset>,
}

#[derive(Serialize)]
struct SerializedOtaAsset<'a> {
    url: &'a str,
    sha256: &'a str,
    size_bytes: u64,
}

#[derive(Serialize)]
struct SerializedOtaManifest<'a> {
    format: u32,
    semver: &'a str,
    track: &'a str,
    release_notes: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    expires_at_unix_ms: Option<i64>,
    targets: BTreeMap<&'static str, SerializedOtaAsset<'a>>,
}

impl Serialize for OtaManifestV2 {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let targets = self
            .targets
            .iter()
            .map(|(target, asset)| {
                (
                    target.name(),
                    SerializedOtaAsset {
                        url: &asset.url,
                        sha256: asset.sha256.as_str(),
                        size_bytes: asset.size_bytes.get(),
                    },
                )
            })
            .collect();
        SerializedOtaManifest {
            format: self.format,
            semver: &self.semver,
            track: &self.track,
            release_notes: &self.release_notes,
            expires_at_unix_ms: self.expires_at_unix_ms,
            targets,
        }
        .serialize(serializer)
    }
}

impl OtaManifestV2 {
    /// Parses manifest bytes (after their signature verified). Another `format` is
    /// `diag.ota.manifest_unsupported`; anything malformed is `diag.ota.check_failed`.
    pub(crate) fn parse(bytes: &[u8]) -> BistreResult<Self> {
        parse::parse_manifest_bytes(bytes)
    }

    /// Verifies the detached Ed25519 minisign signature, parses the manifest, and enforces
    /// signed expiry freshness against `now_unix_ms`.
    #[cfg(test)]
    pub(crate) fn parse_verified(
        bytes: &[u8],
        signature_text: &str,
        release_pubkey_b64: &str,
        now_unix_ms: i64,
    ) -> BistreResult<Self> {
        if signature_text.trim().is_empty() || release_pubkey_b64.trim().is_empty() {
            return Err(BistreError::with_detail(
                DiagnosticKey::CryptoSignatureInvalid,
                "ota_signature_missing",
            ));
        }
        bistre_crypto::verify_minisign_bytes(release_pubkey_b64, bytes, signature_text)?;
        let manifest = Self::parse(bytes)?;
        manifest.validate_freshness(now_unix_ms, true)?;
        Ok(manifest)
    }

    /// Fails closed when the signed manifest has expired (or omits expiry when `require_expiry`
    /// is true).
    pub(crate) fn validate_freshness(
        &self,
        now_unix_ms: i64,
        require_expiry: bool,
    ) -> BistreResult<()> {
        if now_unix_ms <= 0 {
            return Err(BistreError::with_detail(
                DiagnosticKey::OtaIntegrityFailed,
                "ota_clock_invalid",
            ));
        }
        match self.expires_at_unix_ms {
            Some(exp) if exp <= 0 || now_unix_ms >= exp => Err(BistreError::with_detail(
                DiagnosticKey::OtaIntegrityFailed,
                "ota_manifest_expired",
            )),
            None if require_expiry => Err(BistreError::with_detail(
                DiagnosticKey::OtaIntegrityFailed,
                "ota_manifest_expiry_missing",
            )),
            Some(_) | None => Ok(()),
        }
    }

    /// Enforces strict `SemVer` 2.0 upgrade monotonicity from `current_version`.
    /// Rejects malformed current versions and downgrades (and same-version unless `allow_reinstall`).
    #[cfg(test)]
    pub(crate) fn validate_upgrade_from(
        &self,
        current_version: &str,
        allow_reinstall: bool,
    ) -> BistreResult<()> {
        if crate::semver_util::parse_semver_strict(current_version).is_none() {
            return Err(BistreError::with_detail(
                DiagnosticKey::OtaIntegrityFailed,
                "ota_current_version_invalid",
            ));
        }
        let newer = crate::semver_util::is_semver_newer(&self.semver, current_version);
        let same =
            allow_reinstall && crate::semver_util::is_same_semver(&self.semver, current_version);
        if !newer && !same {
            return Err(BistreError::with_detail(
                DiagnosticKey::OtaIntegrityFailed,
                "ota_version_downgrade",
            ));
        }
        Ok(())
    }

    /// The asset for `target`, or `diag.ota.no_asset_for_platform`.
    pub(crate) fn asset_for(&self, target: Option<OtaTarget>) -> BistreResult<&OtaAsset> {
        target
            .and_then(|t| self.targets.get(&t))
            .ok_or_else(|| BistreError::new(DiagnosticKey::OtaNoAssetForPlatform))
    }
}

#[cfg(test)]
#[path = "ota_manifest_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "ota_manifest_proptest.rs"]
mod ota_manifest_proptest;
