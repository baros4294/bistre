//! Checkpoint selection, path normalization, conflict detection, and file-plan ordering.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

use bistre_protocol::{BistreError, BistreResult, CheckpointMetadata, DiagnosticKey, RewindTarget};
use bistre_storage::StorageHandle;

use crate::tools::dispatch::compute_unified_diff;
use crate::tools::secret_paths::is_forbidden_secret_path;

const MAX_REWIND_CHECKPOINTS: u32 = 500;

pub(super) struct FilePlan {
    pub(super) path_key: String,
    pub(super) file_path: String,
    pub(super) earliest: CheckpointMetadata,
    pub(super) latest_agent_after: String,
    pub(super) latest_seq: usize,
    pub(super) checkpoint_ids: Vec<String>,
}

pub(super) fn has_active_workspace_root(workspace_roots: &[PathBuf]) -> bool {
    workspace_roots
        .first()
        .is_some_and(|r| !r.as_os_str().is_empty())
}

pub(super) fn resolve_checkpoint_target<'a>(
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

pub(super) fn utf8_unified_diff(from: &[u8], to: &[u8]) -> Option<String> {
    match (std::str::from_utf8(from), std::str::from_utf8(to)) {
        (Ok(a), Ok(b)) => Some(compute_unified_diff(a, b)),
        _ => None,
    }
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

pub(super) fn build_file_plans_with_case_fold(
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
    let selected = select_target_indices(storage, thread_id, target, &all, case_insensitive)?;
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

fn select_target_indices(
    storage: &StorageHandle,
    thread_id: &str,
    target: &RewindTarget,
    all: &[CheckpointMetadata],
    case_insensitive: bool,
) -> BistreResult<Vec<usize>> {
    match target {
        RewindTarget::Turn { node_id } => {
            select_turn_checkpoint_indices(storage, thread_id, node_id, all)
        }
        RewindTarget::Checkpoint { checkpoint_id } => {
            let key_of =
                |p: &str| crate::tools::normalize_rel_key_with_case_fold(p, case_insensitive);
            let (start, target_key) = all
                .iter()
                .enumerate()
                .find(|(_, cp)| cp.id == *checkpoint_id)
                .map(|(i, cp)| (i, key_of(&cp.file_path)))
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            Ok(all
                .iter()
                .enumerate()
                .skip(start)
                .filter(|(_, cp)| key_of(&cp.file_path) == target_key)
                .map(|(i, _)| i)
                .collect())
        }
    }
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
