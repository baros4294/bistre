//! Confined TOCTOU-free verification of staged OTA artifacts before any install or elevation.
//!
//! Never trusts unsigned `staged.json`: verifies the `0700` staging directory seal, re-verifies
//! the Ed25519 signature over the embedded signed manifest, checks signed expiry & strict `SemVer`
//! monotonicity, opens the payload via `open_confined` (`O_NOFOLLOW`), rejects hardlinks, and
//! hashes directly from the open file descriptor.

use std::fs::File;
use std::io::Read as _;
use std::path::{Path, PathBuf};

use bistre_crypto::fs_confinement::{ConfinedOpen, file_link_count, open_confined};
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

use crate::linux_pkg::sha256_open_file;
use crate::ota_manifest::{OtaManifestV2, OtaTarget};
use crate::semver_util::{is_same_semver, is_semver_newer};
use crate::{StagedUpdateReceipt, normalize_sha256};

pub(super) const RECEIPT_FILE: &str = "staged.json";
const MAX_RECEIPT_BYTES: usize = 2 * 1024 * 1024;

pub(super) fn staging_dir(data_dir: &Path) -> PathBuf {
    data_dir.join("ota_staging")
}

pub(super) fn integrity(detail: &'static str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::OtaIntegrityFailed, detail)
}

pub(super) fn io_error(detail: &'static str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::InternalError, detail)
}

fn applies(receipt: &StagedUpdateReceipt, running: &str) -> bool {
    is_semver_newer(&receipt.version, running)
        || (receipt.reinstall && is_same_semver(&receipt.version, running))
}

/// Verifies `dir` is a real directory (never a symlink) and on Unix is owned by the current UID
/// with zero group/other permissions (`0o700`).
fn verify_staging_dir_seal(dir: &Path) -> BistreResult<()> {
    let meta = std::fs::symlink_metadata(dir).map_err(|_| integrity("ota_staging_missing"))?;
    if meta.is_symlink() || !meta.is_dir() {
        return Err(integrity("ota_staging_unsealed"));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _};
        if meta.uid() != bistre_crypto::pipe_identity::current_uid() {
            return Err(integrity("ota_staging_wrong_owner"));
        }
        if (meta.permissions().mode() & 0o077) != 0 {
            return Err(integrity("ota_staging_unsealed"));
        }
    }
    Ok(())
}

fn read_confined_receipt(dir: &Path) -> BistreResult<Option<StagedUpdateReceipt>> {
    let mut file = match open_confined(dir, Path::new(RECEIPT_FILE), ConfinedOpen::Read) {
        Ok((file, _)) => file,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(_) => return Err(io_error("ota_receipt_read")),
    };
    let mut buf = Vec::new();
    let mut limited = file.by_ref().take(
        u64::try_from(MAX_RECEIPT_BYTES)
            .unwrap_or(u64::MAX)
            .saturating_add(1),
    );
    limited
        .read_to_end(&mut buf)
        .map_err(|_| io_error("ota_receipt_read"))?;
    if buf.len() > MAX_RECEIPT_BYTES {
        return Err(integrity("ota_receipt_invalid"));
    }
    let text = std::str::from_utf8(&buf).map_err(|_| integrity("ota_receipt_invalid"))?;
    let receipt: StagedUpdateReceipt =
        serde_json::from_str(text).map_err(|_| integrity("ota_receipt_invalid"))?;
    Ok(Some(receipt))
}

/// The staged update that still installs over `running`, if any.
pub fn pending_staged_update(
    data_dir: &Path,
    running: &str,
) -> BistreResult<Option<StagedUpdateReceipt>> {
    let dir = staging_dir(data_dir);
    if std::fs::symlink_metadata(&dir).is_err() {
        return Ok(None);
    }
    let Some(receipt) = read_confined_receipt(&dir)? else {
        return Ok(None);
    };
    Ok(applies(&receipt, running).then_some(receipt))
}

pub(super) struct VerifiedStagedArtifact {
    pub(super) receipt: StagedUpdateReceipt,
    #[cfg(any(windows, target_os = "android", test))]
    pub(super) canon_payload: PathBuf,
    pub(super) file: File,
    #[cfg(any(not(windows), test))]
    pub(super) expected_sha: String,
    #[cfg(not(any(windows, target_os = "android")))]
    pub(super) expected_size: u64,
}

/// Re-verifies the Ed25519 signature, manifest expiry, `SemVer` monotonicity, staging directory seal,
/// and FD-pinned payload SHA-256 + size before any install action.
pub(super) fn verify_staged_artifact(
    data_dir: &Path,
    running: &str,
    release_pubkey: &str,
    target: Option<OtaTarget>,
) -> BistreResult<VerifiedStagedArtifact> {
    let dir = staging_dir(data_dir);
    verify_staging_dir_seal(&dir)?;
    let receipt =
        pending_staged_update(data_dir, running)?.ok_or_else(|| integrity("ota_nothing_staged"))?;
    if receipt.manifest_json.trim().is_empty() || receipt.manifest_sig.trim().is_empty() {
        return Err(BistreError::with_detail(
            DiagnosticKey::CryptoSignatureInvalid,
            "ota_receipt_unsigned",
        ));
    }
    bistre_crypto::verify_minisign_bytes(
        release_pubkey,
        receipt.manifest_json.as_bytes(),
        &receipt.manifest_sig,
    )?;
    let manifest = OtaManifestV2::parse(receipt.manifest_json.as_bytes())?;
    manifest.validate_freshness(bistre_runtime::time::utc_now_unix_ms(), true)?;
    if !is_same_semver(&manifest.semver, &receipt.version) {
        return Err(integrity("ota_manifest_version_mismatch"));
    }
    let asset = manifest.asset_for(target)?;
    if asset.size_bytes.get() > super::ota_stage::MAX_OTA_PAYLOAD_BYTES {
        return Err(integrity("ota_payload_too_large"));
    }
    let expected =
        normalize_sha256(&receipt.sha256).ok_or_else(|| integrity("ota_sha256_missing"))?;
    if expected != asset.sha256.as_str() {
        return Err(integrity("ota_manifest_digest_mismatch"));
    }

    let (mut file, canon_payload) =
        open_verified_payload_fd(&dir, Path::new(&receipt.payload_path))?;
    let meta_size = file
        .metadata()
        .map_err(|_| io_error("ota_payload_read"))?
        .len();
    if meta_size != asset.size_bytes.get() {
        return Err(integrity("ota_payload_changed"));
    }
    let (actual_sha, actual_size) = sha256_open_file(&mut file)?;
    if actual_sha != expected || actual_size != asset.size_bytes.get() {
        return Err(integrity("ota_payload_changed"));
    }
    #[cfg(not(any(windows, target_os = "android", test)))]
    drop(canon_payload);
    Ok(VerifiedStagedArtifact {
        receipt,
        #[cfg(any(windows, target_os = "android", test))]
        canon_payload,
        file,
        #[cfg(any(not(windows), test))]
        expected_sha: expected,
        #[cfg(not(any(windows, target_os = "android")))]
        expected_size: asset.size_bytes.get(),
    })
}

fn open_verified_payload_fd(dir: &Path, payload: &Path) -> BistreResult<(File, PathBuf)> {
    let canon_dir =
        std::fs::canonicalize(dir).map_err(|_| integrity("ota_payload_outside_staging"))?;
    let meta = std::fs::symlink_metadata(payload).map_err(|_| integrity("ota_payload_missing"))?;
    if meta.is_symlink() || !meta.is_file() {
        return Err(integrity("ota_payload_outside_staging"));
    }
    let canon_payload =
        std::fs::canonicalize(payload).map_err(|_| integrity("ota_payload_missing"))?;
    let rel_payload = canon_payload
        .strip_prefix(&canon_dir)
        .map_err(|_| integrity("ota_payload_outside_staging"))?;
    let (file, _) = open_confined(dir, rel_payload, ConfinedOpen::Read)
        .map_err(|_| integrity("ota_payload_outside_staging"))?;
    let handle_meta = file.metadata().map_err(|_| io_error("ota_payload_read"))?;
    if !handle_meta.is_file() {
        return Err(integrity("ota_payload_outside_staging"));
    }
    match file_link_count(&file) {
        Ok(1) => {}
        _ => return Err(integrity("ota_payload_hardlink")),
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt as _;
        if handle_meta.uid() != bistre_crypto::pipe_identity::current_uid() {
            return Err(integrity("ota_payload_wrong_owner"));
        }
    }
    Ok((file, canon_payload))
}
