//! Release-side OTA manifest v2 builder (`src/bin/ota_manifest.rs build`).

use std::collections::BTreeMap;
use std::num::NonZeroU64;
use std::path::Path;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

use super::parse::validate_asset_url;
use super::{
    DEFAULT_MANIFEST_TTL_MS, MANIFEST_FORMAT, OtaAsset, OtaManifestV2, OtaTarget, Sha256Hex,
};

/// Hashes a file in 64 KiB chunks: `(sha256 hex, size)`.
fn hash_file(path: &Path) -> BistreResult<(String, u64)> {
    bistre_crypto::sha256_file(path).map_err(|err| {
        let detail = if err.kind() == std::io::ErrorKind::NotFound {
            "asset_missing"
        } else {
            "asset_read"
        };
        BistreError::with_detail(DiagnosticKey::OtaCheckFailed, detail)
    })
}

fn is_valid_repo_slug(repo: &str) -> bool {
    let Some((owner, name)) = repo.split_once('/') else {
        return false;
    };
    if owner.is_empty()
        || name.is_empty()
        || name.contains('/')
        || owner == "."
        || owner == ".."
        || name == "."
        || name == ".."
    {
        return false;
    }
    let ok = |s: &str| {
        s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'))
    };
    ok(owner) && ok(name)
}

/// Release side (`src/bin/ota_manifest.rs build`): the manifest for the files in `dist`,
/// with URLs pinned to `https://github.com/<repo>/releases/download/<tag>/<file>`. Only
/// installable files are listed (the SBOM and system packages are not). Every target must be
/// present, so a release can never silently drop a platform.
///
/// `built_version` is the version the released binaries report (`CORE_VERSION` from
/// `Cargo.toml`). A tag that differs is refused: the installed app would still report the
/// old version and offer the same update again after every install.
pub(crate) fn build_release_manifest(
    dist: &Path,
    tag: &str,
    built_version: &str,
    repo: &str,
    release_notes: &str,
) -> BistreResult<OtaManifestV2> {
    if !is_valid_repo_slug(repo) {
        return Err(BistreError::with_detail(
            DiagnosticKey::OtaCheckFailed,
            "invalid_repo_slug",
        ));
    }
    let semver = tag.strip_prefix('v').unwrap_or(tag).to_owned();
    if semver != built_version || crate::ota::semver_util::parse_semver_strict(&semver).is_none() {
        return Err(BistreError::with_detail(
            DiagnosticKey::OtaCheckFailed,
            "tag_version_mismatch",
        ));
    }
    let mut targets = BTreeMap::new();
    for target in OtaTarget::ALL {
        let name = target.asset_file_name(tag);
        let (sha256, size) = hash_file(&dist.join(&name))?;
        let size_bytes = NonZeroU64::new(size).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::OtaCheckFailed, "asset_empty")
        })?;
        let url = format!("https://github.com/{repo}/releases/download/{tag}/{name}");
        validate_asset_url(&url)?;
        targets.insert(
            target,
            OtaAsset {
                url,
                sha256: Sha256Hex::try_from(sha256)
                    .map_err(|_| BistreError::new(DiagnosticKey::InternalError))?,
                size_bytes,
            },
        );
    }
    let expires_at_unix_ms =
        Some(crate::turn_context::utc_now_unix_ms().saturating_add(DEFAULT_MANIFEST_TTL_MS));
    Ok(OtaManifestV2 {
        format: MANIFEST_FORMAT,
        semver,
        track: "track_b".to_owned(),
        release_notes: release_notes.to_owned(),
        expires_at_unix_ms,
        targets,
    })
}
