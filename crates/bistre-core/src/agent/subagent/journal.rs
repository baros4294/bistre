//! Durable subagent lifecycle finalization, run-machine stepping, and tool-intent journaling
//! (extracted from `delegate.rs`).

use bistre_protocol::{
    BackgroundTaskStatus, BistreResult, EngineEvent, MoneyMicros, RunStatus, ToolRiskTier,
};
use bistre_storage::{AgentRunUpdate, StorageHandle, ToolIntentState};
use tokio::sync::broadcast;

use crate::engine::run_machine::{
    AgentRunMachine, RunEvent, RunKind, RunMachineConfig, RunMachineState, StreamHopResult,
    ToolBatchResult, transitions::transition_agent_run,
};
use crate::events::emit;
use crate::replay_policy::StoredToolCall;
use crate::subagents::cap_subagent_summary;

#[derive(Clone, Copy)]
pub(crate) struct HelperFinishMeta {
    pub(crate) cancelled: bool,
    pub(crate) child_stopped: bool,
    pub(crate) status_override: Option<RunStatus>,
    pub(crate) cost_micros: MoneyMicros,
}

pub(crate) fn finish_helper_run_record(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    sub_run_id: Option<&str>,
    res: &BistreResult<String>,
    meta: HelperFinishMeta,
) -> (BackgroundTaskStatus, String) {
    use BackgroundTaskStatus as B;
    use RunStatus as R;
    let existing = sub_run_id.and_then(|id| match storage.get_agent_run(id) {
        Ok(run) => run.map(|r| r.status),
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                sub_run_id = id,
                "failed reading helper run status"
            );
            None
        }
    });
    let sum = |prefix: &str| match res {
        Ok(s) => cap_subagent_summary(s),
        Err(err) => format!("{prefix}: {err}"),
    };
    let (bg_status, run_status, summary_text, err_key) = if meta.status_override
        == Some(R::ConflictPreserved)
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
            Err(err) if meta.cancelled => (
                B::Killed,
                R::Cancelled,
                format!("Cancelled: {err}"),
                Some(err.key.as_key().to_owned()),
            ),
            Err(err) => (
                B::Failed,
                R::Failed,
                format!("Helper failed: {err}"),
                Some(err.key.as_key().to_owned()),
            ),
        }
    };
    if let Some(id) = sub_run_id {
        let patch = AgentRunUpdate {
            status: Some(run_status),
            partial_text_buffer: Some(summary_text.clone()),
            cost_micros: Some(meta.cost_micros),
            error_key: Some(err_key),
            ..AgentRunUpdate::default()
        };
        match transition_agent_run(storage, id, patch) {
            Ok(run) => emit(events_tx, EngineEvent::RunStateChanged { run }),
            Err(err) => tracing::warn!(
                key = err.key.as_key(),
                run_id = id,
                "failed to finalize child subagent run record"
            ),
        }
    }
    (bg_status, summary_text)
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
    child_scope: &str,
    step: u32,
    tool_calls: Vec<StoredToolCall>,
    cancelled: bool,
    cost_delta: MoneyMicros,
) -> RunMachineState {
    let (next_state, _) = AgentRunMachine::step(
        machine,
        RunEvent::StreamCompleted(StreamHopResult {
            assistant_node_id: Some(format!("{child_scope}:asst:{step}")),
            pending_tool_calls: tool_calls,
            paused_turn: false,
            cancelled,
            cost_delta,
            incomplete_reason: None,
            continuation_plan: None,
        }),
    );
    next_state
}

pub(crate) fn step_subagent_tool_batch(
    machine: RunMachineState,
    any_succeeded: bool,
    all_failed: bool,
    cancelled: bool,
) -> RunMachineState {
    let (after_tools, _) = AgentRunMachine::step(
        machine,
        RunEvent::ToolBatchCompleted(ToolBatchResult {
            any_succeeded,
            all_failed,
            cancelled,
            waiting_for_user: false,
        }),
    );
    after_tools
}

pub(crate) fn journal_subagent_tool_start(
    storage: &StorageHandle,
    sub_run_id: Option<&str>,
    step_index: u32,
    call: &StoredToolCall,
) {
    let Some(sub_id) = sub_run_id else { return };
    if let Err(err) = crate::durability::begin_tool_pre_dispatch(
        storage,
        &crate::durability::ToolPreDispatchInput {
            run_id: sub_id,
            step_index,
            call_id: &call.call_id,
            tool_name: &call.name,
            risk_tier: ToolRiskTier::Tier0ReadOnly,
            arguments_json: &call.arguments_json,
            now_ms: crate::engine_runs::utc_now_unix_ms(),
        },
    ) {
        tracing::warn!(
            key = err.key.as_key(),
            sub_run_id = sub_id,
            call_id = %call.call_id,
            "subagent tool pre-dispatch journaling failed"
        );
    }
}

pub(crate) fn journal_subagent_tool_finish(
    storage: &StorageHandle,
    sub_run_id: Option<&str>,
    call_id: &str,
    is_error: bool,
) {
    let Some(sub_id) = sub_run_id else { return };
    let final_state = if is_error {
        ToolIntentState::Failed
    } else {
        ToolIntentState::Completed
    };
    if let Err(err) = storage.transition_tool_execution_intent(
        sub_id.to_owned(),
        call_id.to_owned(),
        final_state,
        crate::engine_runs::utc_now_unix_ms(),
    ) {
        tracing::warn!(
            key = err.key.as_key(),
            sub_run_id = sub_id,
            call_id,
            "subagent tool intent completion update failed"
        );
    }
}
