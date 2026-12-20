use std::time::{Duration, Instant};

use bistre_protocol::{
    EngineEvent, NodeRole, RunStepKind, ThreadMode, ToolRiskTier, UnattendedPolicy,
};
use tempfile::tempdir;

use crate::{
    AtomicToolPostDispatch, AtomicToolPreDispatch, CreateAgentRunParams, StorageHandle,
    ToolExecutionIntent, ToolIntentState, ToolStepSettlement,
};

type TestRes<T = ()> = Result<T, Box<dyn std::error::Error>>;

fn setup_thread_and_run(storage: &StorageHandle) -> TestRes<(String, String, String)> {
    let thread = storage.create_thread(None, "tool-commit-test", ThreadMode::Act, None, None)?;
    let root = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::Assistant,
        "calling tools".to_owned(),
        None,
    )?;
    let run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: Some(root.id.clone()),
        mode: ThreadMode::Act,
        max_steps: 16,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    Ok((thread.id, root.id, run.id))
}

#[test]
fn atomic_pre_and_post_dispatch_updates_tables_fts5_and_ring() -> TestRes {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("atomic_tool.sqlite"))?;
    let (thread_id, parent_id, run_id) = setup_thread_and_run(&storage)?;

    let before_pre = storage.write_commit_count();
    let step = storage.commit_tool_pre_dispatch(AtomicToolPreDispatch {
        run_id: run_id.clone(),
        step_index: 1,
        tool_call_id: "call_1".to_owned(),
        tool_name: "read".to_owned(),
        risk_tier: ToolRiskTier::Tier0ReadOnly,
        idempotency_key: format!("{run_id}:tool:call_1"),
        arguments_json: r#"{"path":"README.md"}"#.to_owned(),
        replay_safe: true,
        now_ms: 1_000,
    })?;
    assert_eq!(storage.write_commit_count() - before_pre, 1);
    assert_eq!(step.status, "running");
    assert_eq!(
        storage
            .list_tool_execution_intents(&run_id)?
            .first()
            .map(|i| i.state),
        Some(ToolIntentState::Executing)
    );

    let cursor_before = storage.latest_event_cursor()?;
    let before_post = storage.write_commit_count();
    let node = storage.commit_tool_post_dispatch(AtomicToolPostDispatch {
        run_id: run_id.clone(),
        thread_id: thread_id.clone(),
        parent_id: Some(parent_id),
        tool_call_id: "call_1".to_owned(),
        intent_state: Some(ToolIntentState::Completed),
        step: ToolStepSettlement::UpdateExisting {
            step_id: step.id,
            status: "completed".to_owned(),
            output_json: r#"{"ok":true}"#.to_owned(),
            duration_ms: 12,
        },
        node_content: "unique_fts_marker_cobalt_42".to_owned(),
        provider_meta_json: Some(r#"{"tool":"read"}"#.to_owned()),
        now_ms: 1_012,
    })?;
    assert_eq!(storage.write_commit_count() - before_post, 1);
    assert_post_dispatch_state(&storage, &run_id, &thread_id, &node.id, cursor_before)?;
    Ok(())
}

fn assert_post_dispatch_state(
    storage: &StorageHandle,
    run_id: &str,
    thread_id: &str,
    node_id: &str,
    cursor_before: u64,
) -> TestRes {
    assert_eq!(
        storage
            .list_tool_execution_intents(run_id)?
            .first()
            .map(|i| i.state),
        Some(ToolIntentState::Completed)
    );
    assert_eq!(
        storage
            .list_run_steps(run_id)?
            .first()
            .map(|s| (s.status.as_str(), s.completed_at_ms)),
        Some(("completed", Some(1_012)))
    );
    assert_eq!(
        storage
            .get_thread(thread_id)?
            .and_then(|t| t.active_head_node_id)
            .as_deref(),
        Some(node_id)
    );
    assert_eq!(
        storage
            .search_nodes("unique_fts_marker_cobalt_42", Some(thread_id), 10)?
            .first()
            .map(|h| h.node_id.as_str()),
        Some(node_id)
    );
    assert!(storage.latest_event_cursor()? > cursor_before);
    let persisted = storage.read_engine_events_after(cursor_before, 10)?;
    assert!(matches!(
        persisted.first().map(|r| &r.event),
        Some(EngineEvent::NodeCommitted { node: ev }) if ev.id == node_id && ev.content.is_empty()
    ));
    let live = storage.replay_live_events_after(cursor_before, 10)?;
    assert!(matches!(
        live.first().map(|r| &r.event),
        Some(EngineEvent::NodeCommitted { node: ev })
            if ev.id == node_id && ev.content == "unique_fts_marker_cobalt_42"
    ));
    Ok(())
}

#[test]
fn crash_between_pre_and_post_dispatch_recovers_cleanly_on_boot() -> TestRes {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("crash_mid_tool.sqlite"))?;
    let (_thread_id, _parent_id, run_id) = setup_thread_and_run(&storage)?;

    storage.commit_tool_pre_dispatch(AtomicToolPreDispatch {
        run_id: run_id.clone(),
        step_index: 1,
        tool_call_id: "call_shell".to_owned(),
        tool_name: "shell".to_owned(),
        risk_tier: ToolRiskTier::Tier2ExternalSideEffect,
        idempotency_key: format!("{run_id}:tool:call_shell"),
        arguments_json: r#"{"command":"echo hi"}"#.to_owned(),
        replay_safe: false,
        now_ms: 2_000,
    })?;
    storage.commit_tool_pre_dispatch(AtomicToolPreDispatch {
        run_id: run_id.clone(),
        step_index: 2,
        tool_call_id: "call_read".to_owned(),
        tool_name: "read".to_owned(),
        risk_tier: ToolRiskTier::Tier0ReadOnly,
        idempotency_key: format!("{run_id}:tool:call_read"),
        arguments_json: r#"{"path":"README.md"}"#.to_owned(),
        replay_safe: true,
        now_ms: 2_001,
    })?;

    assert!(
        storage
            .list_run_steps(&run_id)?
            .iter()
            .all(|s| s.status == "running")
    );
    assert!(
        storage
            .list_tool_execution_intents(&run_id)?
            .iter()
            .all(|i| i.state == ToolIntentState::Executing)
    );

    let batch = storage.recover_interrupted_runs_atomic(&[
        "read",
        "grep",
        "glob",
        "diff",
        "skill_load",
        "mcp_schema",
        "history_search",
        "history_open",
    ])?;
    assert_eq!(batch.recovered_runs.len(), 1);
    assert_eq!(batch.interrupted_non_idempotent_steps, 1);
    assert_eq!(batch.interrupted_replay_safe_steps, 1);
    assert_eq!(batch.indeterminate_tool_intents, 1);
    assert_eq!(
        batch
            .replayable_tool_intents
            .first()
            .map(|i| (i.tool_call_id.as_str(), i.state)),
        Some(("call_read", ToolIntentState::Pending))
    );
    let intents_after = storage.list_tool_execution_intents(&run_id)?;
    assert!(
        intents_after.iter().any(|i| {
            i.tool_call_id == "call_shell" && i.state == ToolIntentState::Indeterminate
        })
    );
    Ok(())
}

fn run_legacy_five_tool_batch(db: &StorageHandle) -> TestRes<(u64, Duration)> {
    let (thread_id, mut parent_id, run_id) = setup_thread_and_run(db)?;
    let before = db.write_commit_count();
    let started = Instant::now();
    for idx in 1..=5_u32 {
        let call_id = format!("legacy_{idx}");
        let idem = format!("{run_id}:tool:{call_id}");
        let step = db.record_run_step(
            run_id.clone(),
            idx,
            RunStepKind::ToolCall,
            "read".to_owned(),
            ToolRiskTier::Tier0ReadOnly,
            idem.clone(),
            "running".to_owned(),
            r#"{"path":"file.txt"}"#.to_owned(),
            "{}".to_owned(),
            0,
            None,
        )?;
        for state in [ToolIntentState::Pending, ToolIntentState::Executing] {
            db.upsert_tool_execution_intent(ToolExecutionIntent {
                run_id: run_id.clone(),
                tool_call_id: call_id.clone(),
                idempotency_key: idem.clone(),
                replay_safe: true,
                state,
                updated_at_ms: 100,
            })?;
        }
        db.transition_tool_execution_intent(
            run_id.clone(),
            call_id,
            ToolIntentState::Completed,
            105,
        )?;
        db.complete_run_step(
            step.id,
            "completed".to_owned(),
            r#"{"ok":true}"#.to_owned(),
            5,
        )?;
        let node = db.append_node(
            thread_id.clone(),
            Some(parent_id),
            NodeRole::Tool,
            format!("output {idx}"),
            None,
        )?;
        parent_id = node.id.clone();
        db.append_engine_event_log(
            Some(thread_id.clone()),
            &EngineEvent::NodeCommitted { node },
        )?;
    }
    Ok((db.write_commit_count() - before, started.elapsed()))
}

fn run_coalesced_five_tool_batch(db: &StorageHandle) -> TestRes<(u64, Duration)> {
    let (thread_id, mut parent_id, run_id) = setup_thread_and_run(db)?;
    let before = db.write_commit_count();
    let started = Instant::now();
    for idx in 1..=5_u32 {
        let call_id = format!("coalesced_{idx}");
        let step = db.commit_tool_pre_dispatch(AtomicToolPreDispatch {
            run_id: run_id.clone(),
            step_index: idx,
            tool_call_id: call_id.clone(),
            tool_name: "read".to_owned(),
            risk_tier: ToolRiskTier::Tier0ReadOnly,
            idempotency_key: format!("{run_id}:tool:{call_id}"),
            arguments_json: r#"{"path":"file.txt"}"#.to_owned(),
            replay_safe: true,
            now_ms: 100,
        })?;
        let node = db.commit_tool_post_dispatch(AtomicToolPostDispatch {
            run_id: run_id.clone(),
            thread_id: thread_id.clone(),
            parent_id: Some(parent_id),
            tool_call_id: call_id,
            intent_state: Some(ToolIntentState::Completed),
            step: ToolStepSettlement::UpdateExisting {
                step_id: step.id,
                status: "completed".to_owned(),
                output_json: r#"{"ok":true}"#.to_owned(),
                duration_ms: 5,
            },
            node_content: format!("output {idx}"),
            provider_meta_json: None,
            now_ms: 105,
        })?;
        parent_id = node.id;
    }
    Ok((db.write_commit_count() - before, started.elapsed()))
}

#[test]
fn five_tool_batch_full_sync_commit_count_and_latency_comparison() -> TestRes {
    let dir = tempdir()?;
    let legacy_db = StorageHandle::open(dir.path().join("legacy_full_sync.sqlite"))?;
    let coalesced_db = StorageHandle::open(dir.path().join("coalesced_full_sync.sqlite"))?;
    let (legacy_commits, legacy_elapsed) = run_legacy_five_tool_batch(&legacy_db)?;
    let (coalesced_commits, coalesced_elapsed) = run_coalesced_five_tool_batch(&coalesced_db)?;

    tracing::info!(
        legacy_commits,
        legacy_ms = legacy_elapsed.as_secs_f64() * 1000.0,
        coalesced_commits,
        coalesced_ms = coalesced_elapsed.as_secs_f64() * 1000.0,
        "5-tool PRAGMA synchronous=FULL benchmark"
    );
    assert_eq!(legacy_commits, 35);
    assert_eq!(coalesced_commits, 10);
    Ok(())
}
