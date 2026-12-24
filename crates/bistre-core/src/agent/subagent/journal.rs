//! Durable subagent lifecycle finalization, run-machine stepping, and tool-intent journaling
//! (extracted from `delegate.rs`).

use bistre_protocol::{
    BackgroundTaskStatus as B, BistreResult, EngineEvent, MoneyMicros, RunStatus as R, ToolRiskTier,
};
use bistre_storage::{AgentRunUpdate, StorageHandle, ToolIntentState};
use tokio::sync::broadcast;

use crate::agent::subagent::runtime::persist_run_state;
use crate::engine::run_machine::{
    AgentRunMachine, RunEvent, RunKind, RunMachineConfig, RunMachineState, StreamHopResult,
    ToolBatchResult,
};
use crate::events::note_write;
use crate::replay_policy::StoredToolCall;
use crate::subagents::cap_subagent_summary;

#[derive(Clone, Copy)]
pub(crate) struct HelperFinishMeta {
    pub(crate) cancelled: bool,
    pub(crate) child_stopped: bool,
    pub(crate) status_override: Option<R>,
    pub(crate) cost_micros: MoneyMicros,
}

pub(crate) fn finish_helper_run_record(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    sub_run_id: Option<&str>,
    res: &BistreResult<String>,
    meta: HelperFinishMeta,
) -> (B, String) {
    let existing = sub_run_id
        .and_then(|id| note_write("read_helper_status", storage.get_agent_run(id)))
        .flatten()
        .map(|r| r.status);
    let sum = |p: &str| {
        res.as_ref()
            .map_or_else(|e| format!("{p}: {e}"), |s| cap_subagent_summary(s))
    };
    let (bg, st, summary, err_key) = if meta.status_override == Some(R::ConflictPreserved)
        || existing == Some(R::ConflictPreserved)
    {
        (
            B::Completed,
            R::ConflictPreserved,
            sum("Conflict preserved"),
            None,
        )
    } else if meta.child_stopped || existing == Some(R::Stopped) {
        (B::Killed, R::Stopped, "Stopped".to_owned(), None)
    } else if let Some(ov) = meta.status_override {
        (B::Completed, ov, sum("Helper finished"), None)
    } else {
        match res {
            Ok(s) => (B::Completed, R::Completed, cap_subagent_summary(s), None),
            Err(e) if meta.cancelled => (
                B::Killed,
                R::Cancelled,
                format!("Cancelled: {e}"),
                Some(e.key.as_key().to_owned()),
            ),
            Err(e) => (
                B::Failed,
                R::Failed,
                format!("Helper failed: {e}"),
                Some(e.key.as_key().to_owned()),
            ),
        }
    };
    if let Some(id) = sub_run_id {
        let patch = AgentRunUpdate {
            status: Some(st),
            partial_text_buffer: Some(summary.clone()),
            cost_micros: Some(meta.cost_micros),
            error_key: Some(err_key),
            ..AgentRunUpdate::default()
        };
        persist_run_state(storage, events_tx, id, patch, "finalize_helper_run");
    }
    (bg, summary)
}

pub(crate) fn new_subagent_machine(
    run_id: String,
    thread_id: String,
    max_steps: u32,
) -> RunMachineState {
    RunMachineState::new(RunMachineConfig {
        run_id,
        thread_id,
        kind: RunKind::Subagent,
        max_steps,
        max_transport_retries: 0,
        max_consecutive_tool_failures: 3,
    })
}

pub(crate) fn step_subagent_stream_completed(
    machine: RunMachineState,
    scope: &str,
    step: u32,
    pending_tool_calls: Vec<StoredToolCall>,
    cancelled: bool,
    cost_delta: MoneyMicros,
) -> RunMachineState {
    AgentRunMachine::step(
        machine,
        RunEvent::StreamCompleted(StreamHopResult {
            assistant_node_id: Some(format!("{scope}:asst:{step}")),
            pending_tool_calls,
            paused_turn: false,
            cancelled,
            cost_delta,
            incomplete_reason: None,
            continuation_plan: None,
        }),
    )
    .0
}

pub(crate) fn step_subagent_tool_batch(
    machine: RunMachineState,
    any_succeeded: bool,
    all_failed: bool,
    cancelled: bool,
) -> RunMachineState {
    AgentRunMachine::step(
        machine,
        RunEvent::ToolBatchCompleted(ToolBatchResult {
            any_succeeded,
            all_failed,
            cancelled,
            waiting_for_user: false,
        }),
    )
    .0
}

pub(crate) fn journal_subagent_tool_start(
    storage: &StorageHandle,
    sub_run_id: Option<&str>,
    step_index: u32,
    call: &StoredToolCall,
) {
    let Some(run_id) = sub_run_id else { return };
    let input = crate::durability::ToolPreDispatchInput {
        run_id,
        step_index,
        call_id: &call.call_id,
        tool_name: &call.name,
        risk_tier: ToolRiskTier::Tier0ReadOnly,
        arguments_json: &call.arguments_json,
        now_ms: crate::engine_runs::utc_now_unix_ms(),
    };
    note_write(
        "subagent_tool_pre_dispatch",
        crate::durability::begin_tool_pre_dispatch(storage, &input),
    );
}

pub(crate) fn journal_subagent_tool_finish(
    storage: &StorageHandle,
    sub_run_id: Option<&str>,
    call_id: &str,
    is_error: bool,
) {
    let Some(sub_id) = sub_run_id else { return };
    let state = if is_error {
        ToolIntentState::Failed
    } else {
        ToolIntentState::Completed
    };
    let now = crate::engine_runs::utc_now_unix_ms();
    note_write(
        "subagent_tool_intent_finish",
        storage.transition_tool_execution_intent(sub_id.to_owned(), call_id.to_owned(), state, now),
    );
}
