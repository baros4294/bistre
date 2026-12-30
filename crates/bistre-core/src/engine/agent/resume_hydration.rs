//! Durable run resume hydration, pending tool batch reconstruction, and parked run cancellation.

use std::collections::HashSet;
use std::sync::Arc;

use bistre_protocol::{NodeRole, RunStatus};
use bistre_storage::{StorageHandle, ToolIntentState};
use tokio::sync::broadcast;

use crate::engine::execution_target::ExecutionTargetDeps;
use crate::engine::run_machine::interpreter::{RunMachineHydration, RunResumeTarget};
use crate::replay_policy::{StoredToolCall, parse_turn_wire_meta};
use crate::{AgentRunRecord, BistreResult, NodeRecord};

pub(super) type PreparedAutoResume = (
    crate::engine::engine_queries::PreparedTurn,
    AgentRunRecord,
    String,
    RunMachineHydration,
);

pub(super) fn prepare_auto_resume_blocking(
    deps: &ExecutionTargetDeps,
    run_id: &str,
    thread_id: &str,
) -> BistreResult<Option<PreparedAutoResume>> {
    let Some(durable_run) = deps.storage.get_agent_run(run_id)? else {
        return Ok(None);
    };
    if !durable_run.status.is_resumable() {
        return Ok(None);
    }
    let turn = deps.prepare_thread_turn(thread_id, (None, None))?;
    let nodes = deps.storage.list_nodes(thread_id)?;
    let parent_node_id = resolve_latest_branch_node(&nodes, durable_run.root_node_id.as_deref())
        .ok_or_else(|| crate::tool_spill::err_not_found("missing_root_node_for_auto_resume"))?;
    let resume_target = build_resume_target(&deps.storage, &durable_run, &nodes)?;
    let hydration =
        RunMachineHydration::from_run_with_target(&deps.storage, &durable_run, resume_target)?;
    Ok(Some((turn, durable_run, parent_node_id, hydration)))
}

fn build_resume_target(
    storage: &StorageHandle,
    run: &AgentRunRecord,
    nodes: &[NodeRecord],
) -> BistreResult<RunResumeTarget> {
    if run.status == RunStatus::BackoffWait
        && let Some(retry_after_ms) = run.retry_after_ms
    {
        return Ok(RunResumeTarget::BackoffWait { retry_after_ms });
    }
    let intents = storage.list_tool_execution_intents(&run.id)?;
    let committed_results: HashSet<String> = nodes
        .iter()
        .filter(|node| node.role == NodeRole::Tool)
        .filter_map(|node| {
            parse_turn_wire_meta(node.provider_meta_json.as_deref())
                .tool_result
                .map(|result| result.call_id)
        })
        .collect();
    let pending_ids: HashSet<&str> = intents
        .iter()
        .filter(|intent| {
            intent.state == ToolIntentState::Pending
                && !committed_results.contains(&intent.tool_call_id)
        })
        .map(|intent| intent.tool_call_id.as_str())
        .collect();
    if pending_ids.is_empty() {
        return Ok(RunResumeTarget::StartStep);
    }
    if let Some((assistant_node_id, calls)) = reconstruct_pending_tool_batch(nodes, &pending_ids) {
        return Ok(RunResumeTarget::ReplayToolBatch {
            assistant_node_id,
            calls,
        });
    }
    Ok(RunResumeTarget::StartStep)
}

fn reconstruct_pending_tool_batch(
    nodes: &[NodeRecord],
    pending_ids: &HashSet<&str>,
) -> Option<(String, Vec<StoredToolCall>)> {
    for node in nodes.iter().rev() {
        if node.role != NodeRole::Assistant {
            continue;
        }
        let meta = parse_turn_wire_meta(node.provider_meta_json.as_deref());
        let calls: Vec<StoredToolCall> = meta
            .tool_calls
            .into_iter()
            .filter(|call| pending_ids.contains(call.call_id.as_str()))
            .collect();
        if !calls.is_empty() {
            return Some((node.id.clone(), calls));
        }
    }
    None
}

/// Cancels any non-live parked active runs (`WaitingApproval`, `SleepPaused`, `BackoffWait`,
/// `IndeterminateHalt`), clearing `retry_after_ms` and transitioning unfinished tool intents to
/// `ToolIntentState::Failed`.
pub(super) async fn cancel_parked_runs_for_thread_async(
    storage: &Arc<StorageHandle>,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    thread_id: &str,
    now_ms: i64,
) -> BistreResult<bool> {
    let events_tx = events_tx.clone();
    let thread_id = thread_id.to_owned();
    crate::off_worker::off_worker(storage, move |st| {
        cancel_parked_runs_for_thread(st, &events_tx, &thread_id, now_ms)
    })
    .await
}

/// Cancels any non-live parked active runs (`WaitingApproval`, `SleepPaused`, `BackoffWait`,
/// `IndeterminateHalt`), clearing `retry_after_ms` and transitioning unfinished tool intents to
/// `ToolIntentState::Failed`.
pub(super) fn cancel_parked_runs_for_thread(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    thread_id: &str,
    now_ms: i64,
) -> BistreResult<bool> {
    let mut cancelled_any = false;
    for run in storage.list_agent_runs(Some(thread_id), true, 10)? {
        if !run.status.is_parked_cancellable() {
            continue;
        }
        let transitioned = crate::run_machine::transitions::transition_non_terminal_run_emitting(
            storage,
            events_tx,
            Some(thread_id.to_owned()),
            &run.id,
            crate::AgentRunUpdate {
                status: Some(RunStatus::Cancelled),
                retry_after_ms: Some(None),
                ..crate::AgentRunUpdate::default()
            },
            true,
        )?;
        if transitioned.is_none() {
            continue;
        }
        for intent in storage.list_tool_execution_intents(&run.id)? {
            if matches!(
                intent.state,
                ToolIntentState::Pending
                    | ToolIntentState::Executing
                    | ToolIntentState::Indeterminate
            ) {
                storage.transition_tool_execution_intent(
                    intent.run_id,
                    intent.tool_call_id,
                    ToolIntentState::Failed,
                    now_ms,
                )?;
            }
        }
        cancelled_any = true;
    }
    Ok(cancelled_any)
}

pub(crate) fn resolve_latest_branch_node(
    nodes: &[NodeRecord],
    root_id: Option<&str>,
) -> Option<String> {
    let Some(root) = root_id else {
        return nodes.last().map(|n| n.id.clone());
    };
    if !nodes.iter().any(|node| node.id == root) {
        return None;
    }
    let mut reachable = HashSet::new();
    reachable.insert(root);
    let mut latest = root.to_owned();
    for node in nodes {
        if node
            .parent_id
            .as_deref()
            .is_some_and(|parent| reachable.contains(parent))
        {
            reachable.insert(node.id.as_str());
            latest.clone_from(&node.id);
        }
    }
    Some(latest)
}

pub(super) async fn fail_auto_resume_async(
    storage: Arc<StorageHandle>,
    events_tx: broadcast::Sender<crate::BroadcastEvent>,
    run_id: String,
    thread_id: String,
    err: crate::BistreError,
) {
    if let Err(join_err) = crate::off_worker::blocking(move || {
        fail_auto_resume_with(&storage, &events_tx, &run_id, &thread_id, &err);
        Ok(())
    })
    .await
    {
        crate::events::warn_err(
            &join_err,
            "failed to offload auto-resume failure transition",
        );
    }
}

pub(super) fn fail_auto_resume_with(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    run_id: &str,
    thread_id: &str,
    err: &crate::BistreError,
) {
    if let Err(tx_err) = crate::run_machine::transitions::transition_non_terminal_run_emitting(
        storage,
        events_tx,
        Some(thread_id.to_owned()),
        run_id,
        crate::AgentRunUpdate {
            status: Some(RunStatus::Failed),
            error_key: Some(Some(err.key.as_key().to_owned())),
            ..crate::AgentRunUpdate::default()
        },
        true,
    ) {
        crate::events::warn_err(
            &tx_err,
            "failed to transition unspawnable auto-resumed run to Failed",
        );
    }
}
