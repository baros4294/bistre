//! Recovery of runs a restart left unfinished, and per-tool replay safety (Spec 04, ADR-0003,
//! ADR-0013).

use bistre_protocol::{BistreResult, EngineEvent, StoredAttachment, ToolRiskTier};
use bistre_storage::{
    AtomicToolPostDispatch, AtomicToolPreDispatch, StorageHandle, ToolIntentState,
    ToolStepSettlement,
};
use serde::Serialize;
use tokio::sync::broadcast;

use crate::replay_policy::StoredToolCall;

pub(crate) use bistre_protocol::run_machine::{ToolReplaySafety, classify_tool_replay_safety};

/// Input for [`begin_tool_pre_dispatch`].
#[derive(Debug)]
pub struct ToolPreDispatchInput<'a> {
    pub run_id: &'a str,
    pub step_index: u32,
    pub call_id: &'a str,
    pub tool_name: &'a str,
    pub risk_tier: ToolRiskTier,
    pub arguments_json: &'a str,
    pub now_ms: i64,
}

/// Outcome of [`begin_tool_pre_dispatch`] when execution may proceed.
#[derive(Debug)]
pub struct ToolPreDispatchOutcome {
    /// Persisted `run_steps.id`, or `None` when a replay-safe call proceeded fail-open.
    pub step_id: Option<String>,
    pub replay_safe: bool,
}

/// Atomically records the `running` `run_steps` row and `Executing` `tool_execution_intents` row
/// in a single SQLite transaction before tool dispatch.
///
/// Fails closed (`Err`) for non-idempotent tools when the pre-dispatch commit fails; fails open
/// (`Ok` with `step_id: None`) for replay-safe tools.
pub fn begin_tool_pre_dispatch(
    storage: &StorageHandle,
    input: &ToolPreDispatchInput<'_>,
) -> BistreResult<ToolPreDispatchOutcome> {
    let replay_safe = classify_tool_replay_safety(input.tool_name) == ToolReplaySafety::ReplaySafe;
    let idempotency_key = format!("{}:tool:{}", input.run_id, input.call_id);
    let res = storage.commit_tool_pre_dispatch(AtomicToolPreDispatch {
        run_id: input.run_id.to_owned(),
        step_index: input.step_index,
        tool_call_id: input.call_id.to_owned(),
        tool_name: input.tool_name.to_owned(),
        risk_tier: input.risk_tier,
        idempotency_key,
        arguments_json: input.arguments_json.to_owned(),
        replay_safe,
        now_ms: input.now_ms,
    });
    match res {
        Ok(step) => Ok(ToolPreDispatchOutcome {
            step_id: Some(step.id),
            replay_safe,
        }),
        Err(err) if !replay_safe => Err(err),
        Err(err) => {
            crate::events::note_write::<()>("tool_pre_dispatch", Err(err));
            Ok(ToolPreDispatchOutcome {
                step_id: None,
                replay_safe: true,
            })
        }
    }
}

/// Parameters for [`finish_tool_post_dispatch`].
#[derive(Debug)]
pub struct PostDispatchCommit<'a> {
    pub thread_id: &'a str,
    pub run_id: &'a str,
    pub parent_id: &'a str,
    pub call: &'a StoredToolCall,
    pub risk_tier: ToolRiskTier,
    pub intent_state: Option<ToolIntentState>,
    pub step: ToolStepSettlement,
    pub output_text: &'a str,
    pub is_error: bool,
    pub media_attachments: Vec<StoredAttachment>,
    pub diff_text: Option<String>,
    pub checkpoint_id: Option<String>,
    pub duration_ms: i64,
}

#[derive(Serialize)]
struct StoredToolResultRef<'a> {
    call_id: &'a str,
    name: &'a str,
    is_error: bool,
    #[serde(skip_serializing_if = "<[_]>::is_empty")]
    media_attachments: &'a [StoredAttachment],
}

#[derive(Serialize)]
struct ToolResultMetaPayload<'a> {
    run_id: &'a str,
    tool_result: StoredToolResultRef<'a>,
    risk_tier: ToolRiskTier,
    duration_ms: i64,
    recorded_at_ms: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    diff_text: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    checkpoint_id: Option<&'a str>,
}

pub(crate) fn build_tool_result_meta(
    run_id: &str,
    call: &StoredToolCall,
    risk_tier: ToolRiskTier,
    is_error: bool,
    media_attachments: &[StoredAttachment],
    diff_text: Option<&str>,
    checkpoint_id: Option<&str>,
    duration_ms: i64,
    recorded_at_ms: i64,
) -> String {
    let payload = ToolResultMetaPayload {
        run_id,
        tool_result: StoredToolResultRef {
            call_id: &call.call_id,
            name: &call.name,
            is_error,
            media_attachments,
        },
        risk_tier,
        duration_ms,
        recorded_at_ms,
        diff_text,
        checkpoint_id,
    };
    match serde_json::to_string(&payload) {
        Ok(encoded) => encoded,
        Err(err) => {
            tracing::warn!(%err, "failed to serialize tool result metadata");
            "{}".to_owned()
        }
    }
}

/// Atomically commits intent transition, step settlement, `NodeRole::Tool` append, and
/// `EngineEvent::NodeCommitted` event log entry in one SQLite transaction, then broadcasts
/// `NodeCommitted` to live subscribers.
pub fn finish_tool_post_dispatch(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    spec: PostDispatchCommit<'_>,
) -> String {
    let now_ms = crate::turn_context::utc_now_unix_ms();
    let meta = build_tool_result_meta(
        spec.run_id,
        spec.call,
        spec.risk_tier,
        spec.is_error,
        &spec.media_attachments,
        spec.diff_text.as_deref(),
        spec.checkpoint_id.as_deref(),
        spec.duration_ms,
        now_ms,
    );
    match storage.commit_tool_post_dispatch(AtomicToolPostDispatch {
        run_id: spec.run_id.to_owned(),
        thread_id: spec.thread_id.to_owned(),
        parent_id: Some(spec.parent_id.to_owned()),
        tool_call_id: spec.call.call_id.clone(),
        intent_state: spec.intent_state,
        step: spec.step,
        node_content: spec.output_text.to_owned(),
        provider_meta_json: Some(meta),
        now_ms,
    }) {
        Ok((node, cursor)) => {
            let next_id = node.id.clone();
            crate::events::emit_with_cursor(
                events_tx,
                EngineEvent::NodeCommitted { node },
                Some(cursor),
            );
            next_id
        }
        Err(err) => {
            tracing::error!(
                key = err.key.as_key(),
                "failed to commit tool post-dispatch"
            );
            spec.parent_id.to_owned()
        }
    }
}

/// Journals a tool call intent (`Executing`) before external side effects run.
/// Returns `Ok(replay_safe)` if execution may proceed, or `Err(err)` when journaling failed for
/// a non-idempotent tool (fail closed: caller must abort dispatch).
#[cfg(test)]
pub(crate) fn begin_tool_execution_intent(
    storage: &StorageHandle,
    run_id: &str,
    call_id: &str,
    tool_name: &str,
    now_ms: i64,
) -> BistreResult<bool> {
    let replay_safe = classify_tool_replay_safety(tool_name) == ToolReplaySafety::ReplaySafe;
    let idem = format!("{run_id}:tool:{call_id}");
    let res = storage.upsert_tool_execution_intent(bistre_storage::ToolExecutionIntent {
        run_id: run_id.to_owned(),
        tool_call_id: call_id.to_owned(),
        idempotency_key: idem,
        replay_safe,
        state: ToolIntentState::Executing,
        updated_at_ms: now_ms,
    });
    match res {
        Ok(()) => Ok(replay_safe),
        Err(err) if !replay_safe => Err(err),
        Err(err) => {
            crate::events::note_write::<()>("tool_execution_intent", Err(err));
            Ok(true)
        }
    }
}

/// Transitions a previously journaled tool intent to its terminal state (`Completed`, `Failed`,
/// or `Indeterminate` when a non-idempotent call was interrupted by cancellation).
#[cfg(test)]
pub(crate) fn finish_tool_execution_intent(
    storage: &StorageHandle,
    run_id: &str,
    call_id: &str,
    state: ToolIntentState,
    now_ms: i64,
) {
    crate::events::note_write(
        "tool_execution_intent_finish",
        storage.transition_tool_execution_intent(
            run_id.to_owned(),
            call_id.to_owned(),
            state,
            now_ms,
        ),
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn classify_tool_replay_safety_distinguishes_reads_side_effects() {
        for safe in ["read", "grep", "glob"] {
            assert_eq!(
                classify_tool_replay_safety(safe),
                ToolReplaySafety::ReplaySafe
            );
        }
        for side_effect in ["shell", "edit", "computer_use", "mcp__srv__deploy"] {
            assert_eq!(
                classify_tool_replay_safety(side_effect),
                ToolReplaySafety::NonIdempotent
            );
        }
    }
}
