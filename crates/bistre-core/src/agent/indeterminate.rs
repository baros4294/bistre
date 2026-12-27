//! Explicit user reconciliation for `INDETERMINATE_HALT` durable runs.

use std::collections::HashSet;

use crate::durability::build_tool_result_meta;
use crate::engine::agent::resolve_latest_branch_node;
use crate::engine::run_machine::recovery::is_indeterminate_tool_step;
use crate::engine::run_machine::transitions::transition_agent_run_emitting;
use crate::events::emit;
use crate::replay_policy::{StoredToolCall, parse_turn_wire_meta};
use bistre_protocol::{
    AgentRunRecord, BistreResult, DiagnosticKey, EngineEvent, NodeRecord, NodeRole, RunStatus,
    RunStepRecord, ToolRiskTier,
};
use bistre_storage::{
    AgentRunUpdate, AtomicToolPostDispatch, StorageHandle, ToolExecutionIntent, ToolIntentState,
    ToolStepSettlement,
};
use tokio::sync::broadcast;

/// Resolves an `INDETERMINATE_HALT` run after explicit user reconciliation
/// (`confirm_completed` or `retry`).
pub(crate) fn resolve_indeterminate_run(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    run_id: &str,
    confirm_completed: bool,
) -> BistreResult<AgentRunRecord> {
    let run = storage
        .get_agent_run(run_id)?
        .ok_or_else(|| bistre_protocol::BistreError::new(DiagnosticKey::StorageNotFound))?;
    if run.status != RunStatus::IndeterminateHalt {
        return Err(crate::tool_spill::err_invalid("run_not_indeterminate"));
    }
    ensure_wallet_allows_reconcile(storage)?;

    let steps = storage.list_run_steps(run_id)?;
    let intents = storage.list_tool_execution_intents(run_id)?;
    let now_ms = crate::turn_context::utc_now_unix_ms();
    let (next_step_status, reconciled_json, next_intent_state) = if confirm_completed {
        (
            "confirmed_by_user",
            "{\"reconciled\":\"confirmed_completed\"}",
            ToolIntentState::Completed,
        )
    } else {
        (
            "retry_authorized",
            "{\"reconciled\":\"retry_authorized\"}",
            ToolIntentState::Pending,
        )
    };
    let indeterminate_intents: Vec<_> = intents
        .iter()
        .filter(|intent| {
            !intent.replay_safe
                && matches!(
                    intent.state,
                    ToolIntentState::Executing | ToolIntentState::Indeterminate
                )
        })
        .collect();
    let settled_step_ids = if confirm_completed && !indeterminate_intents.is_empty() {
        settle_confirmed_indeterminate_intents(
            storage,
            events_tx,
            &run,
            &steps,
            &indeterminate_intents,
            (next_step_status, reconciled_json),
            now_ms,
        )?
    } else {
        for intent in indeterminate_intents {
            storage.transition_tool_execution_intent(
                intent.run_id.clone(),
                intent.tool_call_id.clone(),
                next_intent_state,
                now_ms,
            )?;
        }
        HashSet::new()
    };
    for step in steps
        .iter()
        .filter(|s| is_indeterminate_tool_step(s) && !settled_step_ids.contains(&s.id))
    {
        storage.complete_run_step(
            step.id.clone(),
            next_step_status.to_owned(),
            reconciled_json.to_owned(),
            0,
        )?;
    }

    let patch = AgentRunUpdate {
        status: Some(RunStatus::Running),
        error_key: Some(None),
        ..AgentRunUpdate::default()
    };
    transition_agent_run_emitting(storage, events_tx, Some(run.thread_id), run_id, patch, true)
}

fn ensure_wallet_allows_reconcile(storage: &StorageHandle) -> BistreResult<()> {
    let settings = storage
        .load_settings()
        .map_err(|err| crate::tool_spill::err_wallet(err.key.as_key()))?;
    let spent_today = storage
        .sum_wallet_spend_since_micros(crate::turn_context::utc_day_start_unix_ms())
        .map_err(|err| crate::tool_spill::err_wallet(err.key.as_key()))?;
    if settings
        .wallet_daily_ceiling_micros
        .is_some_and(|cap| spent_today >= cap)
    {
        return Err(bistre_protocol::BistreError::new(
            DiagnosticKey::WalletCeilingExceeded,
        ));
    }
    Ok(())
}

fn settle_confirmed_indeterminate_intents(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    run: &AgentRunRecord,
    steps: &[RunStepRecord],
    indeterminate_intents: &[&ToolExecutionIntent],
    (next_step_status, reconciled_json): (&str, &str),
    now_ms: i64,
) -> BistreResult<HashSet<String>> {
    let mut settled_step_ids = HashSet::new();
    let nodes = storage.list_nodes(&run.thread_id)?;
    let existing_results: HashSet<String> = nodes
        .iter()
        .filter(|n| n.role == NodeRole::Tool)
        .filter_map(|n| {
            parse_turn_wire_meta(n.provider_meta_json.as_deref())
                .tool_result
                .map(|r| r.call_id)
        })
        .collect();
    let mut parent_id = resolve_latest_branch_node(&nodes, run.root_node_id.as_deref());
    for intent in indeterminate_intents {
        if existing_results.contains(&intent.tool_call_id) {
            storage.transition_tool_execution_intent(
                intent.run_id.clone(),
                intent.tool_call_id.clone(),
                ToolIntentState::Completed,
                now_ms,
            )?;
            continue;
        }
        let matched_step = steps
            .iter()
            .rev()
            .find(|s| s.idempotency_key == intent.idempotency_key && is_indeterminate_tool_step(s));
        let (tool_name, risk_tier) =
            resolve_confirmed_tool_info(matched_step, &nodes, &intent.tool_call_id);
        let step = matched_step.map_or(ToolStepSettlement::Skip, |s| {
            settled_step_ids.insert(s.id.clone());
            ToolStepSettlement::UpdateExisting {
                step_id: s.id.clone(),
                status: next_step_status.to_owned(),
                output_json: reconciled_json.to_owned(),
                duration_ms: 0,
            }
        });
        parent_id = Some(commit_confirmed_tool_node(
            storage,
            events_tx,
            run,
            parent_id.clone(),
            (&intent.tool_call_id, &tool_name, risk_tier),
            step,
            now_ms,
        )?);
    }
    Ok(settled_step_ids)
}

fn commit_confirmed_tool_node(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    run: &AgentRunRecord,
    parent_id: Option<String>,
    (tool_call_id, tool_name, risk_tier): (&str, &str, ToolRiskTier),
    step: ToolStepSettlement,
    now_ms: i64,
) -> BistreResult<String> {
    let call = StoredToolCall {
        call_id: tool_call_id.to_owned(),
        name: tool_name.to_owned(),
        arguments_json: String::new(),
        thought_signature: None,
    };
    let meta = build_tool_result_meta(
        &run.id,
        &call,
        risk_tier,
        false,
        Vec::new(),
        None,
        None,
        0,
        now_ms,
    );
    let content = format!(
        "User confirmed tool `{tool_name}` already completed before interruption; do not re-run this side effect."
    );
    let node = storage.commit_tool_post_dispatch(AtomicToolPostDispatch {
        run_id: run.id.clone(),
        thread_id: run.thread_id.clone(),
        parent_id,
        tool_call_id: tool_call_id.to_owned(),
        intent_state: Some(ToolIntentState::Completed),
        step,
        node_content: content,
        provider_meta_json: Some(meta),
        now_ms,
    })?;
    let node_id = node.id.clone();
    emit(events_tx, EngineEvent::NodeCommitted { node });
    Ok(node_id)
}

fn resolve_confirmed_tool_info(
    matched_step: Option<&RunStepRecord>,
    nodes: &[NodeRecord],
    call_id: &str,
) -> (String, ToolRiskTier) {
    if let Some(step) = matched_step {
        return (step.tool_name.clone(), step.risk_tier);
    }
    let from_node = nodes
        .iter()
        .rev()
        .filter(|n| n.role == NodeRole::Assistant)
        .find_map(|n| {
            parse_turn_wire_meta(n.provider_meta_json.as_deref())
                .tool_calls
                .into_iter()
                .find(|c| c.call_id == call_id)
                .map(|c| c.name)
        });
    (
        from_node.unwrap_or_else(|| call_id.to_owned()),
        ToolRiskTier::Tier2ExternalSideEffect,
    )
}
