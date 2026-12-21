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
use cap_std::ambient_authority;
use cap_std::fs::Dir;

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

enum DiskState {
    Present(Vec<u8>, String),
    Absent,
}

impl DiskState {
    fn digest(&self) -> &str {
        match self {
            Self::Present(_, d) => d.as_str(),
            Self::Absent => ABSENT_FILE_DIGEST,
        }
    }

    fn bytes(&self) -> &[u8] {
        match self {
            Self::Present(b, _) => b.as_slice(),
            Self::Absent => &[],
        }
    }
}

/// Computes a diff-backed, conflict-checked preview for a turn or single-checkpoint rewind
/// without mutating disk or conversation state.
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
            files: Vec::new(),
            total_checkpoints: 0,
            has_conflicts: false,
            active_run_blocking,
        });
    }
    let (plans, total_checkpoints) = build_file_plans(storage, thread_id, target)?;
    let mut files = Vec::with_capacity(plans.len());
    let mut has_conflicts = false;
    for plan in plans {
        if let Some(preview) = build_file_preview(storage, workspace_root, &plan)? {
            has_conflicts |= preview.has_external_conflict;
            files.push(preview);
        }
    }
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
        return Ok(RewindExecutionResult {
            restored_files: Vec::new(),
            skipped_files: Vec::new(),
            safety_checkpoint_ids: Vec::new(),
            conversation_rewound: false,
        });
    }
    let (plans, _) = build_file_plans(storage, thread_id, target)?;
    let dir = Dir::open_ambient_dir(workspace_root, ambient_authority())
        .map_err(|_| BistreError::with_detail(DiagnosticKey::StorageNotFound, "workspace_open"))?;

    let mut restored_files = Vec::new();
    let mut skipped_files = Vec::new();
    let mut safety_checkpoint_ids = Vec::new();

    for plan in &plans {
        if skip_paths.contains(&plan.file_path) {
            skipped_files.push(plan.file_path.clone());
            continue;
        }
        let disk = read_disk_state(workspace_root, &plan.file_path)?;
        let conflict = has_external_conflict(&disk, plan);
        if conflict && !overwrite_conflicts.contains(&plan.file_path) {
            return Err(BistreError::with_detail(
                DiagnosticKey::ToolStaleRead,
                "file_changed_since_tool",
            ));
        }
        if disk.digest() == plan.earliest.before_blake3 {
            continue;
        }
        let safety_id =
            apply_single_file_restore(storage, workspace_root, &dir, thread_id, plan, &disk)?;
        safety_checkpoint_ids.push(safety_id);
        restored_files.push(plan.file_path.clone());
    }

    Ok(RewindExecutionResult {
        restored_files,
        skipped_files,
        safety_checkpoint_ids,
        conversation_rewound: false,
    })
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
    let target = RewindTarget::Checkpoint {
        checkpoint_id: cp.id.clone(),
    };
    let empty = HashSet::new();
    let _result = execute_workspace_rewind(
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
    let selected_indices = match target {
        RewindTarget::Turn { node_id } => {
            select_turn_checkpoint_indices(storage, thread_id, node_id, &all)?
        }
        RewindTarget::Checkpoint { checkpoint_id } => {
            select_single_checkpoint_indices(checkpoint_id, &all)?
        }
    };
    let total = u32::try_from(selected_indices.len()).unwrap_or(u32::MAX);
    let mut latest_agent_by_path: HashMap<String, String> = HashMap::new();
    for cp in &all {
        if !cp.after_blake3.is_empty() {
            latest_agent_by_path.insert(cp.file_path.clone(), cp.after_blake3.clone());
        }
    }

    let mut by_path: HashMap<String, FilePlan> = HashMap::new();
    for idx in selected_indices {
        let Some(cp) = all.get(idx) else {
            continue;
        };
        if is_forbidden_secret_path(&cp.file_path) {
            return Err(BistreError::with_detail(
                DiagnosticKey::ToolTierBlocked,
                "tier3_secret_path_blocked",
            ));
        }
        let latest_after = latest_agent_by_path
            .get(&cp.file_path)
            .cloned()
            .unwrap_or_else(|| cp.after_blake3.clone());
        by_path
            .entry(cp.file_path.clone())
            .and_modify(|entry| {
                entry.latest_seq = idx;
                entry.checkpoint_ids.push(cp.id.clone());
            })
            .or_insert_with(|| FilePlan {
                file_path: cp.file_path.clone(),
                earliest: cp.clone(),
                latest_agent_after: latest_after,
                latest_seq: idx,
                checkpoint_ids: vec![cp.id.clone()],
            });
    }

    let mut plans: Vec<FilePlan> = by_path.into_values().collect();
    // Reverse chronological order: most recently mutated files are restored/deleted first.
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
    let target_node = nodes
        .iter()
        .find(|n| n.id == target_node_id)
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
    let target_created_ms = target_node.created_at_ms;
    let descendants = collect_descendant_ids(&nodes, target_node_id);

    let runs = storage.list_agent_runs(Some(thread_id), false, MAX_REWIND_CHECKPOINTS)?;
    let matched_runs: HashSet<&str> = runs
        .iter()
        .filter(|r| {
            r.root_node_id
                .as_deref()
                .is_some_and(|root| descendants.contains(root))
        })
        .map(|r| r.id.as_str())
        .collect();

    let mut indices = Vec::new();
    for (idx, cp) in all.iter().enumerate() {
        let matched = match (cp.node_id.as_deref(), cp.run_id.as_deref()) {
            (Some(nid), _) => descendants.contains(nid),
            (None, Some(rid)) => matched_runs.contains(rid),
            (None, None) => cp.created_at_ms >= target_created_ms,
        };
        if matched {
            indices.push(idx);
        }
    }
    Ok(indices)
}

fn select_single_checkpoint_indices(
    checkpoint_id: &str,
    all: &[CheckpointMetadata],
) -> BistreResult<Vec<usize>> {
    let start_idx = all
        .iter()
        .position(|cp| cp.id == checkpoint_id)
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
    let file_path = all
        .get(start_idx)
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?
        .file_path
        .as_str();
    let indices = all
        .iter()
        .enumerate()
        .skip(start_idx)
        .filter(|(_, cp)| cp.file_path == file_path)
        .map(|(idx, _)| idx)
        .collect();
    Ok(indices)
}

fn collect_descendant_ids(nodes: &[bistre_protocol::NodeRecord], root_id: &str) -> HashSet<String> {
    let mut children: HashMap<&str, Vec<&str>> = HashMap::new();
    for node in nodes {
        if let Some(parent) = node.parent_id.as_deref() {
            children.entry(parent).or_default().push(node.id.as_str());
        }
    }
    let mut out = HashSet::new();
    let mut stack = vec![root_id];
    while let Some(id) = stack.pop() {
        if out.insert(id.to_owned())
            && let Some(kids) = children.get(id)
        {
            stack.extend(kids.iter().copied());
        }
    }
    out
}

fn read_disk_state(workspace_root: &Path, rel_path: &str) -> BistreResult<DiskState> {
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
            Ok(DiskState::Present(bytes, digest))
        }
        Err(err) if err.key == DiagnosticKey::StorageNotFound => Ok(DiskState::Absent),
        Err(err) => Err(err),
    }
}

fn has_external_conflict(disk: &DiskState, plan: &FilePlan) -> bool {
    let current = disk.digest();
    if current == plan.earliest.before_blake3 {
        return false;
    }
    if plan.latest_agent_after.is_empty() {
        return false;
    }
    current != plan.latest_agent_after
}

fn build_file_preview(
    storage: &StorageHandle,
    workspace_root: &Path,
    plan: &FilePlan,
) -> BistreResult<Option<RewindFilePreview>> {
    let disk = read_disk_state(workspace_root, &plan.file_path)?;
    let target_absent = plan.earliest.before_blake3 == ABSENT_FILE_DIGEST;
    if disk.digest() == plan.earliest.before_blake3 {
        return Ok(None);
    }
    let pre_bytes = if target_absent {
        Vec::new()
    } else {
        storage
            .get_checkpoint_blob(&plan.earliest.id)?
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?
    };

    let action = if target_absent {
        RewindFileAction::Delete
    } else if matches!(disk, DiskState::Absent) {
        RewindFileAction::Recreate
    } else {
        RewindFileAction::Restore
    };

    let (diff_text, is_binary) = match (
        std::str::from_utf8(disk.bytes()),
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
        has_external_conflict: has_external_conflict(&disk, plan),
        current_blake3: disk.digest().to_owned(),
        expected_blake3: plan.latest_agent_after.clone(),
        target_blake3: plan.earliest.before_blake3.clone(),
        checkpoint_ids: plan.checkpoint_ids.clone(),
    }))
}

fn apply_single_file_restore(
    storage: &StorageHandle,
    workspace_root: &Path,
    dir: &Dir,
    thread_id: &str,
    plan: &FilePlan,
    disk: &DiskState,
) -> BistreResult<String> {
    if is_forbidden_secret_path(&plan.file_path) {
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolTierBlocked,
            "tier3_secret_path_blocked",
        ));
    }
    let target_absent = plan.earliest.before_blake3 == ABSENT_FILE_DIGEST;
    let pre_bytes = if target_absent {
        Vec::new()
    } else {
        storage
            .get_checkpoint_blob(&plan.earliest.id)?
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?
    };

    // Save pre-rewind safety snapshot BEFORE mutating disk so the user can undo this rewind.
    let safety = storage.save_workspace_checkpoint(
        thread_id.to_owned(),
        None,
        None,
        plan.file_path.clone(),
        disk.digest().to_owned(),
        plan.earliest.before_blake3.clone(),
        disk.bytes().to_vec(),
    )?;

    if target_absent {
        if matches!(disk, DiskState::Present(_, _)) {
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
