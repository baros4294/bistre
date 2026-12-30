//! Recovery of runs a restart left unfinished, and per-tool replay safety (Spec 04, ADR-0003,
//! ADR-0013).

use bistre_protocol::{BistreResult, EngineEvent, StoredAttachment, ToolRiskTier};
use bistre_storage::{
    AtomicToolPostDispatch, AtomicToolPreDispatch, StorageHandle, ToolIntentState,
    ToolStepSettlement,
};
use serde::Serialize;
use tokio::sync::broadcast;

use crate::events::emit;
use crate::replay_policy::StoredToolCall;

use bistre_protocol::run_machine::REPLAY_SAFE_TOOLS;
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

#[expect(
    clippy::too_many_arguments,
    reason = "Builds one structured paired NodeRole::Tool metadata payload with optional diff/checkpoint/media fields."
)]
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

/// Summary of a boot-time recovery scan.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct RecoveryReport {
    /// Runs a restart left unfinished, now failed with `diag.run.interrupted`.
    pub interrupted_run_ids: Vec<String>,
    /// Non-idempotent tool steps that were in flight, marked `interrupted` so they never re-run.
    pub interrupted_tool_steps: u32,
    /// Replay-safe tool steps that were in flight, marked `interrupted` so none stay `running`.
    pub interrupted_replay_safe_steps: u32,
    /// Orphaned `"started"` cron jobs transitioned to `"interrupted"`.
    pub recovered_cron_jobs: u32,
    /// In-flight non-idempotent tool intents transitioned to `Indeterminate` on boot.
    pub indeterminate_tool_intents: u32,
    /// In-flight replay-safe tool intents eligible for safe re-execution.
    pub replayable_tool_intents: Vec<bistre_storage::ToolExecutionIntent>,
}

/// Atomically recovers every unfinished run, in-flight tool step (`NonIdempotent` and
/// `ReplaySafe`), and orphaned `"started"` cron job inside ONE SQLite transaction.
/// Unfinished runs fail with `diag.run.interrupted`; their logged events are committed in the
/// same transaction and broadcast to live subscribers afterwards.
pub fn recover_interrupted_runs(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
) -> BistreResult<RecoveryReport> {
    let batch = storage.recover_interrupted_runs_atomic(&REPLAY_SAFE_TOOLS)?;
    let mut interrupted_run_ids = Vec::with_capacity(batch.recovered_runs.len());
    for run in batch.recovered_runs {
        interrupted_run_ids.push(run.id.clone());
        emit(events_tx, EngineEvent::RunStateChanged { run });
    }
    Ok(RecoveryReport {
        interrupted_run_ids,
        interrupted_tool_steps: batch.interrupted_non_idempotent_steps,
        interrupted_replay_safe_steps: batch.interrupted_replay_safe_steps,
        recovered_cron_jobs: batch.recovered_cron_jobs,
        indeterminate_tool_intents: batch.indeterminate_tool_intents,
        replayable_tool_intents: batch.replayable_tool_intents,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use bistre_protocol::{NodeRole, RunStatus, ThreadMode, UnattendedPolicy};
    use bistre_storage::harness::{AgentRunUpdate, CreateAgentRunParams};

    fn make_run(
        storage: &StorageHandle,
        thread_id: String,
        unattended_policy: UnattendedPolicy,
    ) -> BistreResult<bistre_protocol::AgentRunRecord> {
        storage.create_agent_run(CreateAgentRunParams {
            thread_id,
            parent_run_id: None,
            root_node_id: None,
            mode: ThreadMode::Act,
            max_steps: 24,
            unattended_policy,
            worktree_path: None,
        })
    }

    #[test]
    fn classify_tool_replay_safety_distinguishes_reads_from_side_effects() {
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

    /// After a restart nothing is left running: every unfinished run (waiting for approval,
    /// halted, or mid-tool) is failed as interrupted, and a side-effecting tool step that was
    /// in flight is marked interrupted so it never runs again. A second scan finds nothing.
    #[test]
    fn a_restart_leaves_no_run_running_and_never_replays_side_effects()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("durable.sqlite"))?;
        let thread = storage.create_thread(None, "durable", ThreadMode::Act, None, None)?;
        let mid_tool = make_run(
            &storage,
            thread.id.clone(),
            UnattendedPolicy::PauseAndNotify,
        )?;
        storage.record_run_step(
            mid_tool.id.clone(),
            1,
            bistre_protocol::RunStepKind::ToolCall,
            "shell".to_owned(),
            ToolRiskTier::Tier2ExternalSideEffect,
            "idem-shell-1".to_owned(),
            bistre_protocol::RunStepStatus::Running,
            r#"{"command":"echo hi"}"#.to_owned(),
            String::new(),
            0,
            None,
        )?;
        let waiting = make_run(
            &storage,
            thread.id.clone(),
            UnattendedPolicy::DenyTier2AndContinue,
        )?;
        storage.update_agent_run(
            waiting.id.clone(),
            AgentRunUpdate {
                status: Some(RunStatus::WaitingApproval),
                ..AgentRunUpdate::default()
            },
        )?;
        let halted = make_run(&storage, thread.id, UnattendedPolicy::PauseAndNotify)?;
        storage.update_agent_run(
            halted.id.clone(),
            AgentRunUpdate {
                status: Some(RunStatus::IndeterminateHalt),
                ..AgentRunUpdate::default()
            },
        )?;
        let (tx, _rx) = broadcast::channel(16);

        let report = recover_interrupted_runs(&storage, &tx)?;
        let mut ids = report.interrupted_run_ids.clone();
        ids.sort();
        let mut expected = vec![mid_tool.id.clone(), waiting.id, halted.id];
        expected.sort();
        assert_eq!(ids, expected);
        assert_eq!(report.interrupted_tool_steps, 1);
        assert_eq!(storage.list_agent_runs(None, true, 10)?.len(), 0);
        let runs = storage.list_agent_runs(None, false, 10)?;
        assert!(runs.iter().all(|r| r.status == RunStatus::Failed
            && r.error_key.as_deref() == Some("diag.run.interrupted")));
        let step = storage.list_run_steps(&mid_tool.id)?;
        assert_eq!(step.first().map(|s| s.status.as_str()), Some("interrupted"));

        assert_eq!(
            recover_interrupted_runs(&storage, &tx)?,
            RecoveryReport::default()
        );
        Ok(())
    }

    #[test]
    fn a_restart_after_compaction_keeps_the_summary_and_interrupts_the_run()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let db_path = dir.path().join("compact_resume.sqlite");
        let thread_id = {
            let storage = StorageHandle::open(db_path.clone())?;
            let thread = storage.create_thread(None, "compact", ThreadMode::Act, None, None)?;
            let u1 = storage.append_node(
                thread.id.clone(),
                None,
                NodeRole::User,
                "first".to_owned(),
                None,
            )?;
            let a1 = storage.append_node(
                thread.id.clone(),
                Some(u1.id),
                NodeRole::Assistant,
                "reply".to_owned(),
                None,
            )?;
            let _summary = storage.append_node(
                thread.id.clone(),
                Some(a1.id),
                NodeRole::Assistant,
                "Saved checkpoint note.".to_owned(),
                None,
            )?;
            make_run(
                &storage,
                thread.id.clone(),
                UnattendedPolicy::PauseAndNotify,
            )?;
            thread.id
        };

        // Simulate restart: reopen SQLite and run boot recovery.
        let reopened = StorageHandle::open(db_path)?;
        let (tx, _rx) = broadcast::channel(16);
        let report = recover_interrupted_runs(&reopened, &tx)?;
        assert_eq!(report.interrupted_run_ids.len(), 1);
        let nodes = reopened.list_nodes(&thread_id)?;
        assert!(
            nodes
                .iter()
                .any(|n| n.role == NodeRole::Assistant && n.content.contains("Saved checkpoint"))
        );
        Ok(())
    }
}
