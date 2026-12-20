//! Recovery of runs a restart left unfinished, and per-tool replay safety (Spec 04, ADR-0003,
//! ADR-0013).

use bistre_protocol::{BistreResult, EngineEvent};
use bistre_storage::StorageHandle;
use tokio::sync::broadcast;

use crate::events::emit;

/// Canonical read-only observation tools safe to re-run without duplicating side effects.
const REPLAY_SAFE_TOOLS: [&str; 8] = [
    "read",
    "grep",
    "glob",
    "diff",
    "skill_load",
    "mcp_schema",
    "history_search",
    "history_open",
];

/// Whether a tool call is safe to re-run automatically if the host crashed mid-call.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ToolReplaySafety {
    /// Pure or read-only observation (`read`, `grep`, `glob`, `diff`, `skill_load`,
    /// `mcp_schema`, `history_search`, `history_open`): safe to replay without duplicating side effects.
    ReplaySafe,
    /// Side-effecting or external (`edit`, `shell`, `web_fetch`, `web_search`, `computer_use`,
    /// `agent_memory`, `mcp:*`): never auto-replayed after a crash.
    NonIdempotent,
}

/// Classifies whether `tool_name` may be safely replayed after an unexpected process crash.
#[must_use]
pub(crate) fn classify_tool_replay_safety(tool_name: &str) -> ToolReplaySafety {
    if REPLAY_SAFE_TOOLS.contains(&tool_name) {
        ToolReplaySafety::ReplaySafe
    } else {
        ToolReplaySafety::NonIdempotent
    }
}

/// Journals a tool call intent (`Pending -> Executing`) before external side effects run.
/// Returns `Ok(replay_safe)` if execution may proceed, or `Err(err)` when journaling failed for
/// a non-idempotent tool (fail closed: caller must abort dispatch).
pub(crate) fn begin_tool_execution_intent(
    storage: &StorageHandle,
    run_id: &str,
    call_id: &str,
    tool_name: &str,
    now_ms: i64,
) -> BistreResult<bool> {
    let replay_safe = classify_tool_replay_safety(tool_name) == ToolReplaySafety::ReplaySafe;
    let idem = format!("{run_id}:tool:{call_id}");
    let res = storage
        .upsert_tool_execution_intent(bistre_storage::ToolExecutionIntent {
            run_id: run_id.to_owned(),
            tool_call_id: call_id.to_owned(),
            idempotency_key: idem.clone(),
            replay_safe,
            state: bistre_storage::ToolIntentState::Pending,
            updated_at_ms: now_ms,
        })
        .and_then(|()| {
            storage.upsert_tool_execution_intent(bistre_storage::ToolExecutionIntent {
                run_id: run_id.to_owned(),
                tool_call_id: call_id.to_owned(),
                idempotency_key: idem,
                replay_safe,
                state: bistre_storage::ToolIntentState::Executing,
                updated_at_ms: now_ms,
            })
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
pub(crate) fn finish_tool_execution_intent(
    storage: &StorageHandle,
    run_id: &str,
    call_id: &str,
    state: bistre_storage::ToolIntentState,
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
pub(crate) struct RecoveryReport {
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
pub(crate) fn recover_interrupted_runs(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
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
            bistre_protocol::ToolRiskTier::Tier2ExternalSideEffect,
            "idem-shell-1".to_owned(),
            "running".to_owned(),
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
                NodeRole::CompactionSummary,
                "Compacted summary of earlier turns.".to_owned(),
                Some(serde_json::json!({ "compacted_count": 2 }).to_string()),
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
                .any(|n| n.role == NodeRole::CompactionSummary && n.content.contains("Compacted"))
        );
        Ok(())
    }
}
