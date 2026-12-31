use std::time::{Duration, Instant};

use bistre_protocol::{
    AppSettings, AssistantRecord, CursorEventRecord, DiagnosticKey, EngineEvent, MoneyMicros,
    NodeRole, RunStepKind, SpendPurpose, ThreadMode, ToolRiskTier, UnattendedPolicy,
};
use tempfile::tempdir;

use crate::harness::MAX_RETAINED_EVENT_LOG_ROWS;
use crate::harness_recovery::EventReplayRing;
use crate::tool_commit::append_event_log_on;
use crate::{
    AtomicToolPostDispatch, AtomicToolPreDispatch, CreateAgentRunParams, SettingsBundleTxInput,
    StorageHandle, ToolExecutionIntent, ToolIntentState, ToolStepSettlement,
};

type TestRes<T = ()> = Result<T, Box<dyn std::error::Error>>;

fn setup_thread_run(storage: &StorageHandle) -> TestRes<(String, String, String)> {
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
fn atomic_dispatch_updates_tables_fts5_ring() -> TestRes {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("atomic_tool.sqlite"))?;
    let (thread_id, parent_id, run_id) = setup_thread_run(&storage)?;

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
    assert_eq!(step.status, bistre_protocol::RunStepStatus::Running);
    assert_eq!(
        storage
            .list_tool_execution_intents(&run_id)?
            .first()
            .map(|i| i.state),
        Some(ToolIntentState::Executing)
    );

    let cursor_before = storage.latest_event_cursor()?.cursor;
    let before_post = storage.write_commit_count();
    let (node, cursor) = storage.commit_tool_post_dispatch(AtomicToolPostDispatch {
        run_id: run_id.clone(),
        thread_id: thread_id.clone(),
        parent_id: Some(parent_id),
        tool_call_id: "call_1".to_owned(),
        intent_state: Some(ToolIntentState::Completed),
        step: ToolStepSettlement::UpdateExisting {
            step_id: step.id,
            status: bistre_protocol::RunStepStatus::Completed,
            output_json: r#"{"ok":true}"#.to_owned(),
            duration_ms: 12,
        },
        node_content: "unique_fts_marker_cobalt_42".to_owned(),
        provider_meta_json: Some(r#"{"tool":"read"}"#.to_owned()),
        now_ms: 1_012,
    })?;
    assert!(cursor > cursor_before);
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
    assert!(storage.latest_event_cursor()?.cursor > cursor_before);
    let persisted = storage.read_engine_events_after(cursor_before, 10)?;
    let persisted_ev: Option<EngineEvent> = persisted
        .first()
        .map(|r| serde_json::from_str(r.event.get()))
        .transpose()?;
    assert!(matches!(
        persisted_ev,
        Some(EngineEvent::NodeCommitted { node: ev }) if ev.id == node_id && ev.content.is_empty()
    ));
    let live = storage.replay_live_events_after(cursor_before, 10)?;
    let live_ev: Option<EngineEvent> = live
        .first()
        .map(|r| serde_json::from_str(r.event.get()))
        .transpose()?;
    assert!(matches!(
        live_ev,
        Some(EngineEvent::NodeCommitted { node: ev })
            if ev.id == node_id && ev.content == "unique_fts_marker_cobalt_42"
    ));
    Ok(())
}

#[test]
fn crash_during_dispatch_recovers_on_boot() -> TestRes {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("crash_mid_tool.sqlite"))?;
    let (_thread_id, _parent_id, run_id) = setup_thread_run(&storage)?;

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
            .all(|s| s.status == bistre_protocol::RunStepStatus::Running)
    );
    assert!(
        storage
            .list_tool_execution_intents(&run_id)?
            .iter()
            .all(|i| i.state == ToolIntentState::Executing)
    );

    let batch = storage.reconcile_cold_boot_atomic(3_000)?;
    assert_eq!(batch.recovered_runs.len(), 1);
    assert_eq!(
        batch.recovered_runs.first().map(|r| r.status),
        Some(bistre_protocol::RunStatus::IndeterminateHalt)
    );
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
    let (thread_id, mut parent_id, run_id) = setup_thread_run(db)?;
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
            bistre_protocol::RunStepStatus::Running,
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
            bistre_protocol::RunStepStatus::Completed,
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
    let (thread_id, mut parent_id, run_id) = setup_thread_run(db)?;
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
        let (node, _cursor) = db.commit_tool_post_dispatch(AtomicToolPostDispatch {
            run_id: run_id.clone(),
            thread_id: thread_id.clone(),
            parent_id: Some(parent_id),
            tool_call_id: call_id,
            intent_state: Some(ToolIntentState::Completed),
            step: ToolStepSettlement::UpdateExisting {
                step_id: step.id,
                status: bistre_protocol::RunStepStatus::Completed,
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
fn five_tool_batch_sync_commit_latency() -> TestRes {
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

#[test]
fn append_event_prunes_above_retention() -> TestRes {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("event_prune.sqlite"))?;
    let seed = |conn: &rusqlite::Connection, cursor: i64| -> rusqlite::Result<()> {
        conn.execute(
            "INSERT INTO engine_events_log (cursor, thread_id, event_json, created_at_ms)
             VALUES (?1, NULL, '{}', 1)",
            [cursor],
        )?;
        Ok(())
    };
    let exists = |conn: &rusqlite::Connection, cursor: i64| -> rusqlite::Result<bool> {
        let count: i64 = conn.query_row(
            "SELECT COUNT(*) FROM engine_events_log WHERE cursor = ?1",
            [cursor],
            |row| row.get(0),
        )?;
        Ok(count == 1)
    };

    storage.write(move |conn| {
        // At cursor == MAX_RETAINED_EVENT_LOG_ROWS (4096, divisible by 128), must NOT prune cursor 0.
        seed(conn, 0).map_err(crate::durability::map_sqlite_err)?;
        seed(conn, MAX_RETAINED_EVENT_LOG_ROWS - 1).map_err(crate::durability::map_sqlite_err)?;
        let c_boundary = append_event_log_on(conn, None, "{}", 10)?;
        assert_eq!(
            c_boundary,
            u64::try_from(MAX_RETAINED_EVENT_LOG_ROWS).unwrap_or(0)
        );
        assert!(exists(conn, 0).map_err(crate::durability::map_sqlite_err)?);

        // At cursor == 4097 (> retention, not divisible by 128), must NOT prune cursor 1.
        seed(conn, 1).map_err(crate::durability::map_sqlite_err)?;
        let c_non_cadence = append_event_log_on(conn, None, "{}", 11)?;
        assert_eq!(
            c_non_cadence,
            u64::try_from(MAX_RETAINED_EVENT_LOG_ROWS + 1).unwrap_or(0)
        );
        assert!(exists(conn, 1).map_err(crate::durability::map_sqlite_err)?);

        // At cursor == 4096 + 128 = 4224 (> retention AND divisible by 128), prunes <= 128 only.
        seed(conn, 128).map_err(crate::durability::map_sqlite_err)?;
        seed(conn, 129).map_err(crate::durability::map_sqlite_err)?;
        seed(conn, MAX_RETAINED_EVENT_LOG_ROWS + 127).map_err(crate::durability::map_sqlite_err)?;
        let c_prune = append_event_log_on(conn, None, "{}", 12)?;
        assert_eq!(
            c_prune,
            u64::try_from(MAX_RETAINED_EVENT_LOG_ROWS + 128).unwrap_or(0)
        );
        assert!(!exists(conn, 128).map_err(crate::durability::map_sqlite_err)?);
        assert!(exists(conn, 129).map_err(crate::durability::map_sqlite_err)?);
        Ok(())
    })?;
    Ok(())
}

#[test]
fn settle_wallet_dedups_request_id() -> TestRes {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("wallet_dedup.sqlite"))?;
    let r1 = storage.reserve_wallet_spend_with_chat_cap(
        None,
        "p".to_owned(),
        "test-chat-model".to_owned(),
        MoneyMicros::from_micros(1_000),
        None,
        0,
        None,
        SpendPurpose::Chat,
    )?;
    let r2 = storage.reserve_wallet_spend_with_chat_cap(
        None,
        "p".to_owned(),
        "test-chat-model".to_owned(),
        MoneyMicros::from_micros(1_000),
        None,
        0,
        None,
        SpendPurpose::Chat,
    )?;
    storage.settle_wallet_reservation_for_request(
        r1,
        Some("  req-dedup-1  ".to_owned()),
        MoneyMicros::from_micros(500),
        10,
        5,
        bistre_protocol::WalletLedgerStatus::Settled,
    )?;
    storage.settle_wallet_reservation_for_request(
        r2,
        Some("req-dedup-1".to_owned()),
        MoneyMicros::from_micros(500),
        10,
        5,
        bistre_protocol::WalletLedgerStatus::Settled,
    )?;
    let usage = storage.wallet_spend_breakdown(0)?.by_purpose;
    assert_eq!(usage.len(), 1);
    assert_eq!(
        usage.first().map(|u| (u.requests, u.cost.as_micros())),
        Some((1, 500))
    );
    Ok(())
}

#[test]
fn import_bundle_rejects_empty_assistant_fields() -> TestRes {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("import_assistant.sqlite"))?;
    let make_assistant = |id: &str, name: &str| AssistantRecord {
        id: id.to_owned(),
        name: name.to_owned(),
        role_subtitle: String::new(),
        system_prompt: String::new(),
        default_mode: ThreadMode::Act,
        badge_code: "A".to_owned(),
        icon_slug: "spark".to_owned(),
        default_provider_id: String::new(),
        default_model_id: String::new(),
        temperature_milli: None,
        max_output_tokens: None,
        top_p_milli: None,
        is_builtin: false,
        created_at_ms: 1,
    };
    for bad in [
        make_assistant("  ", "Valid"),
        make_assistant("asst_1", "  "),
    ] {
        let res = storage.import_settings_bundle_atomic(SettingsBundleTxInput {
            settings: AppSettings::default(),
            kv_sets: Vec::new(),
            kv_deletes: Vec::new(),
            assistants: vec![bad],
            memories: Vec::new(),
            cron_jobs: Vec::new(),
        });
        assert_eq!(
            res.err().map(|err| err.key),
            Some(DiagnosticKey::InvalidInput)
        );
    }
    Ok(())
}

#[test]
fn event_replay_ring_purge_clear_boundaries() -> TestRes {
    let ring = EventReplayRing::default();
    let make_record = |cursor: u64, thread_id: Option<&str>| {
        let ev = EngineEvent::DiagnosticRaised {
            key: DiagnosticKey::RunInterrupted,
            detail_code: None,
        };
        CursorEventRecord::from_event(cursor, thread_id.map(str::to_owned), &ev, 1)
    };
    ring.push(make_record(10, Some("thread-a"))?);
    ring.push(make_record(11, Some("thread-b"))?);
    ring.push(make_record(12, None)?);

    // Gap before ring front (8 + 1 < 10) must fall back to SQLite (`None`).
    assert!(ring.read_after(8, 10).is_none());
    // Exact boundary (9 + 1 == 10) returns all buffered entries.
    let from_nine: Vec<u64> = ring
        .read_after(9, 10)
        .unwrap_or_default()
        .into_iter()
        .map(|r| r.cursor)
        .collect();
    assert_eq!(from_nine, vec![10, 11, 12]);
    // Strictly newer filter (`r.cursor > after_cursor`) excludes cursor 10.
    let from_ten: Vec<u64> = ring
        .read_after(10, 10)
        .unwrap_or_default()
        .into_iter()
        .map(|r| r.cursor)
        .collect();
    assert_eq!(from_ten, vec![11, 12]);

    // Purging `thread-a` drops cursor 10 while retaining `thread-b` and `None`.
    ring.purge_thread("thread-a");
    let after_purge: Vec<(u64, Option<String>)> = ring
        .read_after(10, 10)
        .unwrap_or_default()
        .into_iter()
        .map(|r| (r.cursor, r.thread_id))
        .collect();
    assert_eq!(
        after_purge,
        vec![(11, Some("thread-b".to_owned())), (12, None)]
    );

    // Clearing the ring empties it so subsequent `read_after` returns `None`.
    ring.clear();
    assert!(ring.read_after(10, 10).is_none());
    Ok(())
}

#[test]
fn recover_interrupted_runs_prunes_above_cap() -> TestRes {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("recovery_prune.sqlite"))?;
    let seed = |conn: &rusqlite::Connection, cursor: i64| -> rusqlite::Result<()> {
        conn.execute(
            "INSERT INTO engine_events_log (cursor, thread_id, event_json, created_at_ms)
             VALUES (?1, NULL, '{}', 1)",
            [cursor],
        )?;
        Ok(())
    };
    let exists = |storage: &StorageHandle, cursor: i64| -> TestRes<bool> {
        let conn = storage.open_reader()?;
        let count: i64 = conn.query_row(
            "SELECT COUNT(*) FROM engine_events_log WHERE cursor = ?1",
            [cursor],
            |row| row.get(0),
        )?;
        Ok(count == 1)
    };

    // At cursor == MAX_RETAINED_EVENT_LOG_ROWS (4096), recovery must NOT prune cursor 0.
    let (_, _, first_run_id) = setup_thread_run(&storage)?;
    storage.write(move |conn| {
        seed(conn, 0).map_err(crate::durability::map_sqlite_err)?;
        seed(conn, MAX_RETAINED_EVENT_LOG_ROWS - 1).map_err(crate::durability::map_sqlite_err)?;
        Ok(())
    })?;
    let batch_at_cap = storage.reconcile_cold_boot_atomic(1_000)?;
    assert_eq!(batch_at_cap.recovered_runs.len(), 1);
    assert_eq!(
        storage.latest_event_cursor()?.cursor,
        u64::try_from(MAX_RETAINED_EVENT_LOG_ROWS)?
    );
    assert!(exists(&storage, 0)?);

    // Mark first run terminal so the second pass logs exactly one recovery event.
    storage.update_agent_run(
        first_run_id,
        crate::AgentRunUpdate {
            status: Some(bistre_protocol::RunStatus::Completed),
            ..crate::AgentRunUpdate::default()
        },
    )?;

    // At cursor == MAX_RETAINED_EVENT_LOG_ROWS + 128 (4224, on 128 cadence), recovery prunes <= 128 only.
    setup_thread_run(&storage)?;
    storage.write(move |conn| {
        seed(conn, 128).map_err(crate::durability::map_sqlite_err)?;
        seed(conn, 129).map_err(crate::durability::map_sqlite_err)?;
        seed(conn, MAX_RETAINED_EVENT_LOG_ROWS + 127).map_err(crate::durability::map_sqlite_err)?;
        Ok(())
    })?;
    let batch_above_cap = storage.reconcile_cold_boot_atomic(2_000)?;
    assert_eq!(batch_above_cap.recovered_runs.len(), 1);
    assert_eq!(
        storage.latest_event_cursor()?.cursor,
        u64::try_from(MAX_RETAINED_EVENT_LOG_ROWS + 128)?
    );
    assert!(!exists(&storage, 128)?);
    assert!(exists(&storage, 129)?);
    Ok(())
}

#[test]
fn cold_boot_recovery_200_runs_single_tx_and_zero_write_clean_boot() -> TestRes {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("cold_boot_200.sqlite"))?;

    // Clean boot: zero SQLite writes.
    let commits_before_clean = storage.write_commit_count();
    let clean = storage.reconcile_cold_boot_atomic(10_000)?;
    assert_eq!(clean.recovered_runs.len(), 0);
    assert_eq!(storage.write_commit_count(), commits_before_clean);

    let thread = storage.create_thread(None, "Batch200", ThreadMode::Act, None, None)?;
    for _ in 0..200 {
        storage.create_agent_run(CreateAgentRunParams {
            thread_id: thread.id.clone(),
            parent_run_id: None,
            root_node_id: None,
            mode: ThreadMode::Act,
            max_steps: 4,
            unattended_policy: UnattendedPolicy::default(),
            worktree_path: None,
        })?;
    }

    let commits_before = storage.write_commit_count();
    let started = Instant::now();
    let batch = storage.reconcile_cold_boot_atomic(20_000)?;
    let elapsed = started.elapsed();
    assert_eq!(batch.recovered_runs.len(), 200);
    assert_eq!(batch.actions.len(), 200);
    assert_eq!(storage.write_commit_count() - commits_before, 1);
    assert!(
        elapsed < Duration::from_millis(500),
        "200-run cold-boot recovery took {} ms",
        elapsed.as_millis()
    );
    Ok(())
}

#[test]
fn replay_live_events_sqlite_fallback_resync() -> TestRes {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("replay_fallback.sqlite"))?;

    // Empty SQLite fallback (`skipped_max == 0`): must NOT emit `events_resync_required`.
    assert_eq!(storage.replay_live_events_after(0, 10)?, []);

    // Unstripped audit event only (`skipped_max == 0`): replayed verbatim with no resync.
    let audit_event = EngineEvent::RunStarted {
        thread_id: "thread_audit".to_owned(),
        node_id: "node_audit".to_owned(),
    };
    let audit_cursor =
        storage.append_engine_event_log(Some("thread_audit".to_owned()), &audit_event)?;
    storage.shared.event_ring.clear();
    let unstripped_only = storage.replay_live_events_after(0, 10)?;
    assert_eq!(unstripped_only.len(), 1);
    assert_eq!(
        unstripped_only.first().map(|r| r.cursor),
        Some(audit_cursor)
    );
    assert_eq!(
        unstripped_only
            .first()
            .map(|r| serde_json::from_str::<EngineEvent>(r.event.get()))
            .transpose()?,
        Some(audit_event)
    );

    // Stripped content-bearing event (`skipped_max > 0`): omitted and replaced by a single
    // `events_resync_required` diagnostic pinned at `skipped_max`.
    let stripped_event = EngineEvent::ThinkingDelta {
        thread_id: "thread_audit".to_owned(),
        node_id: "node_audit".to_owned(),
        delta: "sensitive reasoning".to_owned(),
    };
    let stripped_cursor =
        storage.append_engine_event_log(Some("thread_audit".to_owned()), &stripped_event)?;
    assert!(stripped_cursor > audit_cursor);
    storage.shared.event_ring.clear();
    let with_resync = storage.replay_live_events_after(0, 10)?;
    assert_eq!(with_resync.len(), 2);
    assert_eq!(with_resync.first().map(|r| r.cursor), Some(audit_cursor));
    let resync_ev: Option<(u64, &Option<String>, EngineEvent)> = with_resync
        .get(1)
        .map(|r| {
            serde_json::from_str::<EngineEvent>(r.event.get())
                .map(|ev| (r.cursor, &r.thread_id, ev))
        })
        .transpose()?;
    assert_eq!(
        resync_ev,
        Some((
            stripped_cursor,
            &None,
            EngineEvent::DiagnosticRaised {
                key: DiagnosticKey::RunInterrupted,
                detail_code: Some("events_resync_required".to_owned()),
            },
        ))
    );
    Ok(())
}
