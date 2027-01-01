//! Pre-sign and post-sign OTA release manifest verification (`ota_manifest verify-*`).

use bistre_protocol::ThinDeserialize;
use std::collections::BTreeMap;
use std::path::Path;
use std::time::Duration;

use bistre_protocol::{read_bounded_bytes, read_bounded_to_string};
use serde::Deserialize;
use serde::de::{IgnoredAny, MapAccess, Visitor};
use serde_json::value::RawValue;

use super::ota_manifest::{MANIFEST_FORMAT, OtaManifestV2, OtaTarget};
use super::updater::OFFICIAL_RELEASE_PUBKEY_B64;

/// Maximum size for `manifest.json` or `manifest.json.minisig` (1 MiB).
const MAX_MANIFEST_BYTES: usize = 1024 * 1024;
/// Maximum size for `CycloneDX` SBOM JSON or checksum files (32 MiB).
const MAX_SBOM_BYTES: usize = 32 * 1024 * 1024;

/// Required `CycloneDX` SBOM artifact suffixes (parity with `release.yml` `sbom-cyclonedx`).
pub(crate) const REQUIRED_SBOM_SUFFIXES: [&str; 3] = [
    "engine-ipc.cdx.json",
    "engine-android.cdx.json",
    "daemon.cdx.json",
];

/// Filename of the SHA-256 checksum manifest for `CycloneDX` SBOMs.
pub(crate) const SBOM_CHECKSUMS_FILENAME: &str = "sha256sums-sbom.txt";

/// Returns the expected `CycloneDX` SBOM filenames for `tag`.
pub(crate) fn expected_sbom_filenames(tag: &str) -> [String; 3] {
    REQUIRED_SBOM_SUFFIXES.map(|suffix| format!("bistre-{tag}-{suffix}"))
}

/// Returns the pinned GitHub Release download URL for `target` at `repo`/`tag`.
pub(crate) fn expected_asset_url(repo: &str, tag: &str, target: OtaTarget) -> String {
    let fname = target.asset_file_name(tag);
    format!("https://github.com/{repo}/releases/download/{tag}/{fname}")
}

/// Parses one `sha256sum` line (`<64-hex>  [*]<path>`) into `(basename, lowercase_hex)`.
pub(crate) fn parse_checksum_line(raw: &str) -> Option<(String, String)> {
    let stripped = raw.trim();
    let split_idx = stripped.find(char::is_whitespace)?;
    let (digest, rest) = stripped.split_at_checked(split_idx)?;
    if digest.len() != 64 || !digest.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let path_part = rest.trim_start();
    let clean_path = path_part.strip_prefix('*').unwrap_or(path_part).trim();
    if clean_path.is_empty() {
        return None;
    }
    let file_name = clean_path.rsplit(['/', '\\']).next().unwrap_or(clean_path);
    if file_name.is_empty() {
        return None;
    }
    Some((file_name.to_owned(), digest.to_ascii_lowercase()))
}

fn is_valid_repo_slug(repo: &str) -> bool {
    let Some((owner, name)) = repo.split_once('/') else {
        return false;
    };
    if owner.is_empty() || name.is_empty() || name.contains('/') {
        return false;
    }
    let ok = |s: &str| {
        s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'))
    };
    ok(owner) && ok(name)
}

#[derive(ThinDeserialize)]
#[thin_serde(deny_unknown_fields)]
struct StrictManifestJson<'a> {
    #[thin_serde(default)]
    format: Option<u64>,
    #[thin_serde(default, rename = "semver")]
    _semver: Option<IgnoredAny>,
    #[thin_serde(default, rename = "track")]
    _track: Option<IgnoredAny>,
    #[thin_serde(default, rename = "release_notes")]
    _release_notes: Option<IgnoredAny>,
    #[thin_serde(default)]
    expires_at_unix_ms: Option<i64>,
    #[thin_serde(default, borrow)]
    targets: Option<&'a RawValue>,
}

#[derive(ThinDeserialize)]
#[thin_serde(deny_unknown_fields)]
struct StrictAssetJson {
    #[thin_serde(default, rename = "url")]
    _url: Option<IgnoredAny>,
    #[thin_serde(default, rename = "sha256")]
    _sha256: Option<IgnoredAny>,
    #[thin_serde(default, rename = "size_bytes")]
    _size_bytes: Option<IgnoredAny>,
}

#[derive(ThinDeserialize)]
#[thin_serde(deny_unknown_fields)]
struct StrictTargetsJson {
    #[thin_serde(rename = "windows-x64")]
    _windows_x64: StrictAssetJson,
    #[thin_serde(rename = "linux-x64")]
    _linux_x64: StrictAssetJson,
    #[thin_serde(rename = "linux-x64-deb")]
    _linux_x64_deb: StrictAssetJson,
    #[thin_serde(rename = "linux-x64-rpm")]
    _linux_x64_rpm: StrictAssetJson,
    #[thin_serde(rename = "android-arm64")]
    _android_arm64: StrictAssetJson,
}

struct JsonObjectRoot;

impl<'de> Deserialize<'de> for JsonObjectRoot {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ObjectRootVisitor;

        impl<'de> Visitor<'de> for ObjectRootVisitor {
            type Value = JsonObjectRoot;

            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a JSON object")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(JsonObjectRoot)
            }
        }

        deserializer.deserialize_map(ObjectRootVisitor)
    }
}

fn validate_strict_manifest_json(raw_text: &str, now_ms: i64) -> Result<(), String> {
    let parsed: StrictManifestJson<'_> = serde_json::from_str(raw_text).map_err(|err| {
        let msg = err.to_string();
        if msg.contains("unknown field") {
            format!("manifest.json contains unknown top-level field: {msg}")
        } else {
            format!("failed to parse manifest JSON: {msg}")
        }
    })?;
    if parsed.format != Some(u64::from(MANIFEST_FORMAT)) {
        return Err(format!("manifest.json format must be {MANIFEST_FORMAT}"));
    }
    if parsed.expires_at_unix_ms.is_none_or(|exp| exp <= now_ms) {
        return Err(format!(
            "manifest.json expires_at_unix_ms must be a future Unix ms timestamp, got {:?}",
            parsed.expires_at_unix_ms
        ));
    }
    let Some(targets_raw) = parsed.targets else {
        return Err("manifest.json missing targets map".to_owned());
    };
    validate_strict_targets_json(targets_raw.get())
}

fn validate_strict_targets_json(targets_raw: &str) -> Result<(), String> {
    serde_json::from_str::<StrictTargetsJson>(targets_raw)
        .map(|_| ())
        .map_err(|err| format!("manifest.json invalid targets map: {err}"))
}

/// Validates `CycloneDX` SBOM artifacts and `sha256sums-sbom.txt` in `dist_dir`.
pub(crate) fn verify_sbom_artifacts(dist_dir: &Path, tag: &str) -> Result<usize, String> {
    let expected = expected_sbom_filenames(tag);
    let mut actual_digests = BTreeMap::new();
    for fname in &expected {
        let fpath = dist_dir.join(fname);
        if !std::fs::metadata(&fpath).is_ok_and(|m| m.is_file()) {
            return Err(format!(
                "required CycloneDX SBOM missing from dist/: {fname}"
            ));
        }
        let text = read_bounded_to_string(&fpath, MAX_SBOM_BYTES)
            .map_err(|err| format!("failed to read CycloneDX SBOM {fname}: {err}"))?;
        serde_json::from_str::<JsonObjectRoot>(&text).map_err(|err| {
            if err.is_data() {
                format!("CycloneDX SBOM root must be a JSON object: {fname}")
            } else {
                format!("invalid CycloneDX SBOM JSON at {fname}: {err}")
            }
        })?;
        let (actual_sha, actual_size) = bistre_crypto::sha256_file(&fpath)
            .map_err(|err| format!("failed to hash CycloneDX SBOM {fname}: {err}"))?;
        if actual_size == 0 {
            return Err(format!("CycloneDX SBOM is empty: {fname}"));
        }
        actual_digests.insert(fname.clone(), actual_sha);
    }

    let sums_path = dist_dir.join(SBOM_CHECKSUMS_FILENAME);
    if !std::fs::metadata(&sums_path).is_ok_and(|m| m.is_file()) {
        return Err(format!(
            "required SBOM checksum list missing from dist/: {SBOM_CHECKSUMS_FILENAME}"
        ));
    }
    let sums_text = read_bounded_to_string(&sums_path, MAX_MANIFEST_BYTES)
        .map_err(|err| format!("failed to read {SBOM_CHECKSUMS_FILENAME}: {err}"))?;
    let mut recorded = BTreeMap::new();
    for raw_line in sums_text.lines() {
        let stripped = raw_line.trim();
        if stripped.is_empty() {
            continue;
        }
        let Some((fname, digest)) = parse_checksum_line(stripped) else {
            return Err(format!(
                "malformed line in {SBOM_CHECKSUMS_FILENAME}: {stripped:?}"
            ));
        };
        recorded.insert(fname, digest);
    }

    for (fname, actual_sha) in &actual_digests {
        let Some(expected_sha) = recorded.get(fname) else {
            return Err(format!(
                "{SBOM_CHECKSUMS_FILENAME} is missing SHA-256 entry for {fname}"
            ));
        };
        if expected_sha != actual_sha {
            return Err(format!(
                "SBOM sha256 mismatch for {fname}: {actual_sha} != {expected_sha}"
            ));
        }
    }
    Ok(actual_digests.len())
}

fn verify_target_assets(
    manifest: &OtaManifestV2,
    dist_dir: &Path,
    clean_tag: &str,
    clean_repo: &str,
) -> Result<(), String> {
    for target in OtaTarget::ALL {
        let asset = manifest
            .targets
            .get(&target)
            .ok_or_else(|| format!("manifest.json missing required target: {}", target.name()))?;
        let expected_file = target.asset_file_name(clean_tag);
        let expected_url = expected_asset_url(clean_repo, clean_tag, target);
        if asset.url != expected_url {
            return Err(format!(
                "target {:?} url {:?} does not match pinned release URL {expected_url:?}",
                target.name(),
                asset.url
            ));
        }
        let fpath = dist_dir.join(&expected_file);
        if !std::fs::metadata(&fpath).is_ok_and(|m| m.is_file()) {
            return Err(format!(
                "manifest asset missing for {}: {expected_file}",
                target.name()
            ));
        }
        let (actual_sha, actual_size) = bistre_crypto::sha256_file(&fpath)
            .map_err(|err| format!("failed to hash {expected_file}: {err}"))?;
        if actual_sha != asset.sha256.as_str() {
            return Err(format!(
                "sha256 mismatch for {expected_file}: {actual_sha} != {}",
                asset.sha256.as_str()
            ));
        }
        if actual_size != asset.size_bytes.get() {
            return Err(format!(
                "size mismatch for {expected_file}: {actual_size} != {}",
                asset.size_bytes.get()
            ));
        }
    }
    Ok(())
}

/// Validates an unsigned `manifest.json` against `OtaManifestV2`, `dist/`, and `CycloneDX` SBOMs.
pub(crate) fn verify_pre_sign(
    manifest_path: &Path,
    dist_dir: &Path,
    tag: &str,
    repo: &str,
    now_ms: i64,
) -> Result<String, String> {
    let clean_tag = tag.trim();
    if clean_tag.is_empty() || clean_tag == "dry-run" {
        return Err(format!(
            "release tag must be a valid release tag, got {tag:?}"
        ));
    }
    let clean_repo = repo.trim();
    if !is_valid_repo_slug(clean_repo) {
        return Err(format!("repository must match owner/repo, got {repo:?}"));
    }
    let bytes = read_bounded_bytes(manifest_path, MAX_MANIFEST_BYTES).map_err(|err| {
        format!(
            "manifest file unreadable at {}: {err}",
            manifest_path.display()
        )
    })?;
    let raw_text =
        std::str::from_utf8(&bytes).map_err(|err| format!("manifest is not valid UTF-8: {err}"))?;
    validate_strict_manifest_json(raw_text, now_ms)?;

    let manifest = OtaManifestV2::parse(&bytes)
        .map_err(|err| format!("manifest failed OtaManifestV2::parse: {err}"))?;
    let expected_semver = clean_tag.strip_prefix('v').unwrap_or(clean_tag);
    if manifest.semver != expected_semver {
        return Err(format!(
            "manifest.json semver {:?} does not match RELEASE_TAG {clean_tag:?}",
            manifest.semver
        ));
    }
    if manifest.track.trim().is_empty() {
        return Err("manifest.json missing non-empty track".to_owned());
    }
    if manifest.release_notes.trim().is_empty() {
        return Err("manifest.json missing non-empty release_notes".to_owned());
    }
    manifest
        .validate_freshness(now_ms, true)
        .map_err(|err| format!("manifest failed freshness check: {err}"))?;

    verify_target_assets(&manifest, dist_dir, clean_tag, clean_repo)?;
    let sbom_count = verify_sbom_artifacts(dist_dir, clean_tag)?;
    Ok(format!(
        "Pre-sign verified {} ({} target asset digest(s) and {sbom_count} CycloneDX SBOM(s) pinned to {clean_repo}@{clean_tag}).",
        manifest_path.display(),
        manifest.targets.len()
    ))
}

#[expect(
    clippy::disallowed_methods,
    reason = "release CLI minisign cross-check runs in bistre-ota below bistre-core with explicit CREATE_NO_WINDOW and 30s timeout"
)]
fn cross_check_minisign_bin(
    minisign_bin: &Path,
    pubkey_b64: &str,
    manifest_path: &Path,
    signature_path: &Path,
) -> Result<(), String> {
    if !std::fs::metadata(minisign_bin).is_ok_and(|m| m.is_file()) {
        return Err(format!(
            "minisign binary is missing or not a file: {}",
            minisign_bin.display()
        ));
    }
    let mut cmd = tokio::process::Command::new(minisign_bin);
    cmd.args(["-V", "-P", pubkey_b64, "-m"])
        .arg(manifest_path)
        .arg("-x")
        .arg(signature_path);
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt as _;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|err| format!("failed to create runtime for minisign cross-check: {err}"))?;
    let out = rt
        .block_on(async {
            tokio::time::timeout(Duration::from_secs(30), cmd.output())
                .await
                .map_err(|_| "timed out after 30s".to_owned())?
                .map_err(|err| err.to_string())
        })
        .map_err(|err| format!("minisign cross-check execution failed: {err}"))?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr);
        let stdout = String::from_utf8_lossy(&out.stdout);
        let detail = if stderr.trim().is_empty() {
            stdout.trim()
        } else {
            stderr.trim()
        };
        let code = out
            .status
            .code()
            .map_or_else(|| "signal".to_owned(), |c| c.to_string());
        return Err(format!(
            "minisign verification failed for {} (exit {code}){}",
            signature_path.display(),
            if detail.is_empty() {
                String::new()
            } else {
                format!(": {detail}")
            }
        ));
    }
    Ok(())
}

/// Verifies `manifest.json.minisig` directly against `pubkey_b64` (defaulting to
/// `OFFICIAL_RELEASE_PUBKEY_B64`) via `bistre_crypto::verify_minisign_bytes`, and optionally
/// cross-checks with the checksum-pinned `minisign` binary.
pub(crate) fn verify_post_sign(
    manifest_path: &Path,
    signature_path: &Path,
    pubkey_b64: &str,
    minisign_bin: Option<&Path>,
) -> Result<String, String> {
    let manifest_bytes = read_bounded_bytes(manifest_path, MAX_MANIFEST_BYTES).map_err(|err| {
        format!(
            "signed manifest unreadable at {}: {err}",
            manifest_path.display()
        )
    })?;
    let sig_text = read_bounded_to_string(signature_path, MAX_MANIFEST_BYTES).map_err(|err| {
        format!(
            "minisign signature unreadable at {}: {err}",
            signature_path.display()
        )
    })?;
    let key = if pubkey_b64.trim().is_empty() {
        OFFICIAL_RELEASE_PUBKEY_B64
    } else {
        pubkey_b64.trim()
    };
    bistre_crypto::verify_minisign_bytes(key, &manifest_bytes, &sig_text)
        .map_err(|err| format!("Ed25519 minisign verification failed: {err}"))?;
    if let Some(bin) = minisign_bin {
        cross_check_minisign_bin(bin, key, manifest_path, signature_path)?;
    }
    Ok(format!(
        "Post-sign verified {} against OFFICIAL_RELEASE_PUBKEY_B64.",
        signature_path.display()
    ))
}
