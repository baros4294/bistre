//! Tests for the bounded SQLite read pool, `v15 -> v16` migration, `A-018`/`A-076`/`A-123`/`A-174`
//! fixes, lazy checkpoint metadata, batched unread summary, and atomic crash recovery.

use bistre_protocol::{
    CronJobRecord, DiagnosticKey, EngineEvent, NodeRole, RunStatus, RunStepKind, SpendPurpose,
    ThreadMode, ToolRiskTier, UnattendedPolicy,
};
use rusqlite::{Connection, params};
use tempfile::tempdir;

use crate::durability::{StorageErrorKind, classify_storage_error, open_writer_connection};
use crate::wal_maintenance::{ChunkKind, StagedChunkWrite};
use crate::*;

type TestResult = Result<(), Box<dyn std::error::Error>>;

/// Bounded read pool pre-warms 2 readers, caps at 4, reuses statements, and quiesces cleanly
/// so `delete_thread` WAL truncation succeeds (`busy == 0`) with warm pooled readers.
#[test]
fn read_pool_bounds_reuses_and_quiesces_for_wal_truncation() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("pool.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    assert_eq!(storage.read_pool.counts(), (2, 0));

    let r1 = storage.open_reader()?;
    let r2 = storage.open_reader()?;
    let r3 = storage.open_reader()?;
    let r4 = storage.open_reader()?;
    assert_eq!(storage.read_pool.counts(), (0, 4));
    drop((r1, r2, r3, r4));
    assert_eq!(storage.read_pool.counts(), (4, 0));

    let thread = storage.create_thread(None, "Secret", ThreadMode::Act, None, None)?;
    storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "CANARY_POOLED_WAL_TEXT".to_owned(),
        None,
    )?;
    // Warm cached statements on pooled readers before forensic delete.
    assert_eq!(storage.list_nodes(&thread.id)?.len(), 1);
    assert_eq!(storage.get_kv_meta("missing")?, None);

    storage.delete_thread(thread.id)?;
    storage.flush_forensic_scrub()?;
    // EVO-01: idle readers stay warm across quiesce when `wal_checkpoint(TRUNCATE)` succeeds with `busy == 0`.
    assert_eq!(storage.read_pool.counts(), (4, 0));
    let stats = storage.reclaim_storage()?;
    assert_eq!(stats.busy, 0);
    Ok(())
}

fn seed_v15_chunks_fixture(db_path: &Path, thread_id: &str, run_id: &str) -> TestResult {
    build_legacy_schema_fixture(db_path, 15)?;
    let conn = open_writer_connection(db_path, false)?;
    let pre_ddl: String = conn.query_row(
        "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'agent_run_chunks'",
        [],
        |r| r.get(0),
    )?;
    assert!(pre_ddl.to_ascii_uppercase().contains("WITHOUT ROWID"));
    conn.execute(
        "INSERT INTO threads (id, workspace_id, title, mode, created_at_ms, updated_at_ms)
         VALUES (?1, ?2, 'Migrate', 'act', 100, 100)",
        rusqlite::params![thread_id, DEFAULT_WORKSPACE_ID],
    )?;
    conn.execute(
        "INSERT INTO agent_runs (id, thread_id, mode, status, last_heartbeat_ms, created_at_ms, updated_at_ms)
         VALUES (?1, ?2, 'act', 'running', 100, 100, 100)",
        rusqlite::params![run_id, thread_id],
    )?;
    conn.execute(
        "INSERT INTO agent_run_chunks (run_id, kind, seq, chunk, created_at_ms)
         VALUES (?1, 'text', 0, 'preserved-', 100), (?1, 'text', 1, 'chunk-v15', 101)",
        rusqlite::params![run_id],
    )?;
    Ok(())
}

/// Explicit `v15 -> v16` fixture migration test: verifies all 5 covering indexes (including
/// `A-018` `wallet_ledger(thread_id, cost_micros)`), rowid-backed `agent_run_chunks` preserving
/// existing rows, guarded FTS5 `UPDATE` triggers, idempotency, and `v17` downgrade rejection.
#[test]
fn v15_to_v16_migration_indexes_chunks_triggers_and_v17_downgrade() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("v15_fixture.sqlite");
    let thread_id = "thread-v15-genuine".to_owned();
    let run_id = "run-v15-genuine".to_owned();
    seed_v15_chunks_fixture(&db_path, &thread_id, &run_id)?;

    // Inject a failpoint mid-migration (after v15->v16, before v16->v17) and verify full rollback.
    {
        let mut fp = failpoints::FailpointScope::new();
        fp.arm_once_current_thread("migration_between_steps", failpoints::FailAction::Error, 1);
        assert!(StorageHandle::open(&db_path).is_err());
    }
    {
        let conn = open_writer_connection(&db_path, false)?;
        let ver: u32 = conn.pragma_query_value(None, "user_version", |r| r.get(0))?;
        assert_eq!(ver, 15);
        let rolled_ddl: String = conn.query_row(
            "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'agent_run_chunks'",
            [],
            |r| r.get(0),
        )?;
        assert!(rolled_ddl.to_ascii_uppercase().contains("WITHOUT ROWID"));
    }

    let upgraded = StorageHandle::open(&db_path)?;
    assert_eq!(upgraded.health()?.schema_version, CURRENT_SCHEMA_VERSION);
    let loaded_run = upgraded.get_agent_run(&run_id)?.ok_or("missing run")?;
    assert_eq!(loaded_run.partial_text_buffer, "preserved-chunk-v15");

    let reader = upgraded.open_reader()?;
    for idx in [
        "idx_wallet_ledger_thread_cost",
        "idx_wallet_ledger_created_cost",
        "idx_agent_runs_updated",
        "idx_bg_tasks_started",
        "idx_memory_entries_pinned_updated",
    ] {
        let exists: bool = reader.query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = ?1)",
            [idx],
            |r| r.get(0),
        )?;
        assert!(exists, "missing v16 index {idx}");
    }
    let chunks_ddl: String = reader.query_row(
        "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'agent_run_chunks'",
        [],
        |r| r.get(0),
    )?;
    assert!(!chunks_ddl.to_ascii_uppercase().contains("WITHOUT"));
    let au_ddl: String = reader.query_row(
        "SELECT sql FROM sqlite_master WHERE type = 'trigger' AND name = 'nodes_au'",
        [],
        |r| r.get(0),
    )?;
    assert!(au_ddl.contains("WHEN OLD.content IS NOT NEW.content"));
    drop(reader);
    assert!(upgraded.get_thread(&thread_id)?.is_some());
    upgraded.shutdown()?;

    // Verify v17 downgrade is rejected fail-closed.
    {
        let conn = open_writer_connection(&db_path, false)?;
        conn.pragma_update(None, "user_version", CURRENT_SCHEMA_VERSION + 1)?;
    }
    let err = StorageHandle::open(&db_path)
        .err()
        .ok_or("expected v17 downgrade rejection")?;
    assert_eq!(
        classify_storage_error(&err),
        StorageErrorKind::StorageDowngradeUnsupported
    );
    Ok(())
}

/// `A-123`: `delete_node` removes node attachments, `fork_thread` rebinds attachment IDs inside
/// metadata, `list_agent_runs` hydrates `agent_run_chunks`, and crash wallet sweep reconciles
/// committed assistant spend instead of zeroing it.
#[test]
fn atomicity_fixes_attachments_fork_chunks_and_wallet_reconciliation() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("atomicity.sqlite"))?;
    let thread = storage.create_thread(None, "Atomicity", ThreadMode::Act, None, None)?;
    let u1 = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "hi".to_owned(),
        None,
    )?;
    let att_id = super::seed_attachment_row(
        &storage,
        &thread.id,
        Some(&u1.id),
        "sha",
        "attachments/doc.txt",
        "",
    )?;
    let a1 = storage.append_node(
        thread.id.clone(),
        Some(u1.id.clone()),
        NodeRole::Assistant,
        "reply".to_owned(),
        Some(
            serde_json::json!({
                "request_id": "req-crash-1",
                "provider_id": "p1",
                "cost_micros": 750,
                "input_tokens": 100,
                "output_tokens": 50,
                "attachments": [{ "id": att_id }]
            })
            .to_string(),
        ),
    )?;

    // Fork rebinds both node IDs and attachment IDs inside provider_meta_json.
    let forked = storage.fork_thread(&thread.id, &a1.id, &[])?;
    let forked_atts = super::list_attachment_ids_and_nodes(&storage, &forked.id)?;
    let forked_nodes = storage.list_nodes(&forked.id)?;
    let new_att_id = &forked_atts.first().ok_or("missing forked attachment")?.0;
    let forked_meta = forked_nodes
        .get(1)
        .and_then(|n| n.provider_meta_json.as_deref())
        .unwrap_or("");
    assert_ne!(new_att_id, &att_id);
    assert!(forked_meta.contains(new_att_id) && !forked_meta.contains(&att_id));

    // delete_node cascades attachments for that node.
    storage.delete_node(thread.id.clone(), u1.id)?;
    assert_eq!(storage.list_attachment_refs(&thread.id)?, Vec::new());

    // list_agent_runs hydrates agent_run_chunks consistently with get_agent_run.
    let run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::default(),
        worktree_path: None,
    })?;
    storage.append_agent_run_chunks(vec![StagedChunkWrite {
        run_id: run.id.clone(),
        kind: ChunkKind::Text,
        seq: 0,
        payload: "streamed-tail".to_owned(),
    }])?;
    let listed = storage.list_agent_runs(Some(&thread.id), true, 10)?;
    assert_eq!(
        listed.first().map(|r| r.partial_text_buffer.as_str()),
        Some("streamed-tail")
    );

    // Crash wallet recovery reconciles committed assistant node spend instead of zeroing it.
    let _res_id = storage.reserve_wallet_spend_with_chat_cap(
        Some(thread.id.clone()),
        "p1".to_owned(),
        "test-chat-model".to_owned(),
        MoneyMicros::from_micros(1_200),
        None,
        0,
        None,
        SpendPurpose::Chat,
    )?;
    assert_eq!(storage.release_all_wallet_reservations()?, 1);
    assert_eq!(
        storage.thread_spend_micros(&thread.id)?,
        MoneyMicros::from_micros(750)
    );
    Ok(())
}

/// `A-174`: `scan_snippet` aligns snippets cleanly when `to_lowercase()` expands characters
/// (e.g. Turkish `U+0130` `'İ'` -> `"i\u{0307}"`).
#[test]
fn scan_snippet_handles_unicode_casefold_expansion_without_drift() {
    let prefix = "\u{0130}".repeat(60);
    let text = format!("{prefix}TARGET_WORD_XYZ{}", "z".repeat(60));
    let snippet = search::scan_snippet(&text, "target_word_xyz");
    assert!(
        snippet.contains("TARGET_WORD_XYZ"),
        "snippet drifted past target: {snippet}"
    );
    assert!(snippet.chars().count() <= 100);
}

/// Verifies `A-076` lightweight summary, pinned, tree-outline, and window-jump queries.
#[test]
fn a076_summary_pinned_tree_and_window_around() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("queries.sqlite"))?;
    let thread = storage.create_thread(None, "Inspect", ThreadMode::Act, None, None)?;
    let mut parent = None;
    let mut ids = Vec::new();
    for i in 0..8 {
        let role = if i % 2 == 0 {
            NodeRole::User
        } else {
            NodeRole::Assistant
        };
        let n = storage.append_node(thread.id.clone(), parent, role, format!("turn-{i}"), None)?;
        parent = Some(n.id.clone());
        ids.push(n.id);
    }
    let pin_id = ids.get(3).cloned().ok_or("missing node 3")?;
    storage.set_kv_meta(
        format!("thread_pinned_nodes:{}", thread.id),
        serde_json::to_string(&vec![pin_id.clone()])?,
    )?;
    storage.record_wallet_entry_with_usage(
        Some(thread.id.clone()),
        "p".to_owned(),
        "test-chat-model".to_owned(),
        MoneyMicros::from_micros(420),
        80,
        40,
        "settled".to_owned(),
        SpendPurpose::Chat,
    )?;

    let summary = storage.list_thread_summary(&thread.id)?;
    assert_eq!(
        (
            summary.total_nodes,
            summary.user_turns,
            summary.assistant_turns
        ),
        (8, 4, 4)
    );
    assert_eq!(
        (
            summary.pinned_count,
            summary.settled_cost_micros.as_micros()
        ),
        (1, 420)
    );
    let pinned = storage.list_pinned_nodes(&thread.id)?;
    assert_eq!(pinned.len(), 1);
    assert_eq!(pinned.first().map(|n| n.id.as_str()), Some(pin_id.as_str()));
    assert_eq!(storage.list_tree_outline(&thread.id)?.len(), 8);
    let around = storage.list_nodes_window_around(&thread.id, &pin_id, 2, 2)?;
    let contents: Vec<&str> = around.iter().map(|n| n.content.as_str()).collect();
    assert_eq!(contents, ["turn-1", "turn-2", "turn-3", "turn-4", "turn-5"]);
    Ok(())
}

/// Verifies lazy checkpoint metadata/blob split, batched unread-done summary, and indexed `kv_meta` delete.
#[test]
fn lazy_checkpoints_unread_summary_and_kv_index_plan() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("lazy.sqlite"))?;
    let thread = storage.create_thread(None, "Lazy", ThreadMode::Act, None, None)?;
    let node = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "hi".to_owned(),
        None,
    )?;

    let cp = storage.save_workspace_checkpoint(
        thread.id.clone(),
        None,
        Some(node.id),
        "src/lib.rs".to_owned(),
        "before".to_owned(),
        "after".to_owned(),
        vec![0xAB; 4096],
    )?;
    let metas = storage.list_checkpoints_metadata(&thread.id, 10)?;
    assert_eq!(metas.first().map(|m| m.pre_image_bytes), Some(4096));
    assert_eq!(
        storage.get_checkpoint_blob(&cp.id)?.map(|b| b.len()),
        Some(4096)
    );

    let run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::default(),
        worktree_path: None,
    })?;
    storage.update_agent_run(
        run.id,
        AgentRunUpdate {
            status: Some(RunStatus::Completed),
            ..AgentRunUpdate::default()
        },
    )?;
    assert_eq!(storage.list_unread_done_summary()?, Vec::new());
    storage.set_kv_meta(
        format!("thread.last_viewed_rev:{}", thread.id),
        "0".to_owned(),
    )?;
    let unread = storage.list_unread_done_summary()?;
    assert_eq!(unread.len(), 1);
    assert_eq!(
        unread
            .first()
            .map(|u| (u.thread_id.as_str(), u.has_viewed_rev)),
        Some((thread.id.as_str(), true))
    );

    let reader = storage.open_reader()?;
    let plan: String = reader.query_row(
        "EXPLAIN QUERY PLAN DELETE FROM kv_meta WHERE key = ?1",
        ["thread_todos:t1"],
        |r| r.get(3),
    )?;
    assert!(
        plan.contains("SEARCH kv_meta"),
        "expected indexed search: {plan}"
    );
    Ok(())
}

/// Batched `recover_interrupted_runs_atomic` marks active runs failed, interrupts BOTH
/// `NonIdempotent` and `ReplaySafe` stuck tool steps, and recovers orphaned `"started"` cron jobs.
#[test]
fn atomic_recovery_handles_replay_safe_steps_and_orphaned_cron_jobs() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("recovery.sqlite"))?;
    let thread = storage.create_thread(None, "Crash", ThreadMode::Act, None, None)?;
    let run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id,
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::default(),
        worktree_path: None,
    })?;
    storage.record_run_step(
        run.id.clone(),
        0,
        RunStepKind::ToolCall,
        "read".to_owned(),
        ToolRiskTier::Tier0ReadOnly,
        "k-read".to_owned(),
        "running".to_owned(),
        "{}".to_owned(),
        String::new(),
        0,
        None,
    )?;
    storage.record_run_step(
        run.id.clone(),
        1,
        RunStepKind::ToolCall,
        "shell".to_owned(),
        ToolRiskTier::Tier2ExternalSideEffect,
        "k-shell".to_owned(),
        "running".to_owned(),
        "{}".to_owned(),
        String::new(),
        0,
        None,
    )?;
    let job = storage.upsert_cron_job(CronJobRecord {
        id: String::new(),
        name: "nightly".to_owned(),
        workspace_id: DEFAULT_WORKSPACE_ID.to_owned(),
        assistant_id: DEFAULT_ASSISTANT_ID.to_owned(),
        schedule_expr: "every 1h".to_owned(),
        prompt: "check".to_owned(),
        mode: ThreadMode::Act,
        unattended_policy: UnattendedPolicy::default(),
        use_worktree: false,
        enabled: true,
        next_run_ms: 1000,
        last_run_id: Some("t-old".to_owned()),
        last_status: "started".to_owned(),
    })?;

    let batch = storage.recover_interrupted_runs_atomic(&["read", "grep", "glob"])?;
    assert_eq!(batch.recovered_runs.len(), 1);
    assert_eq!(batch.interrupted_non_idempotent_steps, 1);
    assert_eq!(batch.interrupted_replay_safe_steps, 1);
    assert_eq!(batch.recovered_cron_jobs, 1);

    let steps = storage.list_run_steps(&run.id)?;
    assert!(steps.iter().all(|s| s.status == "interrupted"));
    let jobs = storage.list_cron_jobs()?;
    let recovered_job = jobs.iter().find(|j| j.id == job.id).ok_or("missing job")?;
    assert_eq!(recovered_job.last_status, "interrupted");

    // Verify direct Connection::open still sees v16 cleanly after batched recovery.
    let conn = Connection::open(storage.db_path())?;
    let active_left: i64 = conn.query_row(
        "SELECT COUNT(*) FROM agent_runs WHERE status = 'running'",
        params![],
        |r| r.get(0),
    )?;
    assert_eq!(active_left, 0);
    Ok(())
}

#[test]
fn test_support_legacy_attachment_helpers_seed_and_sum_bytes()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("legacy-helper.sqlite"))?;
    let thread = storage.create_thread(None, "legacy-helper-test", ThreadMode::Act, None, None)?;

    assert_eq!(
        storage.read_legacy_attachments_bytes_for_test(&thread.id)?,
        (0, 0)
    );

    storage.seed_legacy_attachment_for_test(&thread.id, "aaaa", "bbb", "ccccc")?;
    storage.seed_legacy_attachment_for_test(&thread.id, "dddddd", "ee", "fffffff")?;

    assert_eq!(
        storage.read_legacy_attachments_bytes_for_test(&thread.id)?,
        (2, 27)
    );
    let refs = storage.list_attachment_refs(&thread.id)?;
    assert_eq!(refs.len(), 2);
    assert_eq!(refs.first().map(|r| r.sha256.as_str()), Some("aaaa"));
    assert_eq!(refs.get(1).map(|r| r.storage_rel_path.as_str()), Some("ee"));
    Ok(())
}

/// Atomic recovery must keep `batch.recovered_runs`, `engine_events_log`, and SQLite rows
/// aligned for active subagent (`interrupted`/`daemon_restart`) and non-subagent (`failed`) runs,
/// while leaving parked `stopped` subagent runs untouched.
#[test]
fn atomic_recovery_aligns_subagent_and_non_subagent_status_across_stores() -> TestResult {
    fn summary(r: &bistre_protocol::AgentRunRecord) -> (RunStatus, Option<&str>, Option<&str>) {
        (r.status, r.stop_reason.as_deref(), r.error_key.as_deref())
    }
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("subagent-recovery.sqlite"))?;
    let thread = storage.create_thread(None, "SubagentCrash", ThreadMode::Act, None, None)?;
    let make_run = |owner: Option<&str>, status: Option<RunStatus>, stop_reason: Option<&str>| {
        let created = storage.create_agent_run(CreateAgentRunParams {
            thread_id: thread.id.clone(),
            parent_run_id: None,
            root_node_id: None,
            mode: ThreadMode::Act,
            max_steps: 4,
            unattended_policy: UnattendedPolicy::default(),
            worktree_path: None,
        })?;
        storage.update_agent_run(
            created.id,
            AgentRunUpdate {
                status,
                worktree_owner: owner.map(|v| Some(v.to_owned())),
                stop_reason: stop_reason.map(|v| Some(v.to_owned())),
                ..AgentRunUpdate::default()
            },
        )
    };

    let subagent = make_run(Some("subagent"), None, None)?;
    let cron = make_run(Some("cron"), None, None)?;
    let default_run = make_run(None, None, None)?;
    let stopped_subagent = make_run(Some("subagent"), Some(RunStatus::Stopped), Some("parked"))?;

    let batch = storage.recover_interrupted_runs_atomic(&[])?;
    assert_eq!(batch.recovered_runs.len(), 3);

    let logged = storage.read_engine_events_after(0, 20)?;
    let logged_runs: Vec<_> = logged
        .into_iter()
        .filter_map(|rec| match rec.event {
            EngineEvent::RunStateChanged { run } => Some(run),
            _ => None,
        })
        .collect();
    assert_eq!(logged_runs.len(), 3);

    let err_key = Some(DiagnosticKey::RunInterrupted.as_key());
    let cases = [
        (&subagent.id, RunStatus::Interrupted, Some("daemon_restart")),
        (&cron.id, RunStatus::Failed, None),
        (&default_run.id, RunStatus::Failed, None),
    ];
    for (run_id, expected_status, expected_stop_reason) in cases {
        let expected = (expected_status, expected_stop_reason, err_key);
        let in_batch = batch
            .recovered_runs
            .iter()
            .find(|r| r.id == *run_id)
            .ok_or("missing recovered run in batch")?;
        let in_db = storage
            .get_agent_run(run_id)?
            .ok_or("missing recovered run in sqlite")?;
        let in_log = logged_runs
            .iter()
            .find(|r| r.id == *run_id)
            .ok_or("missing recovered run in engine_events_log")?;
        assert_eq!(summary(in_batch), expected);
        assert_eq!(summary(&in_db), expected);
        assert_eq!(summary(in_log), expected);
    }

    assert!(
        batch
            .recovered_runs
            .iter()
            .all(|r| r.id != stopped_subagent.id)
    );
    assert!(logged_runs.iter().all(|r| r.id != stopped_subagent.id));
    let parked = storage
        .get_agent_run(&stopped_subagent.id)?
        .ok_or("missing stopped subagent run")?;
    assert_eq!(summary(&parked), (RunStatus::Stopped, Some("parked"), None));
    Ok(())
}

/// Applying a patch updates `step_index`, `worktree_path`, `error_key`, and timestamps
/// while preserving immutable identity and metadata fields from the existing record.
#[test]
fn apply_agent_run_patch_updates_fields_and_preserves_existing_metadata() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("patch-fields.sqlite"))?;
    let thread = storage.create_thread(None, "PatchRun", ThreadMode::Act, None, None)?;
    let mut existing = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id,
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 7,
        unattended_policy: UnattendedPolicy::default(),
        worktree_path: None,
    })?;
    existing.created_at_ms = 50;
    existing.last_heartbeat_ms = 100;
    existing.updated_at_ms = 100;

    let err_key = DiagnosticKey::RunInterrupted.as_key().to_owned();
    let patched = harness_recovery::apply_agent_run_patch(
        existing.clone(),
        AgentRunUpdate {
            status: Some(RunStatus::WaitingApproval),
            step_index: Some(3),
            worktree_path: Some(Some("/tmp/wt-patch".to_owned())),
            error_key: Some(Some(err_key.clone())),
            ..AgentRunUpdate::default()
        },
        9_999,
    );

    assert_eq!(patched.id, existing.id);
    assert_eq!(patched.thread_id, existing.thread_id);
    assert_eq!(patched.max_steps, 7);
    assert_eq!(patched.created_at_ms, 50);
    assert_eq!(patched.status, RunStatus::WaitingApproval);
    assert_eq!(patched.step_index, 3);
    assert_eq!(patched.worktree_path.as_deref(), Some("/tmp/wt-patch"));
    assert_eq!(patched.error_key.as_deref(), Some(err_key.as_str()));
    assert_eq!(patched.last_heartbeat_ms, 9_999);
    assert_eq!(patched.updated_at_ms, 9_999);
    Ok(())
}
