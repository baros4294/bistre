//! Multi-file turn and checkpoint rewind preview and execution (`imara-diff`, chain-aware
//! external-edit conflict detection, reverse chronological restore, and pre-rewind safety
//! snapshots).

use std::collections::{HashMap, HashSet};
use std::path::Path;

use bistre_crypto::fs_confinement::unlink_confined_file;
use bistre_protocol::{
    BistreError, BistreResult, CheckpointMetadata, DiagnosticKey, RewindExecutionResult,
    RewindFileAction, RewindFilePreview, RewindPreview, RewindTarget,
};
use bistre_storage::StorageHandle;
use cap_std::{ambient_authority, fs::Dir};

use crate::fs_tools::ABSENT_FILE_DIGEST;
use crate::tools::dispatch::{MAX_READ_FILE_BYTES, bytes_blake3, compute_unified_diff};
use crate::tools::secret_paths::{
    atomic_write_in_workspace, is_forbidden_secret_path, read_workspace_file_confined,
    verify_no_reparse_ancestors,
};

const MAX_REWIND_CHECKPOINTS: u32 = 500;

struct FilePlan {
    file_path: String,
    earliest: CheckpointMetadata,
    latest_agent_after: String,
    latest_seq: usize,
    checkpoint_ids: Vec<String>,
}

/// Computes a read-only forward unified diff (`pre-image -> current disk file`) for one
/// workspace checkpoint, returning `None` for binary files or when no diff remains.
pub(crate) fn checkpoint_forward_diff(
    storage: &StorageHandle,
    workspace_root: &Path,
    checkpoint_id: &str,
) -> BistreResult<Option<String>> {
    if workspace_root.as_os_str().is_empty() {
        return Ok(None);
    }
    let Some(cp) = storage.get_workspace_checkpoint(checkpoint_id)? else {
        return Ok(None);
    };
    let (disk_bytes, digest) = read_disk_state(workspace_root, &cp.file_path)?;
    if digest == cp.before_blake3 {
        return Ok(None);
    }
    let pre_bytes = if cp.before_blake3 == ABSENT_FILE_DIGEST {
        &[][..]
    } else {
        cp.pre_image_blob.as_slice()
    };
    let (Ok(pre), Ok(cur)) = (
        std::str::from_utf8(pre_bytes),
        std::str::from_utf8(disk_bytes.as_deref().unwrap_or(&[])),
    ) else {
        return Ok(None);
    };
    let diff = compute_unified_diff(pre, cur);
    Ok((!diff.trim().is_empty()).then_some(diff))
}

/// Computes a diff-backed, conflict-checked preview for a turn or single-checkpoint rewind.
pub(crate) fn preview_workspace_rewind(
    storage: &StorageHandle,
    workspace_root: &Path,
    thread_id: &str,
    target: &RewindTarget,
    active_run_blocking: bool,
) -> BistreResult<RewindPreview> {
    if workspace_root.as_os_str().is_empty() {
        return Ok(RewindPreview {
            thread_id: thread_id.to_owned(),
            active_run_blocking,
            ..Default::default()
        });
    }
    let (plans, total_checkpoints) = build_file_plans(storage, thread_id, target)?;
    let mut files = Vec::with_capacity(plans.len());
    for plan in &plans {
        if let Some(preview) = build_file_preview(storage, workspace_root, plan)? {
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

/// Executes a multi-file rewind in reverse chronological order, capturing a pre-rewind safety
/// snapshot before every disk write or unlink.
pub(crate) fn execute_workspace_rewind(
    storage: &StorageHandle,
    workspace_root: &Path,
    thread_id: &str,
    target: &RewindTarget,
    overwrite_conflicts: &HashSet<String>,
    skip_paths: &HashSet<String>,
) -> BistreResult<RewindExecutionResult> {
    if workspace_root.as_os_str().is_empty() {
        return Ok(RewindExecutionResult::default());
    }
    let (plans, _) = build_file_plans(storage, thread_id, target)?;
    let dir = Dir::open_ambient_dir(workspace_root, ambient_authority())
        .map_err(|_| BistreError::with_detail(DiagnosticKey::StorageNotFound, "workspace_open"))?;
    let mut res = RewindExecutionResult::default();
    for plan in &plans {
        if skip_paths.contains(&plan.file_path) {
            res.skipped_files.push(plan.file_path.clone());
            continue;
        }
        let (disk_bytes, digest) = read_disk_state(workspace_root, &plan.file_path)?;
        if has_external_conflict(&digest, plan) && !overwrite_conflicts.contains(&plan.file_path) {
            return Err(BistreError::with_detail(
                DiagnosticKey::ToolStaleRead,
                "file_changed_since_tool",
            ));
        }
        if digest == plan.earliest.before_blake3 {
            continue;
        }
        let id = apply_single_file_restore(
            storage,
            workspace_root,
            &dir,
            thread_id,
            plan,
            disk_bytes.as_deref(),
            &digest,
        )?;
        res.safety_checkpoint_ids.push(id);
        res.restored_files.push(plan.file_path.clone());
    }
    Ok(res)
}

/// Chain-aware single-checkpoint rewind used by `tool_rewind_checkpoint`.
pub(crate) fn rewind_single_checkpoint(
    storage: &StorageHandle,
    workspace_root: &Path,
    checkpoint_id: &str,
) -> BistreResult<String> {
    let cp = storage
        .get_workspace_checkpoint(checkpoint_id)?
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
    let empty = HashSet::new();
    let target = RewindTarget::Checkpoint {
        checkpoint_id: cp.id,
    };
    execute_workspace_rewind(
        storage,
        workspace_root,
        &cp.thread_id,
        &target,
        &empty,
        &empty,
    )?;
    Ok(cp.file_path)
}

fn build_file_plans(
    storage: &StorageHandle,
    thread_id: &str,
    target: &RewindTarget,
) -> BistreResult<(Vec<FilePlan>, u32)> {
    let mut all = storage.list_checkpoints_metadata(thread_id, MAX_REWIND_CHECKPOINTS)?;
    all.sort_by(|a, b| (a.created_at_ms, &a.id).cmp(&(b.created_at_ms, &b.id)));
    let selected = match target {
        RewindTarget::Turn { node_id } => {
            select_turn_checkpoint_indices(storage, thread_id, node_id, &all)?
        }
        RewindTarget::Checkpoint { checkpoint_id } => {
            let start = all
                .iter()
                .position(|cp| cp.id == *checkpoint_id)
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            let path = all
                .get(start)
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?
                .file_path
                .as_str();
            all.iter()
                .enumerate()
                .skip(start)
                .filter(|(_, cp)| cp.file_path == path)
                .map(|(i, _)| i)
                .collect()
        }
    };
    let total = u32::try_from(selected.len()).unwrap_or(u32::MAX);
    let mut latest_by_path: HashMap<&str, &str> = HashMap::new();
    for cp in &all {
        if !cp.after_blake3.is_empty() {
            latest_by_path.insert(&cp.file_path, &cp.after_blake3);
        }
    }
    let mut by_path: HashMap<String, FilePlan> = HashMap::new();
    for idx in selected {
        let Some(cp) = all.get(idx) else { continue };
        if is_forbidden_secret_path(&cp.file_path) {
            return Err(BistreError::with_detail(
                DiagnosticKey::ToolTierBlocked,
                "tier3_secret_path_blocked",
            ));
        }
        let latest = latest_by_path
            .get(cp.file_path.as_str())
            .copied()
            .unwrap_or(&cp.after_blake3);
        by_path
            .entry(cp.file_path.clone())
            .and_modify(|e| {
                e.latest_seq = idx;
                e.checkpoint_ids.push(cp.id.clone());
            })
            .or_insert_with(|| FilePlan {
                file_path: cp.file_path.clone(),
                earliest: cp.clone(),
                latest_agent_after: latest.to_owned(),
                latest_seq: idx,
                checkpoint_ids: vec![cp.id.clone()],
            });
    }
    let mut plans: Vec<FilePlan> = by_path.into_values().collect();
    plans.sort_by_key(|p| std::cmp::Reverse(p.latest_seq));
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
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolTierBlocked,
            "tier3_secret_path_blocked",
        ));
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

fn has_external_conflict(current: &str, plan: &FilePlan) -> bool {
    current != plan.earliest.before_blake3
        && !plan.latest_agent_after.is_empty()
        && current != plan.latest_agent_after
}

fn load_target_bytes(
    storage: &StorageHandle,
    earliest: &CheckpointMetadata,
) -> BistreResult<Vec<u8>> {
    if earliest.before_blake3 == ABSENT_FILE_DIGEST {
        return Ok(Vec::new());
    }
    storage
        .get_checkpoint_blob(&earliest.id)?
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))
}

fn build_file_preview(
    storage: &StorageHandle,
    workspace_root: &Path,
    plan: &FilePlan,
) -> BistreResult<Option<RewindFilePreview>> {
    let (disk_bytes, digest) = read_disk_state(workspace_root, &plan.file_path)?;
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
    let (diff_text, is_binary) = match (
        std::str::from_utf8(disk_bytes.as_deref().unwrap_or(&[])),
        std::str::from_utf8(&pre_bytes),
    ) {
        (Ok(cur), Ok(target)) => (compute_unified_diff(cur, target), false),
        _ => (String::new(), true),
    };
    Ok(Some(RewindFilePreview {
        file_path: plan.file_path.clone(),
        action,
        diff_text,
        is_binary,
        has_external_conflict: has_external_conflict(&digest, plan),
        current_blake3: digest,
        expected_blake3: plan.latest_agent_after.clone(),
        target_blake3: plan.earliest.before_blake3.clone(),
        checkpoint_ids: plan.checkpoint_ids.clone(),
    }))
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit workspace and disk snapshot inputs for single-file restore."
)]
fn apply_single_file_restore(
    storage: &StorageHandle,
    workspace_root: &Path,
    dir: &Dir,
    thread_id: &str,
    plan: &FilePlan,
    disk_bytes: Option<&[u8]>,
    digest: &str,
) -> BistreResult<String> {
    let target_absent = plan.earliest.before_blake3 == ABSENT_FILE_DIGEST;
    let pre_bytes = load_target_bytes(storage, &plan.earliest)?;
    // Save pre-rewind safety snapshot BEFORE mutating disk so the user can undo this rewind.
    let safety = storage.save_workspace_checkpoint(
        thread_id.to_owned(),
        None,
        None,
        plan.file_path.clone(),
        digest.to_owned(),
        plan.earliest.before_blake3.clone(),
        disk_bytes.unwrap_or(&[]).to_vec(),
    )?;
    if target_absent {
        if disk_bytes.is_some() {
            unlink_confined_file(workspace_root, Path::new(&plan.file_path)).map_err(|_| {
                BistreError::with_detail(DiagnosticKey::InternalError, "rewind_remove_failed")
            })?;
        }
        return Ok(safety.id);
    }
    let _canon = verify_no_reparse_ancestors(workspace_root, &plan.file_path)?;
    if let Some(parent) = Path::new(&plan.file_path)
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
    {
        dir.create_dir_all(parent).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InternalError, "rewind_parent_create")
        })?;
    }
    atomic_write_in_workspace(workspace_root, dir, &plan.file_path, &pre_bytes)?;
    Ok(safety.id)
}

#[cfg(test)]
#[path = "rewind_tests.rs"]
mod tests;
