//! Confined workspace file I/O, blob digest verification, and single-file restore helpers.

use std::collections::HashMap;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};

use bistre_crypto::fs_confinement::unlink_confined_file;
use bistre_protocol::{BistreError, BistreResult, CheckpointMetadata, DiagnosticKey};
use bistre_storage::StorageHandle;
use cap_std::fs::Dir;

use super::plan::has_external_conflict;
use crate::fs_tools::ABSENT_FILE_DIGEST;
use crate::tools::dispatch::{MAX_READ_FILE_BYTES, bytes_blake3};
use crate::tools::secret_paths::{
    atomic_write_in_workspace, is_forbidden_secret_path, read_workspace_file_confined,
    verify_no_reparse_ancestors,
};

pub(super) fn cached_root_dir<'a>(
    dirs: &'a mut HashMap<PathBuf, Dir>,
    root: &Path,
) -> BistreResult<&'a Dir> {
    if !dirs.contains_key(root) {
        let dir = crate::fs_tools::open_root(root)?;
        dirs.insert(root.to_path_buf(), dir);
    }
    dirs.get(root)
        .ok_or_else(|| crate::tool_spill::err_not_found("workspace_open"))
}

pub(super) fn read_disk_state(
    workspace_root: &Path,
    rel_path: &str,
) -> BistreResult<(Option<Vec<u8>>, String)> {
    if is_forbidden_secret_path(rel_path) {
        return Err(crate::tool_spill::err_tier("tier3_secret_path_blocked"));
    }
    match read_workspace_file_confined(
        workspace_root,
        rel_path,
        MAX_READ_FILE_BYTES,
        "rewind_file_gone",
    ) {
        Ok(bytes) => {
            let digest = bytes_blake3(&bytes);
            Ok((Some(bytes), digest))
        }
        Err(e) if e.key == DiagnosticKey::StorageNotFound => {
            Ok((None, ABSENT_FILE_DIGEST.to_owned()))
        }
        Err(e) => Err(e),
    }
}

/// Loads the checkpoint pre-image blob and verifies its BLAKE3 digest against `before_blake3`.
pub(super) fn load_target_bytes(
    storage: &StorageHandle,
    earliest: &CheckpointMetadata,
) -> BistreResult<Vec<u8>> {
    if earliest.before_blake3 == ABSENT_FILE_DIGEST {
        return Ok(Vec::new());
    }
    if bistre_storage::fail_point_hit!("rewind_missing_target_blob") {
        return Err(BistreError::new(DiagnosticKey::StorageNotFound));
    }
    let blob = storage
        .get_checkpoint_blob(&earliest.id)?
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
    if bytes_blake3(&blob) != earliest.before_blake3 {
        return Err(crate::tool_spill::err_internal("rewind_blob_corrupted"));
    }
    Ok(blob)
}

pub(super) fn unlink_confined_checked(
    workspace_root: &Path,
    rel_path: &str,
    fallback_detail: &'static str,
) -> BistreResult<()> {
    match unlink_confined_file(workspace_root, Path::new(rel_path)) {
        Ok(()) => Ok(()),
        Err(err) if err.kind() == ErrorKind::NotFound => Ok(()),
        Err(err) if err.kind() == ErrorKind::PermissionDenied => Err(crate::tool_spill::err_tier(
            "tier3_symlink_or_hardlink_blocked",
        )),
        Err(_) => Err(crate::tool_spill::err_internal(fallback_detail)),
    }
}

pub(super) fn write_or_unlink_confined(
    workspace_root: &Path,
    dir: &Dir,
    rel_path: &str,
    target_blake3: &str,
    target_bytes: &[u8],
    has_current_file: bool,
) -> BistreResult<()> {
    if target_blake3 == ABSENT_FILE_DIGEST {
        let _canon = verify_no_reparse_ancestors(workspace_root, rel_path)?;
        if has_current_file {
            unlink_confined_checked(workspace_root, rel_path, "rewind_remove_failed")?;
        }
        return Ok(());
    }
    let _canon = verify_no_reparse_ancestors(workspace_root, rel_path)?;
    crate::fs_tools::create_parent(dir, rel_path)?;
    atomic_write_in_workspace(workspace_root, dir, rel_path, target_bytes)?;
    Ok(())
}

/// Result of a conflict-checked workspace file restore shared by `rewind` and `speculative_edit`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ConflictedRestoreOutcome {
    AlreadyRestored,
    Restored,
    Deleted,
    Conflict,
}

/// Checks current disk digest against `(expected_pre_blake3, expected_after_blake3)` and, when
/// no external conflict exists, restores `pre_bytes` or removes a newly created file.
pub(crate) fn restore_file_checked(
    workspace_root: &Path,
    rel_path: &str,
    expected_pre_blake3: &str,
    expected_after_blake3: &str,
    pre_bytes: Option<&[u8]>,
) -> BistreResult<ConflictedRestoreOutcome> {
    let (disk_bytes, current_digest) = read_disk_state(workspace_root, rel_path)?;
    if has_external_conflict(&current_digest, expected_pre_blake3, expected_after_blake3) {
        return Ok(ConflictedRestoreOutcome::Conflict);
    }
    if current_digest == expected_pre_blake3 {
        return Ok(ConflictedRestoreOutcome::AlreadyRestored);
    }
    if expected_pre_blake3 == ABSENT_FILE_DIGEST {
        let _canon = verify_no_reparse_ancestors(workspace_root, rel_path)?;
        if disk_bytes.is_some() {
            unlink_confined_checked(workspace_root, rel_path, "restore_remove_failed")?;
        }
        return Ok(ConflictedRestoreOutcome::Deleted);
    }
    let bytes = pre_bytes.ok_or_else(|| crate::tool_spill::err_internal("missing_pre_image"))?;
    let dir = crate::fs_tools::open_root(workspace_root)?;
    write_or_unlink_confined(
        workspace_root,
        &dir,
        rel_path,
        expected_pre_blake3,
        bytes,
        false,
    )?;
    Ok(ConflictedRestoreOutcome::Restored)
}
