//! Shared subagent worktree operations (preview, serialized apply, discard, conflict diff)
//! used by both `InProcessEngine` UI RPCs and the parent-agent `subagent_worktree` tool.

use std::collections::HashSet;
use std::path::{Path, PathBuf};

use bistre_protocol::{
    AgentRunRecord, BistreError, BistreResult, DiagnosticKey, EngineEvent, RunStatus as S,
    ToolRiskTier, WorktreeConflictResult, WorktreePreviewResult,
};
use bistre_storage::{AgentRunUpdate, StorageHandle};
use serde_json::Value;
use tokio::sync::broadcast;

use crate::agent::delegate::HelperRunOutcome;
use crate::agent::subagent::control::is_owned_descendant;
use crate::agent::subagent::worktree::{
    SUBAGENT_WORKTREES_DIR, SubagentWorktreeState, WorktreeApplyOutcome as Outcome,
    apply_or_check_worktree_diff, cleanup_subagent_worktree, preview_worktree_diff,
    require_base_commit_sha,
};
use crate::engine::run_machine::interpreter::persist_status_patch;
use crate::engine::run_machine::transitions::transition_agent_run;
use crate::engine_runs::StreamServices;
use crate::events::{emit, note_write};
use crate::tool_spill::{err_invalid, err_not_found};
use crate::tools::ToolExecutionOutput;

/// JSON schema for the parent orchestrator's `subagent_worktree` tool.
pub(crate) fn subagent_worktree_schema() -> Value {
    serde_json::from_str(r#"{"name":"subagent_worktree","description":"Inspect, apply, or discard a finished child subagent's isolated worktree. Applies are serialized per workspace root.","parameters":{"type":"object","properties":{"sub_run_id":{"type":"string","description":"Target child subagent run ID."},"action":{"type":"string","enum":["preview","apply","discard"],"description":"preview: inspect unified diff and changed files; apply: apply diff to workspace through merge lock; discard: remove worktree without applying."}},"required":["sub_run_id","action"]}}"#).unwrap_or(Value::Null)
}

pub(crate) fn wt_result(
    sub_run_id: String,
    status: S,
    (applied, discarded): (bool, bool),
    unified_diff: Option<String>,
    message: impl Into<String>,
) -> WorktreeConflictResult {
    WorktreeConflictResult {
        sub_run_id,
        status,
        applied,
        discarded,
        unified_diff,
        message: message.into(),
    }
}

pub(crate) fn state_for(
    run: &AgentRunRecord,
    repo_root: &Path,
    wt_dir: &Path,
) -> BistreResult<SubagentWorktreeState> {
    Ok(SubagentWorktreeState {
        sub_run_id: run.id.clone(),
        source_root: repo_root.display().to_string(),
        worktree_path: wt_dir.display().to_string(),
        base_commit_sha: require_base_commit_sha(run.base_commit_sha.as_deref())?,
    })
}

pub(crate) fn resolve_subagent_worktree(
    storage: &StorageHandle,
    data_dir: &Path,
    sub_run_id: &str,
    fallback_data_dir: bool,
) -> BistreResult<(AgentRunRecord, SubagentWorktreeState)> {
    let run = storage
        .get_agent_run(sub_run_id)?
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
    let roots = crate::agent_context::workspace_roots_for(storage, Some(&run.thread_id));
    let repo_root = match roots.first().cloned() {
        Some(root) => root,
        None if fallback_data_dir => data_dir.to_path_buf(),
        None => return Err(err_not_found("no_workspace")),
    };
    let default_wt = || {
        data_dir
            .join(SUBAGENT_WORKTREES_DIR)
            .join(format!("wt-{sub_run_id}"))
    };
    let wt_dir = run
        .worktree_path
        .as_deref()
        .filter(|p| !p.trim().is_empty())
        .map_or_else(default_wt, PathBuf::from);
    let state = state_for(&run, &repo_root, &wt_dir)?;
    Ok((run, state))
}

fn cleanup_state(state: &SubagentWorktreeState) -> impl Future<Output = BistreResult<()>> + '_ {
    cleanup_subagent_worktree(
        Path::new(&state.source_root),
        Path::new(&state.worktree_path),
    )
}

#[expect(
    clippy::option_option,
    reason = "Tri-state conflict_diff patch: None = preserve, Some(None) = clear, Some(Some(diff)) = set."
)]
fn emit_status(
    st: &StorageHandle,
    tx: &broadcast::Sender<EngineEvent>,
    id: &str,
    status: S,
    stop_reason: Option<&str>,
    conflict_diff: Option<Option<String>>,
) -> BistreResult<()> {
    let patch = AgentRunUpdate {
        status: Some(status),
        stop_reason: stop_reason.map(|s| Some(s.to_owned())),
        conflict_diff,
        ..AgentRunUpdate::default()
    };
    emit(
        tx,
        EngineEvent::RunStateChanged {
            run: transition_agent_run(st, id, patch)?,
        },
    );
    Ok(())
}

pub(crate) async fn preview_subagent_worktree(
    storage: &StorageHandle,
    data_dir: &Path,
    sub_run_id: String,
) -> BistreResult<WorktreePreviewResult> {
    let (run, state) = resolve_subagent_worktree(storage, data_dir, &sub_run_id, true)?;
    let p = preview_worktree_diff(&state).await?;
    Ok(WorktreePreviewResult {
        sub_run_id,
        status: run.status,
        unified_diff: p.unified_diff,
        files_changed: p.files_changed,
        worktree_path: Some(state.worktree_path),
    })
}

pub(crate) async fn get_subagent_conflict_diff(
    storage: &StorageHandle,
    data_dir: &Path,
    sub_run_id: String,
) -> BistreResult<WorktreeConflictResult> {
    let (run, state) = resolve_subagent_worktree(storage, data_dir, &sub_run_id, true)?;
    let diff = match run.conflict_diff.filter(|d| !d.trim().is_empty()) {
        Some(saved) => Some(saved),
        None => {
            Some(preview_worktree_diff(&state).await?.unified_diff).filter(|d| !d.trim().is_empty())
        }
    };
    Ok(wt_result(
        sub_run_id,
        run.status,
        (false, false),
        diff,
        "Loaded subagent conflict diff.",
    ))
}

pub(crate) async fn apply_subagent_worktree(
    st: &StorageHandle,
    tx: &broadcast::Sender<EngineEvent>,
    scheduler: &crate::agent::subagent::AdaptiveScheduler,
    data_dir: &Path,
    id: String,
) -> BistreResult<WorktreeConflictResult> {
    let (_, state) = resolve_subagent_worktree(st, data_dir, &id, false)?;
    let lock = scheduler.merge_lock(Path::new(&state.source_root));
    let _guard = lock.lock().await;
    let (diff, msg) = match apply_or_check_worktree_diff(&state, true).await? {
        Outcome::Clean { unified_diff, .. } => {
            (Some(unified_diff), "Applied subagent worktree diff.")
        }
        Outcome::NoChanges => (None, "No changes to apply."),
        Outcome::ConflictPreserved {
            unified_diff: d,
            reason,
        } => {
            emit_status(
                st,
                tx,
                &id,
                S::ConflictPreserved,
                None,
                Some(Some(d.clone())),
            )?;
            return Ok(wt_result(
                id,
                S::ConflictPreserved,
                (false, false),
                Some(d),
                reason,
            ));
        }
    };
    cleanup_state(&state).await?;
    emit_status(st, tx, &id, S::Completed, None, Some(None))?;
    Ok(wt_result(id, S::Completed, (true, false), diff, msg))
}

pub(crate) async fn discard_subagent_worktree(
    st: &StorageHandle,
    tx: &broadcast::Sender<EngineEvent>,
    scheduler: &crate::agent::subagent::AdaptiveScheduler,
    data_dir: &Path,
    id: String,
) -> BistreResult<WorktreeConflictResult> {
    let (_, state) = resolve_subagent_worktree(st, data_dir, &id, true)?;
    let lock = scheduler.merge_lock(Path::new(&state.source_root));
    let guard = lock.lock().await;
    cleanup_state(&state).await?;
    drop(guard);
    emit_status(
        st,
        tx,
        &id,
        S::Cancelled,
        Some("worktree_discarded"),
        Some(None),
    )?;
    Ok(wt_result(
        id,
        S::Cancelled,
        (false, true),
        None,
        "Discarded subagent worktree.",
    ))
}

/// Dispatches the parent-agent `subagent_worktree` tool call after verifying ownership.
pub(crate) async fn dispatch_subagent_worktree_tool(
    st: &StorageHandle,
    svc: &StreamServices,
    tx: &broadcast::Sender<EngineEvent>,
    thread_id: &str,
    run_id: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let id = args
        .get("sub_run_id")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| err_invalid("missing_sub_run_id"))?
        .to_owned();
    let act = args
        .get("action")
        .and_then(Value::as_str)
        .map_or("preview", str::trim)
        .to_ascii_lowercase();
    let run = st
        .get_agent_run(&id)?
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
    if !is_owned_descendant(st, &run, thread_id, run_id)? {
        return Err(BistreError::new(DiagnosticKey::StorageNotFound));
    }
    let (tier, ok, sum, out) = match act.as_str() {
        "preview" => {
            let res = preview_subagent_worktree(st, &svc.data_dir, id).await?;
            let sum = format!("{} files changed", res.files_changed.len());
            let out = serde_json::to_string_pretty(&res).unwrap_or_else(|_| sum.clone());
            (ToolRiskTier::Tier0ReadOnly, true, sum, out)
        }
        "apply" | "discard" => {
            let res = if act == "apply" {
                apply_subagent_worktree(st, tx, &svc.subagent_scheduler, &svc.data_dir, id).await?
            } else {
                discard_subagent_worktree(st, tx, &svc.subagent_scheduler, &svc.data_dir, id)
                    .await?
            };
            let ok = if act == "apply" {
                res.applied || res.status == S::Completed
            } else {
                res.discarded
            };
            let out = serde_json::to_string_pretty(&res).unwrap_or_else(|_| res.message.clone());
            (ToolRiskTier::Tier1ReversibleEdit, ok, res.message, out)
        }
        _ => return Err(err_invalid("unknown_worktree_action")),
    };
    Ok(ToolExecutionOutput::simple(
        "subagent_worktree",
        tier,
        ok,
        sum,
        out,
    ))
}

/// Evaluates a finished child worktree: retains it as `ReviewPending` or `ConflictPreserved`
/// when changes exist (reporting any sibling file overlaps), or cleans it up automatically on
/// failure or empty diff.
pub(crate) async fn finalize_child_worktree_session(
    st: &StorageHandle,
    tx: &broadcast::Sender<EngineEvent>,
    scheduler: &crate::agent::subagent::AdaptiveScheduler,
    sub_run_id: Option<&str>,
    state: Option<&SubagentWorktreeState>,
    out: &mut HelperRunOutcome,
) -> Option<S> {
    let state = state.filter(|_| !out.child_stopped)?;
    let lock = scheduler.merge_lock(Path::new(&state.source_root));
    let guard = lock.lock().await;
    if out.result.is_err() {
        note_write("worktree_cleanup", cleanup_state(state).await);
        return None;
    }
    let (status, conflict_diff, files) = match apply_or_check_worktree_diff(state, false).await {
        Ok(Outcome::ConflictPreserved { unified_diff, .. }) => (
            Some(S::ConflictPreserved),
            Some(Some(unified_diff)),
            Vec::new(),
        ),
        Ok(Outcome::Clean { files_changed, .. }) => {
            (Some(S::ReviewPending), Some(None), files_changed)
        }
        Ok(Outcome::NoChanges) => {
            note_write("worktree_cleanup", cleanup_state(state).await);
            (None, Some(None), Vec::new())
        }
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), "worktree diff check failed");
            return None;
        }
    };
    drop(guard);
    if let Some(srid) = sub_run_id {
        if let Some(warn) =
            detect_sibling_worktree_overlaps(st, srid, Path::new(&state.source_root), &files).await
            && let Ok(ref mut text) = out.result
        {
            if !text.is_empty() {
                text.push_str("\n\n");
            }
            text.push_str(&warn);
        }
        let patch = AgentRunUpdate {
            status: status.filter(|s| *s == S::ConflictPreserved),
            conflict_diff,
            ..AgentRunUpdate::default()
        };
        persist_status_patch(st, Some((tx, None, false)), srid, patch);
    }
    status
}

/// Checks active review/conflict siblings under the same parent for overlapping modified files.
pub(crate) async fn detect_sibling_worktree_overlaps(
    st: &StorageHandle,
    sub_run_id: &str,
    source_root: &Path,
    files_changed: &[String],
) -> Option<String> {
    if files_changed.is_empty() {
        return None;
    }
    let cur = st
        .get_agent_run(sub_run_id)
        .inspect_err(|e| tracing::debug!(key = e.key.as_key(), "overlap lookup run failed"))
        .unwrap_or(None)?;
    let runs = match st.list_agent_runs(Some(&cur.thread_id), false, 64) {
        Ok(runs) => runs,
        Err(e) => {
            tracing::debug!(key = e.key.as_key(), "overlap list runs failed");
            Vec::new()
        }
    };
    let mine: HashSet<&str> = files_changed.iter().map(String::as_str).collect();
    let mut warnings = Vec::new();
    for sib in runs {
        if sib.id == sub_run_id
            || sib.parent_run_id != cur.parent_run_id
            || !matches!(sib.status, S::ReviewPending | S::ConflictPreserved)
        {
            continue;
        }
        let Some(ref wt_path) = sib.worktree_path else {
            continue;
        };
        let Ok(state) = state_for(&sib, source_root, Path::new(wt_path)) else {
            continue;
        };
        if let Ok(prev) = preview_worktree_diff(&state).await {
            let mut shared: Vec<_> = prev
                .files_changed
                .into_iter()
                .filter(|f| mine.contains(f.as_str()))
                .collect();
            shared.sort();
            if !shared.is_empty() {
                warnings.push(format!(
                    "sibling {} also modified: {}",
                    sib.id,
                    shared.join(", ")
                ));
            }
        }
    }
    (!warnings.is_empty()).then(|| format!("[worktree_overlap_warning] {}", warnings.join("; ")))
}
