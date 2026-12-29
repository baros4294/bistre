//! Multi-file rewind preview, read-only preflight, atomic apply, and deterministic rollback.

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;

use bistre_protocol::{
    BistreError, BistreResult, RewindExecutionResult, RewindFileAction, RewindFilePreview,
    RewindPreview, RewindTarget,
};
use bistre_storage::StorageHandle;
use cap_std::fs::Dir;

use super::io::{
    cached_root_dir, load_target_bytes, read_disk_state, unlink_confined_checked,
    write_or_unlink_confined,
};
use super::plan::{
    FilePlan, build_file_plans_with_case_fold, has_active_workspace_root, has_external_conflict,
    resolve_checkpoint_target, utf8_unified_diff,
};
use crate::fs_tools::ABSENT_FILE_DIGEST;
use crate::tools::secret_paths::{
    atomic_write_in_workspace, verify_no_reparse_ancestors, verify_workspace_target_writable,
};

const REWIND_SAFETY_RUN_ID: &str = "__rewind_safety__";

struct PreparedRestore<'a> {
    plan: &'a FilePlan,
    root: PathBuf,
    rel: String,
    current_bytes: Option<Vec<u8>>,
    current_digest: String,
    target_bytes: Vec<u8>,
}

/// Computes a diff-backed, conflict-checked preview for a turn or single-checkpoint rewind.
pub(crate) fn preview_workspace_rewind(
    storage: &StorageHandle,
    workspace_roots: &[PathBuf],
    thread_id: &str,
    target: &RewindTarget,
    active_run_blocking: bool,
) -> BistreResult<RewindPreview> {
    preview_workspace_rewind_with_case_fold(
        storage,
        workspace_roots,
        thread_id,
        target,
        active_run_blocking,
        cfg!(windows),
    )
}

pub(super) fn preview_workspace_rewind_with_case_fold(
    storage: &StorageHandle,
    workspace_roots: &[PathBuf],
    thread_id: &str,
    target: &RewindTarget,
    active_run_blocking: bool,
    case_insensitive: bool,
) -> BistreResult<RewindPreview> {
    if !has_active_workspace_root(workspace_roots) {
        return Ok(RewindPreview {
            thread_id: thread_id.to_owned(),
            active_run_blocking,
            ..Default::default()
        });
    }
    let (plans, total_checkpoints) =
        build_file_plans_with_case_fold(storage, thread_id, target, case_insensitive)?;
    let mut files = Vec::with_capacity(plans.len());
    for plan in &plans {
        if let Some(preview) = build_file_preview(storage, workspace_roots, plan)? {
            files.push(preview);
        }
    }
    let has_conflicts = files.iter().any(|f| f.has_external_conflict);
    Ok(RewindPreview {
        thread_id: thread_id.to_owned(),
        files,
        total_checkpoints,
        has_conflicts,
        active_run_blocking,
    })
}

#[cfg(test)]
pub(super) fn execute_workspace_rewind(
    storage: &StorageHandle,
    workspace_roots: &[PathBuf],
    thread_id: &str,
    target: &RewindTarget,
    overwrite_conflicts: &HashSet<String>,
    skip_paths: &HashSet<String>,
) -> BistreResult<RewindExecutionResult> {
    execute_workspace_rewind_tracked(
        storage,
        workspace_roots,
        thread_id,
        target,
        overwrite_conflicts,
        skip_paths,
    )
    .0
}

/// Executes a multi-file rewind in reverse chronological order with read-only preflight and
/// reverse-order rollback on mid-apply failure, returning `(result, touched_files)`.
pub(crate) fn execute_workspace_rewind_tracked(
    storage: &StorageHandle,
    workspace_roots: &[PathBuf],
    thread_id: &str,
    target: &RewindTarget,
    overwrite_conflicts: &HashSet<String>,
    skip_paths: &HashSet<String>,
) -> (BistreResult<RewindExecutionResult>, Vec<String>) {
    execute_workspace_rewind_tracked_with_case_fold(
        storage,
        workspace_roots,
        thread_id,
        target,
        overwrite_conflicts,
        skip_paths,
        cfg!(windows),
    )
}

pub(super) fn execute_workspace_rewind_tracked_with_case_fold(
    storage: &StorageHandle,
    workspace_roots: &[PathBuf],
    thread_id: &str,
    target: &RewindTarget,
    overwrite_conflicts: &HashSet<String>,
    skip_paths: &HashSet<String>,
    case_insensitive: bool,
) -> (BistreResult<RewindExecutionResult>, Vec<String>) {
    let mut touched_files = Vec::new();
    let result = (|| {
        if !has_active_workspace_root(workspace_roots) {
            return Ok(RewindExecutionResult::default());
        }
        let (plans, _) =
            build_file_plans_with_case_fold(storage, thread_id, target, case_insensitive)?;
        let (prepared, skipped_files) = preflight_workspace_rewind(
            storage,
            workspace_roots,
            &plans,
            overwrite_conflicts,
            skip_paths,
            case_insensitive,
        )?;
        let mut root_dirs: HashMap<PathBuf, Dir> = HashMap::new();
        let mut res = RewindExecutionResult {
            skipped_files,
            ..Default::default()
        };
        let mut applied: Vec<&PreparedRestore<'_>> = Vec::with_capacity(prepared.len());
        for entry in &prepared {
            touched_files.push(entry.plan.file_path.clone());
            let apply_res = cached_root_dir(&mut root_dirs, &entry.root)
                .and_then(|dir| apply_prepared_file(dir, entry));
            match apply_res {
                Ok(()) => applied.push(entry),
                Err(err) => {
                    return Err(rollback_applied_files(&mut root_dirs, &applied, err));
                }
            }
        }
        if let Err(err) =
            persist_safety_checkpoints(storage, workspace_roots, thread_id, &applied, &mut res)
        {
            return Err(rollback_applied_files(&mut root_dirs, &applied, err));
        }
        Ok(res)
    })();
    (result, touched_files)
}

fn persist_safety_checkpoints(
    storage: &StorageHandle,
    workspace_roots: &[PathBuf],
    thread_id: &str,
    applied: &[&PreparedRestore<'_>],
    res: &mut RewindExecutionResult,
) -> BistreResult<()> {
    for entry in applied {
        bistre_storage::fail_point_bail!("rewind_save_safety_checkpoint");
        let file_path =
            crate::agent_context::root_qualified_path(workspace_roots, &entry.root, &entry.rel);
        let safety = storage.save_workspace_checkpoint(
            thread_id.to_owned(),
            Some(REWIND_SAFETY_RUN_ID.to_owned()),
            None,
            file_path.clone(),
            entry.current_digest.clone(),
            entry.plan.earliest.before_blake3.clone(),
            entry.current_bytes.as_deref().unwrap_or(&[]).to_vec(),
        )?;
        res.safety_checkpoint_ids.push(safety.id);
        res.restored_files.push(file_path);
    }
    Ok(())
}

fn preflight_workspace_rewind<'a>(
    storage: &StorageHandle,
    workspace_roots: &[PathBuf],
    plans: &'a [FilePlan],
    overwrite_conflicts: &HashSet<String>,
    skip_paths: &HashSet<String>,
    case_insensitive: bool,
) -> BistreResult<(Vec<PreparedRestore<'a>>, Vec<String>)> {
    let key_of = |p: &str| crate::tools::normalize_rel_key_with_case_fold(p, case_insensitive);
    let skip_keys: HashSet<String> = skip_paths.iter().map(|p| key_of(p)).collect();
    let overwrite_keys: HashSet<String> = overwrite_conflicts.iter().map(|p| key_of(p)).collect();
    let mut prepared = Vec::with_capacity(plans.len());
    let mut skipped_files = Vec::new();
    for plan in plans {
        if skip_keys.contains(&plan.path_key) {
            skipped_files.push(plan.file_path.clone());
            continue;
        }
        let (root, rel) = resolve_checkpoint_target(workspace_roots, &plan.file_path)?;
        let (disk_bytes, digest) = read_disk_state(root, &rel)?;
        if has_external_conflict(
            &digest,
            &plan.earliest.before_blake3,
            &plan.latest_agent_after,
        ) && !overwrite_keys.contains(&plan.path_key)
        {
            return Err(crate::tool_spill::err_stale_read("file_changed_since_tool"));
        }
        if digest == plan.earliest.before_blake3 {
            continue;
        }
        let target_bytes = load_target_bytes(storage, &plan.earliest)?;
        if plan.earliest.before_blake3 == ABSENT_FILE_DIGEST {
            let _canon = verify_no_reparse_ancestors(root, &rel)?;
        } else {
            verify_workspace_target_writable(root, &rel)?;
        }
        prepared.push(PreparedRestore {
            plan,
            root: root.to_path_buf(),
            rel,
            current_bytes: disk_bytes,
            current_digest: digest,
            target_bytes,
        });
    }
    Ok((prepared, skipped_files))
}

fn build_file_preview(
    storage: &StorageHandle,
    workspace_roots: &[PathBuf],
    plan: &FilePlan,
) -> BistreResult<Option<RewindFilePreview>> {
    let (root, rel) = resolve_checkpoint_target(workspace_roots, &plan.file_path)?;
    let (disk_bytes, digest) = read_disk_state(root, &rel)?;
    if digest == plan.earliest.before_blake3 {
        return Ok(None);
    }
    let pre_bytes = load_target_bytes(storage, &plan.earliest)?;
    let action = if plan.earliest.before_blake3 == ABSENT_FILE_DIGEST {
        RewindFileAction::Delete
    } else if disk_bytes.is_none() {
        RewindFileAction::Recreate
    } else {
        RewindFileAction::Restore
    };
    let (diff_text, is_binary) =
        match utf8_unified_diff(disk_bytes.as_deref().unwrap_or(&[]), &pre_bytes) {
            Some(diff) => (diff, false),
            None => (String::new(), true),
        };
    Ok(Some(RewindFilePreview {
        file_path: plan.file_path.clone(),
        action,
        diff_text,
        is_binary,
        has_external_conflict: has_external_conflict(
            &digest,
            &plan.earliest.before_blake3,
            &plan.latest_agent_after,
        ),
        current_blake3: digest,
        expected_blake3: plan.latest_agent_after.clone(),
        target_blake3: plan.earliest.before_blake3.clone(),
        checkpoint_ids: plan.checkpoint_ids.clone(),
    }))
}

fn apply_prepared_file(dir: &Dir, entry: &PreparedRestore<'_>) -> BistreResult<()> {
    let target_blake3 = &entry.plan.earliest.before_blake3;
    bistre_storage::fail_point_bail!("rewind_apply_file");
    bistre_storage::fail_point_bail!(&format!("rewind_apply_file:{}", entry.plan.file_path));
    write_or_unlink_confined(
        &entry.root,
        dir,
        &entry.rel,
        target_blake3,
        &entry.target_bytes,
        entry.current_bytes.is_some(),
    )
}

fn rollback_one_file(
    root_dirs: &mut HashMap<PathBuf, Dir>,
    entry: &PreparedRestore<'_>,
) -> BistreResult<()> {
    bistre_storage::fail_point_bail!("rewind_rollback_file");
    bistre_storage::fail_point_bail!(&format!("rewind_rollback_file:{}", entry.plan.file_path));
    match &entry.current_bytes {
        Some(original_bytes) => {
            let _canon = verify_no_reparse_ancestors(&entry.root, &entry.rel)?;
            let dir = cached_root_dir(root_dirs, &entry.root)?;
            crate::fs_tools::create_parent(dir, &entry.rel)?;
            atomic_write_in_workspace(&entry.root, dir, &entry.rel, original_bytes)
        }
        None => unlink_confined_checked(&entry.root, &entry.rel, "rewind_rollback_remove"),
    }
}

fn rollback_applied_files(
    root_dirs: &mut HashMap<PathBuf, Dir>,
    applied: &[&PreparedRestore<'_>],
    mut primary_err: BistreError,
) -> BistreError {
    let mut failed_count: usize = 0;
    for entry in applied.iter().rev() {
        if let Err(rb_err) = rollback_one_file(root_dirs, entry) {
            failed_count = failed_count.saturating_add(1);
            tracing::error!(
                file_path = %entry.plan.file_path,
                error = ?rb_err,
                "rewind rollback failed"
            );
        }
    }
    if failed_count > 0 {
        let base = primary_err
            .detail_code
            .as_deref()
            .unwrap_or("rewind_apply_failed");
        primary_err.detail_code = Some(format!("{base};rollback_failed={failed_count}"));
    }
    primary_err
}
