//! Multi-file turn and checkpoint rewind preview and execution (pure-Rust unified diffs,
//! chain-aware external-edit conflict detection, reverse chronological restore, atomic rollback,
//! and pre-rewind safety snapshots).

mod exec;
mod io;
mod plan;

#[cfg(test)]
mod tests;

use std::collections::HashSet;
use std::path::PathBuf;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, RewindTarget};
use bistre_storage::StorageHandle;

use crate::fs_tools::ABSENT_FILE_DIGEST;

#[cfg(test)]
use exec::{
    execute_workspace_rewind, execute_workspace_rewind_tracked_with_case_fold,
    preview_workspace_rewind_with_case_fold,
};
pub(crate) use exec::{execute_workspace_rewind_tracked, preview_workspace_rewind};
pub(crate) use io::{ConflictedRestoreOutcome, restore_file_checked};
#[cfg(test)]
use plan::build_file_plans_with_case_fold;

/// Computes a read-only forward unified diff (`pre-image -> current disk file`) for one
/// workspace checkpoint, returning `None` for binary files or when no diff remains.
pub(crate) fn checkpoint_forward_diff(
    storage: &StorageHandle,
    workspace_roots: &[PathBuf],
    checkpoint_id: &str,
) -> BistreResult<Option<String>> {
    if !plan::has_active_workspace_root(workspace_roots) {
        return Ok(None);
    }
    let Some(cp) = storage.get_workspace_checkpoint(checkpoint_id)? else {
        return Ok(None);
    };
    let (root, rel) = plan::resolve_checkpoint_target(workspace_roots, &cp.file_path)?;
    let (disk_bytes, digest) = io::read_disk_state(root, &rel)?;
    if digest == cp.before_blake3 {
        return Ok(None);
    }
    let pre = if cp.before_blake3 == ABSENT_FILE_DIGEST {
        &[][..]
    } else {
        cp.pre_image_blob.as_slice()
    };
    Ok(
        plan::utf8_unified_diff(pre, disk_bytes.as_deref().unwrap_or(&[]))
            .filter(|d| !d.trim().is_empty()),
    )
}

/// Chain-aware single-checkpoint rewind used by `tool_rewind_checkpoint`.
pub(crate) fn rewind_single_checkpoint(
    storage: &StorageHandle,
    workspace_roots: &[PathBuf],
    checkpoint_id: &str,
) -> BistreResult<String> {
    let cp = storage
        .get_workspace_checkpoint(checkpoint_id)?
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
    let empty = HashSet::new();
    let target = RewindTarget::Checkpoint {
        checkpoint_id: cp.id,
    };
    execute_workspace_rewind_tracked(
        storage,
        workspace_roots,
        &cp.thread_id,
        &target,
        &empty,
        &empty,
    )
    .0?;
    Ok(cp.file_path)
}
