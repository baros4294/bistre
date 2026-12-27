//! Confined multi-file staging, diff/patch computation, and checkpoint-before-disk mutation
//! for speculative edit batches.

use std::path::{Path, PathBuf};

use bistre_crypto::fs_confinement::unlink_confined_file;
use bistre_protocol::{
    BistreResult, CapturedSnapshot, DiagnosticKey, PreEditFileState, RollbackTrigger,
    SPECULATIVE_ABSENT_DIGEST, SpeculativeFileOp,
};

use super::session::{PreImageEntry, SpeculativeEditSession};
use crate::agent_context::root_qualified_path;
use crate::mcp::mcp_cancel::CancellationToken;
use crate::tool_spill::{err_internal, err_invalid, err_not_found, err_stale_read};
use crate::tools::secret_paths::{
    atomic_write_in_workspace, read_workspace_file_confined, verify_workspace_target_writable,
};
use crate::tools::{
    MAX_READ_FILE_BYTES, apply_replacement_with_mode, bytes_blake3, compute_unified_diff,
};

const MAX_WRITE_BYTES: usize = 2 * 1024 * 1024;

pub(super) fn apply_operations(
    roots: &[PathBuf],
    ids: (&str, Option<&str>, Option<&str>),
    operations: &[SpeculativeFileOp],
    resolved_paths: &[(PathBuf, String)],
    cancel: &CancellationToken,
    session: &mut SpeculativeEditSession,
) -> Option<RollbackTrigger> {
    for (idx, (op, (root, rel))) in operations.iter().zip(resolved_paths.iter()).enumerate() {
        if cancel.is_cancelled() {
            return Some(RollbackTrigger::Cancelled);
        }
        if let Err(err) = apply_one_operation(roots, ids, op, root, rel, session) {
            let detail = err
                .detail_code
                .unwrap_or_else(|| err.key.as_key().to_owned());
            return Some(RollbackTrigger::MidBatchApplyError {
                operation_index: idx,
                file_path: op.path().to_owned(),
                detail,
            });
        }
    }
    None
}

fn apply_one_operation(
    roots: &[PathBuf],
    ids: (&str, Option<&str>, Option<&str>),
    op: &SpeculativeFileOp,
    root: &Path,
    rel: &str,
    session: &mut SpeculativeEditSession,
) -> BistreResult<()> {
    let dir = crate::fs_tools::open_root(root)?;
    let existing = match read_workspace_file_confined(root, rel, MAX_READ_FILE_BYTES, "missing") {
        Ok(bytes) => Some(bytes),
        Err(err) if err.key == DiagnosticKey::StorageNotFound => None,
        Err(err) => return Err(err),
    };
    let snap_key = root_qualified_path(roots, root, rel);
    let is_first_touch = !session.has_pre_image(&snap_key);
    let pre_digest = existing.as_deref().map(bytes_blake3);

    if is_first_touch && let Some(digest) = pre_digest.as_deref() {
        check_read_ledger_freshness(session, ids.0, op, &snap_key, digest)?;
    }

    let (target_bytes, diff) = compute_target_bytes(op, existing.as_deref())?;
    if target_bytes.is_some() {
        verify_workspace_target_writable(root, rel)?;
    }

    let pre_state = match (&existing, pre_digest) {
        (Some(bytes), Some(blake3)) => PreEditFileState::Existing {
            blake3,
            byte_len: bytes.len(),
        },
        _ => PreEditFileState::Absent,
    };
    let (pre_blob, pre_entry_bytes) = if is_first_touch {
        (existing.clone().unwrap_or_default(), existing)
    } else {
        (existing.unwrap_or_default(), None)
    };
    let after_digest = target_bytes
        .as_deref()
        .map_or_else(|| SPECULATIVE_ABSENT_DIGEST.to_owned(), bytes_blake3);

    // Checkpoint-before-disk ordering: persist pre-image snapshot before mutating disk.
    let cp = session.storage.save_workspace_checkpoint(
        ids.0.to_owned(),
        ids.1.map(str::to_owned),
        ids.2.map(str::to_owned),
        snap_key.clone(),
        pre_state.digest().to_owned(),
        after_digest.clone(),
        pre_blob,
    )?;

    if is_first_touch {
        session.insert_pre_image(
            snap_key.clone(),
            PreImageEntry {
                root: root.to_path_buf(),
                rel: rel.to_owned(),
                bytes: pre_entry_bytes,
            },
        );
    }
    let final_digest = target_bytes.is_some().then(|| after_digest.clone());
    session.record_snapshot(CapturedSnapshot {
        file_path: snap_key.clone(),
        pre_state,
        after_blake3: after_digest,
        checkpoint_id: cp.id,
    })?;

    if let Some(bytes) = target_bytes {
        crate::fs_tools::create_parent(&dir, rel)?;
        atomic_write_in_workspace(root, &dir, rel, &bytes)?;
    } else {
        unlink_confined_file(root, Path::new(rel))
            .map_err(|_| err_internal("speculative_delete_failed"))?;
    }
    session.record_final_digest(snap_key, final_digest);
    if let Some(d) = diff.filter(|s| !s.trim().is_empty()) {
        session.push_diff(format!("--- {rel}\n{d}"));
    }
    Ok(())
}

fn check_read_ledger_freshness(
    session: &SpeculativeEditSession,
    thread_id: &str,
    op: &SpeculativeFileOp,
    snap_key: &str,
    pre_digest: &str,
) -> BistreResult<()> {
    if matches!(op, SpeculativeFileOp::Write { .. })
        && !session.read_ledger.has_read(thread_id, snap_key)
    {
        return Err(err_stale_read("read_before_overwrite"));
    }
    session
        .read_ledger
        .check_fresh(thread_id, snap_key, pre_digest)
}

fn compute_target_bytes(
    op: &SpeculativeFileOp,
    existing: Option<&[u8]>,
) -> BistreResult<(Option<Vec<u8>>, Option<String>)> {
    match op {
        SpeculativeFileOp::Edit {
            target,
            replacement,
            replace_all,
            ..
        } => {
            let pre_bytes = existing.ok_or_else(|| err_not_found("edit_not_found"))?;
            let before = std::str::from_utf8(pre_bytes).map_err(|_| err_invalid("invalid_utf8"))?;
            let after = apply_replacement_with_mode(before, target, replacement, *replace_all)?;
            let diff = compute_unified_diff(before, &after);
            Ok((Some(after.into_bytes()), Some(diff)))
        }
        SpeculativeFileOp::Write { content, .. } => {
            if content.len() > MAX_WRITE_BYTES {
                return Err(err_invalid("write_too_large"));
            }
            let diff = match existing.map(std::str::from_utf8) {
                Some(Ok(before)) => Some(compute_unified_diff(before, content)),
                None => Some(compute_unified_diff("", content)),
                Some(Err(_)) => None,
            };
            Ok((Some(content.as_bytes().to_vec()), diff))
        }
        SpeculativeFileOp::Delete { .. } => {
            let pre_bytes = existing.ok_or_else(|| err_not_found("delete_not_found"))?;
            let diff = match std::str::from_utf8(pre_bytes) {
                Ok(before) => Some(compute_unified_diff(before, "")),
                Err(_) => None,
            };
            Ok((None, diff))
        }
    }
}
