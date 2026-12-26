//! Preflight confinement validation, checkpoint-before-disk staging, and atomic file mutation.

use std::path::{Path, PathBuf};

use bistre_crypto::fs_confinement::unlink_confined_file;
use bistre_protocol::{
    BistreResult, CapturedSnapshot, DiagnosticKey, PreEditFileState, RollbackTrigger,
    SPECULATIVE_ABSENT_DIGEST, SpeculativeEditRequest, SpeculativeFileOp,
};

use super::session::{PreImageEntry, SpeculativeEditSession};
use crate::mcp::mcp_cancel::CancellationToken;
use crate::tool_spill::{err_internal, err_invalid, err_not_found, err_tier};
use crate::tools::secret_paths::{
    atomic_write_in_workspace, is_forbidden_secret_path, normalize_rel,
    read_workspace_file_confined, shell_command_targets_secret_path, verify_no_reparse_ancestors,
    verify_workspace_target_writable,
};
use crate::tools::{
    MAX_READ_FILE_BYTES, apply_replacement_with_mode, bytes_blake3, compute_unified_diff,
};

const MAX_WRITE_BYTES: usize = 2 * 1024 * 1024;

pub(super) fn preflight_confinement<'a>(
    roots: &'a [PathBuf],
    req: &SpeculativeEditRequest,
    cancel: &CancellationToken,
) -> BistreResult<&'a Path> {
    let primary = roots
        .first()
        .map(PathBuf::as_path)
        .ok_or_else(|| err_not_found("no_workspace"))?;
    if cancel.is_cancelled() {
        return Err(crate::tool_spill::err_stream("cancelled"));
    }
    for op in &req.operations {
        let (root, rel) = resolve_confined_path(roots, op.path())?;
        let _canon = verify_no_reparse_ancestors(&root, &rel)?;
    }
    for check in &req.verify {
        if shell_command_targets_secret_path(&check.command) {
            return Err(err_tier("tier3_shell_blocked"));
        }
    }
    Ok(primary)
}

fn resolve_confined_path(roots: &[PathBuf], raw: &str) -> BistreResult<(PathBuf, String)> {
    let (root, rel) = crate::agent_context::resolve_workspace_path(roots, raw)
        .ok_or_else(|| err_not_found("no_workspace"))?;
    let clean = normalize_rel(rel);
    if clean.is_empty() {
        return Err(err_invalid("speculative_empty_path"));
    }
    if is_forbidden_secret_path(&clean) {
        return Err(err_tier("tier3_secret_path_blocked"));
    }
    Ok((root.to_path_buf(), clean))
}

pub(super) fn apply_operations(
    roots: &[PathBuf],
    ids: (&str, Option<&str>, Option<&str>),
    operations: &[SpeculativeFileOp],
    cancel: &CancellationToken,
    session: &mut SpeculativeEditSession,
) -> Option<RollbackTrigger> {
    for (idx, op) in operations.iter().enumerate() {
        if cancel.is_cancelled() {
            return Some(RollbackTrigger::Cancelled);
        }
        if let Err(err) = apply_one_operation(roots, ids, op, session) {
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
    session: &mut SpeculativeEditSession,
) -> BistreResult<()> {
    let (root, rel) = resolve_confined_path(roots, op.path())?;
    let dir = crate::fs_tools::open_root(&root)?;
    let existing = match read_workspace_file_confined(&root, &rel, MAX_READ_FILE_BYTES, "missing") {
        Ok(bytes) => Some(bytes),
        Err(err) if err.key == DiagnosticKey::StorageNotFound => None,
        Err(err) => return Err(err),
    };
    let snap_key = snapshot_key(roots, &root, &rel);
    if !session.pre_images.contains_key(&snap_key)
        && let Some(ref pre_bytes) = existing
    {
        if matches!(op, SpeculativeFileOp::Write { .. })
            && !session.read_ledger.has_read(ids.0, &snap_key)
        {
            return Err(crate::tool_spill::err_stale_read("read_before_overwrite"));
        }
        session
            .read_ledger
            .check_fresh(ids.0, &snap_key, &bytes_blake3(pre_bytes))?;
    }
    let (target_bytes, diff) = compute_target_bytes(op, existing.as_deref())?;
    if target_bytes.is_some() {
        verify_workspace_target_writable(&root, &rel)?;
    }

    let (pre_state, pre_blob) = match &existing {
        Some(bytes) => (
            PreEditFileState::Existing {
                blake3: bytes_blake3(bytes),
                byte_len: bytes.len(),
            },
            bytes.clone(),
        ),
        None => (PreEditFileState::Absent, Vec::new()),
    };
    let after_digest = target_bytes
        .as_deref()
        .map_or_else(|| SPECULATIVE_ABSENT_DIGEST.to_owned(), bytes_blake3);

    // Checkpoint-before-disk ordering: persist pre-image snapshot before mutating disk.
    let cp = session.storage.save_workspace_checkpoint(
        ids.0.to_owned(),
        ids.1.map(str::to_owned),
        ids.2.map(str::to_owned),
        rel.clone(),
        pre_state.digest().to_owned(),
        after_digest.clone(),
        pre_blob,
    )?;

    session
        .pre_images
        .entry(snap_key.clone())
        .or_insert_with(|| PreImageEntry {
            root: root.clone(),
            rel: rel.clone(),
            bytes: existing,
        });
    session.record_snapshot(CapturedSnapshot {
        file_path: snap_key.clone(),
        pre_state,
        after_blake3: after_digest.clone(),
        checkpoint_id: cp.id,
    })?;

    if let Some(bytes) = target_bytes {
        crate::fs_tools::create_parent(&dir, &rel)?;
        atomic_write_in_workspace(&root, &dir, &rel, &bytes)?;
        session.final_digests.insert(snap_key, Some(after_digest));
    } else {
        unlink_confined_file(&root, Path::new(&rel))
            .map_err(|_| err_internal("speculative_delete_failed"))?;
        session.final_digests.insert(snap_key, None);
    }
    if let Some(d) = diff.filter(|s| !s.trim().is_empty()) {
        session.diffs.push(format!("--- {rel}\n{d}"));
    }
    Ok(())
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

fn snapshot_key(roots: &[PathBuf], root: &Path, rel: &str) -> String {
    if roots.len() <= 1 || roots.first().is_some_and(|p| p == root) {
        rel.to_owned()
    } else {
        let name = root
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("workspace");
        format!("{name}/{rel}")
    }
}
