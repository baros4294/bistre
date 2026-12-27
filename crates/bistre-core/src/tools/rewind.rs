//! Multi-file turn and checkpoint rewind preview and execution (pure-Rust unified diffs, chain-aware
//! external-edit conflict detection, reverse chronological restore, and pre-rewind safety
//! snapshots).

use std::{
    collections::{HashMap, HashSet},
    path::{Path, PathBuf},
};

use bistre_crypto::fs_confinement::unlink_confined_file;
use bistre_protocol::{
    BistreError, BistreResult, CheckpointMetadata, DiagnosticKey, RewindExecutionResult,
    RewindFileAction, RewindFilePreview, RewindPreview, RewindTarget,
};
use bistre_storage::StorageHandle;
use cap_std::fs::Dir;

use crate::tools::secret_paths::{
    atomic_write_in_workspace, is_forbidden_secret_path, read_workspace_file_confined,
    verify_no_reparse_ancestors, verify_workspace_target_writable,
};
use crate::{
    fs_tools::ABSENT_FILE_DIGEST,
    tools::dispatch::{MAX_READ_FILE_BYTES, bytes_blake3, compute_unified_diff},
};

const MAX_REWIND_CHECKPOINTS: u32 = 500;
const REWIND_SAFETY_RUN_ID: &str = "__rewind_safety__";

struct FilePlan {
    path_key: String,
    file_path: String,
    earliest: CheckpointMetadata,
    latest_agent_after: String,
    latest_seq: usize,
    checkpoint_ids: Vec<String>,
}

struct PreparedRestore<'a> {
    plan: &'a FilePlan,
    root: PathBuf,
    rel: String,
    current_bytes: Option<Vec<u8>>,
    current_digest: String,
    target_bytes: Vec<u8>,
}

fn has_active_workspace_root(workspace_roots: &[PathBuf]) -> bool {
    workspace_roots
        .first()
        .is_some_and(|r| !r.as_os_str().is_empty())
}

fn resolve_checkpoint_target<'a>(
    workspace_roots: &'a [PathBuf],
    file_path: &str,
) -> BistreResult<(&'a Path, String)> {
    if is_forbidden_secret_path(file_path) {
        return Err(crate::tool_spill::err_tier("tier3_secret_path_blocked"));
    }
    let (root, rel) = crate::agent_context::resolve_workspace_path(workspace_roots, file_path)
        .ok_or_else(|| crate::tool_spill::err_not_found("no_workspace"))?;
    let clean_rel = crate::tools::normalize_rel_display(rel);
    if clean_rel.is_empty() {
        return Err(crate::tool_spill::err_invalid("rewind_empty_path"));
    }
    if is_forbidden_secret_path(&clean_rel) {
        return Err(crate::tool_spill::err_tier("tier3_secret_path_blocked"));
    }
    Ok((root, clean_rel))
}

fn cached_root_dir<'a>(dirs: &'a mut HashMap<PathBuf, Dir>, root: &Path) -> BistreResult<&'a Dir> {
    if !dirs.contains_key(root) {
        let dir = crate::fs_tools::open_root(root)?;
        dirs.insert(root.to_path_buf(), dir);
    }
    dirs.get(root)
        .ok_or_else(|| crate::tool_spill::err_not_found("workspace_open"))
}

fn utf8_unified_diff(from: &[u8], to: &[u8]) -> Option<String> {
    match (std::str::from_utf8(from), std::str::from_utf8(to)) {
        (Ok(a), Ok(b)) => Some(compute_unified_diff(a, b)),
        _ => None,
    }
}

/// Computes a read-only forward unified diff (`pre-image -> current disk file`) for one
/// workspace checkpoint, returning `None` for binary files or when no diff remains.
pub(crate) fn checkpoint_forward_diff(
    storage: &StorageHandle,
    workspace_roots: &[PathBuf],
    checkpoint_id: &str,
) -> BistreResult<Option<String>> {
    if !has_active_workspace_root(workspace_roots) {
        return Ok(None);
    }
    let Some(cp) = storage.get_workspace_checkpoint(checkpoint_id)? else {
        return Ok(None);
    };
    let (root, rel) = resolve_checkpoint_target(workspace_roots, &cp.file_path)?;
    let (disk_bytes, digest) = read_disk_state(root, &rel)?;
    if digest == cp.before_blake3 {
        return Ok(None);
    }
    let pre = if cp.before_blake3 == ABSENT_FILE_DIGEST {
        &[][..]
    } else {
        cp.pre_image_blob.as_slice()
    };
    Ok(utf8_unified_diff(pre, disk_bytes.as_deref().unwrap_or(&[]))
        .filter(|d| !d.trim().is_empty()))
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

fn preview_workspace_rewind_with_case_fold(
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
fn execute_workspace_rewind(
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

fn execute_workspace_rewind_tracked_with_case_fold(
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
        for entry in &applied {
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
        Ok(res)
    })();
    (result, touched_files)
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
        if plan.earliest.before_blake3 != ABSENT_FILE_DIGEST {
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

fn build_file_plans_with_case_fold(
    storage: &StorageHandle,
    thread_id: &str,
    target: &RewindTarget,
    case_insensitive: bool,
) -> BistreResult<(Vec<FilePlan>, u32)> {
    let key_of = |p: &str| crate::tools::normalize_rel_key_with_case_fold(p, case_insensitive);
    let mut all = storage.list_checkpoints_metadata(thread_id, MAX_REWIND_CHECKPOINTS)?;
    bistre_protocol::sort_by_thin(&mut all, &mut |a, b| {
        (a.created_at_ms, &a.id).cmp(&(b.created_at_ms, &b.id))
    });
    let selected = match target {
        RewindTarget::Turn { node_id } => {
            select_turn_checkpoint_indices(storage, thread_id, node_id, &all)?
        }
        RewindTarget::Checkpoint { checkpoint_id } => {
            let (start, target_key) = all
                .iter()
                .enumerate()
                .find(|(_, cp)| cp.id == *checkpoint_id)
                .map(|(i, cp)| (i, key_of(&cp.file_path)))
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            all.iter()
                .enumerate()
                .skip(start)
                .filter(|(_, cp)| key_of(&cp.file_path) == target_key)
                .map(|(i, _)| i)
                .collect()
        }
    };
    let total = u32::try_from(selected.len()).unwrap_or(u32::MAX);
    let mut latest_by_path: HashMap<String, &str> = HashMap::new();
    for cp in &all {
        if !cp.after_blake3.is_empty() {
            latest_by_path.insert(key_of(&cp.file_path), &cp.after_blake3);
        }
    }
    let mut by_path: HashMap<String, FilePlan> = HashMap::new();
    for idx in selected {
        let Some(cp) = all.get(idx) else { continue };
        if is_forbidden_secret_path(&cp.file_path) {
            return Err(crate::tool_spill::err_tier("tier3_secret_path_blocked"));
        }
        let path_key = key_of(&cp.file_path);
        let display_path = crate::tools::normalize_rel_display(&cp.file_path);
        let latest = latest_by_path
            .get(&path_key)
            .copied()
            .unwrap_or(&cp.after_blake3);
        by_path
            .entry(path_key.clone())
            .and_modify(|e| {
                e.latest_seq = idx;
                e.checkpoint_ids.push(cp.id.clone());
            })
            .or_insert_with(|| FilePlan {
                path_key,
                file_path: display_path,
                earliest: cp.clone(),
                latest_agent_after: latest.to_owned(),
                latest_seq: idx,
                checkpoint_ids: vec![cp.id.clone()],
            });
    }
    let mut plans: Vec<FilePlan> = by_path.into_values().collect();
    bistre_protocol::sort_stable_by_thin(&mut plans, &mut |a, b| b.latest_seq.cmp(&a.latest_seq));
    Ok((plans, total))
}

fn select_turn_checkpoint_indices(
    storage: &StorageHandle,
    thread_id: &str,
    target_node_id: &str,
    all: &[CheckpointMetadata],
) -> BistreResult<Vec<usize>> {
    let nodes = storage.list_nodes(thread_id)?;
    let target_ms = nodes
        .iter()
        .find(|n| n.id == target_node_id)
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?
        .created_at_ms;
    let mut children: HashMap<&str, Vec<&str>> = HashMap::new();
    for node in &nodes {
        if let Some(p) = node.parent_id.as_deref() {
            children.entry(p).or_default().push(&node.id);
        }
    }
    let (mut descendants, mut stack) = (HashSet::new(), vec![target_node_id]);
    while let Some(id) = stack.pop() {
        if descendants.insert(id)
            && let Some(kids) = children.get(id)
        {
            stack.extend(kids.iter().copied());
        }
    }
    let runs = storage.list_agent_runs(Some(thread_id), false, MAX_REWIND_CHECKPOINTS)?;
    let matched_runs: HashSet<&str> = runs
        .iter()
        .filter(|r| {
            r.root_node_id
                .as_deref()
                .is_some_and(|r| descendants.contains(r))
        })
        .map(|r| r.id.as_str())
        .collect();
    Ok(all
        .iter()
        .enumerate()
        .filter(
            |(_, cp)| match (cp.node_id.as_deref(), cp.run_id.as_deref()) {
                (Some(nid), _) => descendants.contains(nid),
                (None, Some(rid)) => matched_runs.contains(rid),
                (None, None) => cp.created_at_ms >= target_ms,
            },
        )
        .map(|(i, _)| i)
        .collect())
}

fn read_disk_state(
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

/// Result of a conflict-checked workspace file restore shared by `rewind` and `speculative_edit`.
#[cfg(feature = "desktop-host")]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ConflictedRestoreOutcome {
    AlreadyRestored,
    Restored,
    Deleted,
    Conflict,
}

/// Returns `true` when the current on-disk BLAKE3 digest matches neither the pre-edit state nor
/// the expected post-edit state, indicating a concurrent external edit.
#[must_use]
pub(crate) fn has_external_conflict(
    current: &str,
    expected_pre: &str,
    expected_after: &str,
) -> bool {
    current != expected_pre && !expected_after.is_empty() && current != expected_after
}

/// Checks current disk digest against `(expected_pre_blake3, expected_after_blake3)` and, when
/// no external conflict exists, restores `pre_bytes` or removes a newly created file.
#[cfg(feature = "desktop-host")]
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
        if disk_bytes.is_some() {
            unlink_confined_file(workspace_root, Path::new(rel_path))
                .map_err(|_| crate::tool_spill::err_internal("restore_remove_failed"))?;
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

fn write_or_unlink_confined(
    workspace_root: &Path,
    dir: &Dir,
    rel_path: &str,
    target_blake3: &str,
    target_bytes: &[u8],
    has_current_file: bool,
) -> BistreResult<()> {
    if target_blake3 == ABSENT_FILE_DIGEST {
        if has_current_file {
            unlink_confined_file(workspace_root, Path::new(rel_path))
                .map_err(|_| crate::tool_spill::err_internal("rewind_remove_failed"))?;
        }
        return Ok(());
    }
    let _canon = verify_no_reparse_ancestors(workspace_root, rel_path)?;
    crate::fs_tools::create_parent(dir, rel_path)?;
    atomic_write_in_workspace(workspace_root, dir, rel_path, target_bytes)?;
    Ok(())
}

fn load_target_bytes(
    storage: &StorageHandle,
    earliest: &CheckpointMetadata,
) -> BistreResult<Vec<u8>> {
    if earliest.before_blake3 == ABSENT_FILE_DIGEST {
        return Ok(Vec::new());
    }
    if bistre_storage::fail_point_hit!("rewind_missing_target_blob") {
        return Err(BistreError::new(DiagnosticKey::StorageNotFound));
    }
    storage
        .get_checkpoint_blob(&earliest.id)?
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))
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

fn rollback_applied_files(
    root_dirs: &mut HashMap<PathBuf, Dir>,
    applied: &[&PreparedRestore<'_>],
    mut primary_err: BistreError,
) -> BistreError {
    let mut failed_count: usize = 0;
    for entry in applied.iter().rev() {
        let rb_res = match &entry.current_bytes {
            Some(original_bytes) => cached_root_dir(root_dirs, &entry.root).and_then(|dir| {
                atomic_write_in_workspace(&entry.root, dir, &entry.rel, original_bytes)
            }),
            None => match unlink_confined_file(&entry.root, Path::new(&entry.rel)) {
                Ok(()) => Ok(()),
                Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(()),
                Err(_) => Err(crate::tool_spill::err_internal("rewind_rollback_remove")),
            },
        };
        if let Err(rb_err) = rb_res {
            failed_count = failed_count.saturating_add(1);
            tracing::error!(file_path = %entry.plan.file_path, error = ?rb_err, "rewind rollback failed");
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

#[cfg(test)]
#[path = "rewind_tests.rs"]
mod tests;
