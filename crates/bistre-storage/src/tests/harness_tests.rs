//! Unit tests for `harness.rs`.

use super::*;
use bistre_protocol::{
    AppSettings, BackgroundTaskStatus, GoalStatus, MemoryEntryRecord, MemoryScopeKind, NodeRole,
    ThreadMode, TrustPreset, UnattendedPolicy,
};

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn oversized_step_output_spills_hydrates_lazily() {
    let small = "{\"ok\":true}".to_owned();
    assert_eq!(spill_step_output(small.clone()), (small, None));
    let big = format!(
        "{{\"text\":\"{}\"}}",
        "x".repeat(MAX_INLINE_STEP_OUTPUT_BYTES + 10)
    );
    let (inline, blob) = spill_step_output(big.clone());
    assert!(inline.len() < 8 * 1024);
    assert!(inline.contains("\"overflow\":true"));
    assert_eq!(blob.map(String::from_utf8), Some(Ok(big)));
}

#[test]
fn spilled_step_output_roundtrips_v8_schema() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("v8.sqlite"))?;
    let thread = storage.create_thread(None, "Spill", ThreadMode::Act, None, None)?;
    let run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id,
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    let step = storage.record_run_step(
        run.id.clone(),
        0,
        RunStepKind::ToolCall,
        "shell".to_owned(),
        ToolRiskTier::Tier2ExternalSideEffect,
        "k0".to_owned(),
        bistre_protocol::RunStepStatus::Running,
        "{}".to_owned(),
        "{}".to_owned(),
        0,
        None,
    )?;
    let big = format!(
        "{{\"stdout\":\"{}\"}}",
        "y".repeat(MAX_INLINE_STEP_OUTPUT_BYTES * 2)
    );
    assert!(
        storage
            .complete_run_step(
                step.id.clone(),
                bistre_protocol::RunStepStatus::Completed,
                big.clone(),
                5
            )
            .is_ok()
    );
    let listed = storage.list_run_steps(&run.id);
    assert!(listed.is_ok_and(|steps| {
        steps
            .first()
            .is_some_and(|s| s.output_json.len() < 8 * 1024)
    }));
    let conn = storage.open_reader()?;
    let overflow: Option<Vec<u8>> = conn.query_row(
        "SELECT result_overflow FROM run_steps WHERE id = ?1",
        [&step.id],
        |r| r.get(0),
    )?;
    assert_eq!(
        overflow.map(|b| String::from_utf8_lossy(&b).into_owned()),
        Some(big)
    );
    Ok(())
}

#[test]
fn corrupt_event_row_skipped_during_replay() -> TestResult {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("events.db");
    let storage = StorageHandle::open(&db_path)?;
    let ev = |ms| EngineEvent::DraftSaved {
        thread_id: "t1".to_owned(),
        updated_at_ms: ms,
    };
    let c1 = storage.append_engine_event_log(Some("t1".to_owned()), &ev(1))?;
    // Inject a corrupt JSON row directly between two valid rows.
    crate::durability::open_writer_connection(&db_path, false)?.execute(
        "INSERT INTO engine_events_log (thread_id, event_json, created_at_ms) VALUES ('t1', '{bad json', 2)",
        [],
    )?;
    let c3 = storage.append_engine_event_log(Some("t1".to_owned()), &ev(3))?;
    let page = storage.read_engine_events_after(0, 2)?;
    assert_eq!(page.len(), 2);
    assert_eq!(page.first().map(|e| e.cursor), Some(c1));
    assert_eq!(page.get(1).map(|e| e.cursor), Some(c3));
    Ok(())
}

#[test]
fn forward_unknown_event_row_skipped_benignly() -> TestResult {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("forward_events.db");
    let storage = StorageHandle::open(&db_path)?;
    let ev = |ms| EngineEvent::DraftSaved {
        thread_id: "t1".to_owned(),
        updated_at_ms: ms,
    };
    let c1 = storage.append_engine_event_log(Some("t1".to_owned()), &ev(1))?;
    crate::durability::open_writer_connection(&db_path, false)?.execute(
        "INSERT INTO engine_events_log (thread_id, event_json, created_at_ms) VALUES ('t1', '{\"kind\":\"future_event_variant\",\"payload\":123}', 2)",
        [],
    )?;
    let c3 = storage.append_engine_event_log(Some("t1".to_owned()), &ev(3))?;
    let page = storage.read_engine_events_after(0, 10)?;
    assert_eq!(page.len(), 2);
    assert_eq!(page.first().map(|e| e.cursor), Some(c1));
    assert_eq!(page.get(1).map(|e| e.cursor), Some(c3));
    Ok(())
}

fn seed_mem(
    storage: &StorageHandle,
    scope: MemoryScopeKind,
    scope_id: &str,
    key: &str,
    content: &str,
    pinned: bool,
) -> Result<MemoryEntryRecord, Box<dyn std::error::Error>> {
    Ok(storage.upsert_memory_entry(
        None,
        scope,
        scope_id.into(),
        key.into(),
        content.into(),
        None,
        pinned,
    )?)
}

#[test]
fn scoped_memory_list_search_isolate_scopes() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("mem_scope.sqlite"))?;
    seed_mem(
        &storage,
        MemoryScopeKind::Global,
        "default",
        "g_note",
        "CANARY_GLOBAL",
        false,
    )?;
    seed_mem(
        &storage,
        MemoryScopeKind::Thread,
        "thread-a",
        "ta_note",
        "CANARY_TA",
        true,
    )?;
    seed_mem(
        &storage,
        MemoryScopeKind::Thread,
        "thread-b",
        "tb_note",
        "CANARY_TB",
        false,
    )?;
    seed_mem(
        &storage,
        MemoryScopeKind::Workspace,
        "ws-a",
        "wa_note",
        "CANARY_WA",
        true,
    )?;
    seed_mem(
        &storage,
        MemoryScopeKind::Workspace,
        "ws-b",
        "wb_note",
        "CANARY_WB",
        false,
    )?;
    storage.write(|conn| {
        conn.execute(
            "INSERT INTO memory_entries (id, scope, scope_id, key, content, source_thread_id, pinned, updated_at_ms) VALUES (?1, 'project', 'ws-b', 'legacy_proj', 'CANARY_PROJ', NULL, 0, 1)",
            ["legacy-proj-id"],
        )
        .map_err(crate::map_sqlite_err)?;
        Ok(())
    })?;

    let scope_b = crate::MemoryAccessScope::new("thread-b", Some("ws-b"));
    let all_b: Vec<String> = storage
        .list_memory_entries_scoped(None, &scope_b)?
        .into_iter()
        .map(|m| m.key)
        .collect();
    assert_eq!(all_b.len(), 3);
    assert!(all_b.contains(&"g_note".to_owned()));
    assert!(all_b.contains(&"tb_note".to_owned()));
    assert!(all_b.contains(&"wb_note".to_owned()));

    let thread_only_b =
        storage.list_memory_entries_scoped(Some(MemoryScopeKind::Thread), &scope_b)?;
    assert_eq!(thread_only_b.len(), 1);
    assert_eq!(
        thread_only_b.first().map(|m| m.key.as_str()),
        Some("tb_note")
    );

    let unassigned = crate::MemoryAccessScope::new("thread-c", None);
    let unassigned_all = storage.list_memory_entries_scoped(None, &unassigned)?;
    assert_eq!(unassigned_all.len(), 1);
    assert_eq!(
        unassigned_all.first().map(|m| m.key.as_str()),
        Some("g_note")
    );
    assert_eq!(
        storage.list_memory_entries_scoped(Some(MemoryScopeKind::Workspace), &unassigned)?,
        Vec::new()
    );

    // FTS5 search path enforces the exact same scope isolation.
    let fts_hits: Vec<String> = storage
        .search_memory_entries_scoped("CANARY", None, &scope_b, 12)?
        .into_iter()
        .map(|m| m.key)
        .collect();
    assert_eq!(fts_hits.len(), 3);
    assert!(!fts_hits.contains(&"ta_note".to_owned()));
    assert!(!fts_hits.contains(&"wa_note".to_owned()));

    // Force scan fallback (`fts_stale = true`) and verify identical scope isolation.
    storage.mark_fts_stale();
    let scan_hits: Vec<String> = storage
        .search_memory_entries_scoped("CANARY", None, &scope_b, 12)?
        .into_iter()
        .map(|m| m.key)
        .collect();
    assert_eq!(scan_hits.len(), 3);
    assert!(!scan_hits.contains(&"ta_note".to_owned()));
    assert!(!scan_hits.contains(&"wa_note".to_owned()));
    assert_eq!(
        storage.search_memory_entries_scoped(
            "CANARY",
            Some(MemoryScopeKind::Workspace),
            &unassigned,
            12
        )?,
        Vec::new()
    );
    Ok(())
}

fn mk_mem(
    id: &str,
    scope: MemoryScopeKind,
    scope_id: &str,
    key: &str,
    content: &str,
    pinned: bool,
) -> MemoryEntryRecord {
    MemoryEntryRecord {
        id: id.into(),
        scope,
        scope_id: scope_id.into(),
        key: key.into(),
        content: content.into(),
        source_thread_id: None,
        pinned,
        updated_at_ms: 0,
    }
}

#[test]
fn scoped_memory_upsert_delete_block_cross() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("mem_mut.sqlite"))?;
    let thread_entry = seed_mem(
        &storage,
        MemoryScopeKind::Thread,
        "thread-a",
        "secret_a",
        "ORIGINAL_THREAD_A",
        false,
    )?;
    let workspace_entry = seed_mem(
        &storage,
        MemoryScopeKind::Workspace,
        "ws-alpha",
        "secret_wa",
        "ORIGINAL_WORKSPACE_A",
        false,
    )?;
    let scope_b = crate::MemoryAccessScope::new("thread-b", Some("ws-beta"));

    // Cross-thread overwrite by existing ID fails even when targeting global scope.
    let err_hijack = storage
        .upsert_memory_entry_scoped(
            &scope_b,
            mk_mem(
                &thread_entry.id,
                MemoryScopeKind::Global,
                "default",
                "hijack",
                "OVERWRITTEN",
                false,
            ),
        )
        .err()
        .map(|e| e.key);
    assert_eq!(err_hijack, Some(DiagnosticKey::ToolPathDenied));

    // Cross-workspace target scope fails.
    let err_ws = storage
        .upsert_memory_entry_scoped(
            &scope_b,
            mk_mem(
                "",
                MemoryScopeKind::Workspace,
                "ws-alpha",
                "inject",
                "POISON",
                false,
            ),
        )
        .err()
        .map(|e| e.key);
    assert_eq!(err_ws, Some(DiagnosticKey::ToolPathDenied));

    // Cross-thread and cross-workspace deletes fail with StorageNotFound.
    assert_eq!(
        storage
            .delete_memory_entry_scoped(thread_entry.id.clone(), &scope_b)
            .err()
            .map(|e| e.key),
        Some(DiagnosticKey::StorageNotFound)
    );
    assert_eq!(
        storage
            .delete_memory_entry_scoped(workspace_entry.id.clone(), &scope_b)
            .err()
            .map(|e| e.key),
        Some(DiagnosticKey::StorageNotFound)
    );

    // Original rows remain intact; owned entries can still be created, updated, and deleted.
    let owned = storage.upsert_memory_entry_scoped(
        &scope_b,
        mk_mem(
            "",
            MemoryScopeKind::Thread,
            "thread-b",
            "own_note",
            "v1",
            false,
        ),
    )?;
    let updated = storage.upsert_memory_entry_scoped(
        &scope_b,
        mk_mem(
            &owned.id,
            MemoryScopeKind::Thread,
            "thread-b",
            "own_note",
            "v2",
            true,
        ),
    )?;
    assert_eq!(updated.content, "v2");
    storage.delete_memory_entry_scoped(owned.id, &scope_b)?;

    let remaining = storage.list_memory_entries(None)?;
    assert_eq!(remaining.len(), 2);
    assert!(
        remaining
            .iter()
            .any(|m| m.id == thread_entry.id && m.content == "ORIGINAL_THREAD_A")
    );
    assert!(
        remaining
            .iter()
            .any(|m| m.id == workspace_entry.id && m.content == "ORIGINAL_WORKSPACE_A")
    );
    Ok(())
}

#[test]
fn memory_access_scope_permits_global_workspace() -> TestResult {
    let scope_b = crate::MemoryAccessScope::new("thread-b", Some(" ws-beta "));
    let unassigned = crate::MemoryAccessScope::new("thread-c", Some("   "));

    assert!(scope_b.allows(MemoryScopeKind::Global, "default"));
    assert!(scope_b.allows(MemoryScopeKind::Thread, "thread-b"));
    assert!(!scope_b.allows(MemoryScopeKind::Thread, "thread-a"));
    assert!(scope_b.allows(MemoryScopeKind::Workspace, "ws-beta"));
    assert!(!scope_b.allows(MemoryScopeKind::Workspace, "ws-alpha"));
    assert!(unassigned.allows(MemoryScopeKind::Global, "default"));
    assert!(!unassigned.allows(MemoryScopeKind::Workspace, "ws-beta"));
    assert!(!unassigned.allows(MemoryScopeKind::Workspace, ""));

    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("mem_allow.sqlite"))?;
    let global_entry = storage.upsert_memory_entry_scoped(
        &scope_b,
        mk_mem(
            "",
            MemoryScopeKind::Global,
            "default",
            "g_ok",
            "global",
            false,
        ),
    )?;
    let workspace_entry = storage.upsert_memory_entry_scoped(
        &scope_b,
        mk_mem(
            "",
            MemoryScopeKind::Workspace,
            "ws-beta",
            "w_ok",
            "workspace",
            false,
        ),
    )?;
    assert_eq!(global_entry.scope, MemoryScopeKind::Global);
    assert_eq!(workspace_entry.scope, MemoryScopeKind::Workspace);
    assert_eq!(workspace_entry.scope_id, "ws-beta");

    storage.delete_memory_entry_scoped(global_entry.id, &scope_b)?;
    storage.delete_memory_entry_scoped(workspace_entry.id, &scope_b)?;
    assert_eq!(storage.list_memory_entries(None)?, Vec::new());
    Ok(())
}

#[test]
fn replay_ring_purge_drops_matching_entries() {
    let ring = crate::harness_recovery::EventReplayRing::default();
    let mk_record = |cursor: u64, thread_id: Option<&str>| {
        let ev = EngineEvent::DiagnosticRaised {
            key: DiagnosticKey::RunInterrupted,
            detail_code: Some(format!("ev_{cursor}")),
        };
        CursorEventRecord::from_event(
            cursor,
            thread_id.map(str::to_owned),
            &ev,
            i64::try_from(cursor).unwrap_or(0),
        )
    };
    ring.push(mk_record(1, Some("thread-a")).unwrap_or_else(|_| unreachable!()));
    ring.push(mk_record(2, Some("thread-b")).unwrap_or_else(|_| unreachable!()));
    ring.push(mk_record(3, None).unwrap_or_else(|_| unreachable!()));

    ring.purge_thread("thread-a");
    assert!(ring.read_after(0, 10).is_none());
    let after_first = ring
        .read_after(1, 10)
        .map(|items| items.into_iter().map(|r| r.cursor).collect::<Vec<_>>());
    assert_eq!(after_first, Some(vec![2, 3]));

    ring.clear();
    assert!(ring.read_after(1, 10).is_none());
}

#[test]
fn replay_ring_read_excludes_cursor_boundary() {
    let ring = crate::harness_recovery::EventReplayRing::default();
    let mk_record = |cursor: u64| {
        let ev = EngineEvent::DiagnosticRaised {
            key: DiagnosticKey::RunInterrupted,
            detail_code: Some(format!("ev_{cursor}")),
        };
        CursorEventRecord::from_event(
            cursor,
            Some("thread-a".to_owned()),
            &ev,
            i64::try_from(cursor).unwrap_or(0),
        )
    };
    ring.push(mk_record(1).unwrap_or_else(|_| unreachable!()));
    ring.push(mk_record(2).unwrap_or_else(|_| unreachable!()));
    ring.push(mk_record(3).unwrap_or_else(|_| unreachable!()));

    let cursors = |after: u64| {
        ring.read_after(after, 10)
            .map(|items| items.into_iter().map(|r| r.cursor).collect::<Vec<_>>())
    };
    assert_eq!(cursors(0), Some(vec![1, 2, 3]));
    assert_eq!(cursors(1), Some(vec![2, 3]));
    assert_eq!(cursors(2), Some(vec![3]));
    assert_eq!(cursors(3), Some(Vec::new()));
}

#[test]
fn boot_snapshot_unknown_settings_enums() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("boot_unknown.sqlite"))?;
    let mut settings_val = serde_json::to_value(AppSettings::default())?;
    if let Some(obj) = settings_val.as_object_mut() {
        obj.insert(
            "trust_preset".to_owned(),
            serde_json::json!("future_preset"),
        );
        obj.insert(
            "unattended_policy".to_owned(),
            serde_json::json!("future_policy"),
        );
    }
    storage.set_kv_meta("app_settings_v1".to_owned(), settings_val.to_string())?;

    let snap = storage.load_boot_snapshot(10)?;
    assert_eq!(snap.settings.trust_preset, TrustPreset::Strict);
    assert_eq!(
        snap.settings.unattended_policy,
        UnattendedPolicy::PauseAndNotify
    );

    if let Some(obj) = settings_val.as_object_mut() {
        obj.insert("trust_preset".to_owned(), serde_json::json!(42));
    }
    storage.set_kv_meta("app_settings_v1".to_owned(), settings_val.to_string())?;
    let non_string_err = storage
        .load_boot_snapshot(10)
        .err()
        .ok_or("expected non-string enum value to fail")?;
    assert_eq!(non_string_err.key, DiagnosticKey::InvalidInput);
    assert_eq!(
        non_string_err.detail_code.as_deref(),
        Some("settings_json_corrupt")
    );

    storage.set_kv_meta("app_settings_v1".to_owned(), "{corrupt json".to_owned())?;
    let syntax_err = storage
        .load_boot_snapshot(10)
        .err()
        .ok_or("expected malformed JSON to fail")?;
    assert_eq!(syntax_err.key, DiagnosticKey::InvalidInput);
    assert_eq!(
        syntax_err.detail_code.as_deref(),
        Some("settings_json_corrupt")
    );
    Ok(())
}

#[test]
fn event_log_replays_unknown_nested_enums() -> TestResult {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("nested_unknown_events.db");
    let storage = StorageHandle::open(&db_path)?;
    let conn = crate::durability::open_writer_connection(&db_path, false)?;
    let payloads = [
        r#"{"kind":"goal_updated","thread_id":"t1","objective":"ship","status":"future_goal_state","completed":false,"summary":"s","verification":"v","check_count":1,"max_checks":3}"#,
        r#"{"kind":"background_task_updated","task":{"id":"bg1","thread_id":"t1","run_id":null,"label":"build","command":"cargo test","status":"future_bg_state","is_daemon":false,"exit_code":null,"output_tail":"","output_overflow_path":null,"started_at_ms":1,"finished_at_ms":null}}"#,
        r#"{"kind":"tool_approval_requested","thread_id":"t1","run_id":"r1","call_id":"c1","tool_name":"shell","arguments_json":"{}","risk_tier":"future_tier_4"}"#,
        r#"{"kind":"node_committed","node":{"id":"n1","thread_id":"t1","parent_id":null,"role":"future_role","content":"hi","provider_meta_json":null,"created_at_ms":4}}"#,
        r#"{"kind":"subagent_transcript_updated","thread_id":"t1","parent_run_id":"r1","sub_run_id":"sr1","role":"future_role","content":"step","step_index":1}"#,
    ];
    for (idx, payload) in payloads.iter().enumerate() {
        let ts = i64::try_from(idx + 1).unwrap_or(1);
        conn.execute(
            "INSERT INTO engine_events_log (thread_id, event_json, created_at_ms) VALUES ('t1', ?1, ?2)",
            rusqlite::params![payload, ts],
        )?;
    }

    let replayed = storage.read_engine_events_after(0, 10)?;
    assert_eq!(replayed.len(), payloads.len());
    let decoded: Vec<EngineEvent> = replayed
        .iter()
        .map(|r| serde_json::from_str::<EngineEvent>(r.event.get()))
        .collect::<Result<_, _>>()?;
    assert!(matches!(
        decoded.first(),
        Some(EngineEvent::GoalUpdated {
            status: GoalStatus::Active,
            ..
        })
    ));
    assert!(matches!(
        decoded.get(1),
        Some(EngineEvent::BackgroundTaskUpdated { task })
            if task.status == BackgroundTaskStatus::Failed
    ));
    assert!(matches!(
        decoded.get(2),
        Some(EngineEvent::ToolApprovalRequested {
            risk_tier: ToolRiskTier::Tier3Blocked,
            ..
        })
    ));
    assert!(matches!(
        decoded.get(3),
        Some(EngineEvent::NodeCommitted { node }) if node.role == NodeRole::Unknown
    ));
    assert!(matches!(
        decoded.get(4),
        Some(EngineEvent::SubagentTranscriptUpdated {
            role: NodeRole::Unknown,
            ..
        })
    ));
    Ok(())
}

#[test]
fn concurrent_agent_run_reads_never_see_torn_streamed_chunks() -> TestResult {
    use std::sync::atomic::{AtomicBool, AtomicUsize};

    const EXPECTED: &str = "hello streamed world";
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("run_snap.sqlite"))?;
    let thread = storage.create_thread(None, "SnapRun", ThreadMode::Act, None, None)?;
    let run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    storage.append_agent_run_chunks(vec![
        crate::wal_maintenance::StagedChunkWrite {
            run_id: run.id.clone(),
            kind: crate::wal_maintenance::ChunkKind::Text,
            seq: 1,
            payload: "hello ".to_owned(),
        },
        crate::wal_maintenance::StagedChunkWrite {
            run_id: run.id.clone(),
            kind: crate::wal_maintenance::ChunkKind::Text,
            seq: 2,
            payload: "streamed world".to_owned(),
        },
    ])?;

    let done = Arc::new(AtomicBool::new(false));
    let torn = Arc::new(AtomicUsize::new(0));
    let mut readers = Vec::new();
    for use_list in [false, true] {
        let s = Arc::clone(&storage);
        let d = Arc::clone(&done);
        let t = Arc::clone(&torn);
        let tid = thread.id.clone();
        let rid = run.id.clone();
        readers.push(std::thread::spawn(move || {
            while !d.load(Ordering::Acquire) {
                let rec_opt = if use_list {
                    if let Ok(mut v) = s.list_agent_runs(Some(&tid), false, 10) {
                        v.pop()
                    } else {
                        t.fetch_add(1, Ordering::Relaxed);
                        None
                    }
                } else if let Ok(rec) = s.get_agent_run(&rid) {
                    rec
                } else {
                    t.fetch_add(1, Ordering::Relaxed);
                    None
                };
                if let Some(rec) = rec_opt
                    && rec.partial_text_buffer != EXPECTED
                {
                    t.fetch_add(1, Ordering::Relaxed);
                }
            }
        }));
    }

    for _ in 0..80 {
        storage.update_agent_run(
            run.id.clone(),
            AgentRunUpdate {
                status: Some(RunStatus::Completed),
                partial_text_buffer: Some(EXPECTED.to_owned()),
                ..AgentRunUpdate::default()
            },
        )?;
        let rid = run.id.clone();
        storage.write_tx(move |tx| {
            exec_cached(
                tx,
                "UPDATE agent_runs SET status = 'running', partial_text_buffer = '' WHERE id = ?1",
                [&rid],
            )?;
            exec_cached(
                tx,
                "INSERT INTO agent_run_chunks (run_id, kind, seq, chunk, created_at_ms) VALUES (?1, 'text', 1, 'hello ', 1), (?1, 'text', 2, 'streamed world', 2)",
                [&rid],
            )?;
            Ok(())
        })?;
    }

    done.store(true, Ordering::Release);
    for handle in readers {
        handle.join().map_err(|_| "reader panicked")?;
    }
    assert_eq!(
        torn.load(Ordering::Acquire),
        0,
        "get_agent_run and list_agent_runs must never observe empty or duplicated streamed text"
    );
    Ok(())
}

#[test]
fn update_agent_run_rejects_illegal_terminal_transitions_under_contention() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("atomic_transitions.sqlite"))?;
    let thread = storage.create_thread(None, "AtomicRace", ThreadMode::Act, None, None)?;

    let mut illegal_commits = 0usize;
    for _ in 0..24 {
        let run = storage.create_agent_run(CreateAgentRunParams {
            thread_id: thread.id.clone(),
            parent_run_id: None,
            root_node_id: None,
            mode: ThreadMode::Act,
            max_steps: 4,
            unattended_policy: UnattendedPolicy::PauseAndNotify,
            worktree_path: None,
        })?;
        let barrier = Arc::new(std::sync::Barrier::new(3));
        let (s1, s2, s3) = (
            Arc::clone(&storage),
            Arc::clone(&storage),
            Arc::clone(&storage),
        );
        let (r1, r2, r3) = (run.id.clone(), run.id.clone(), run.id.clone());
        let (b1, b2, b3) = (
            Arc::clone(&barrier),
            Arc::clone(&barrier),
            Arc::clone(&barrier),
        );

        let t1 = std::thread::spawn(move || {
            b1.wait();
            s1.update_agent_run(
                r1,
                AgentRunUpdate {
                    status: Some(RunStatus::Completed),
                    ..AgentRunUpdate::default()
                },
            )
        });
        let t2 = std::thread::spawn(move || {
            b2.wait();
            s2.update_agent_run(
                r2,
                AgentRunUpdate {
                    status: Some(RunStatus::WaitingApproval),
                    ..AgentRunUpdate::default()
                },
            )
        });
        let t3 = std::thread::spawn(move || {
            b3.wait();
            s3.update_non_terminal_agent_run(
                r3,
                AgentRunUpdate {
                    status: Some(RunStatus::Failed),
                    ..AgentRunUpdate::default()
                },
            )
        });

        let (res1, res2, res3) = (
            t1.join().map_err(|_| "t1 panicked")?,
            t2.join().map_err(|_| "t2 panicked")?,
            t3.join().map_err(|_| "t3 panicked")?,
        );
        let final_run = storage
            .get_agent_run(&run.id)?
            .ok_or("missing contended run")?;
        if !matches!(final_run.status, RunStatus::Completed | RunStatus::Failed) {
            illegal_commits += 1;
        }
        // Once terminal, any subsequent transition must fail closed and leave the row intact.
        let after = storage.update_agent_run(
            run.id.clone(),
            AgentRunUpdate {
                status: Some(RunStatus::Running),
                ..AgentRunUpdate::default()
            },
        );
        assert!(after.is_err());
        assert!(
            storage
                .update_non_terminal_agent_run(
                    run.id.clone(),
                    AgentRunUpdate {
                        status: Some(RunStatus::Cancelled),
                        ..AgentRunUpdate::default()
                    },
                )?
                .is_none()
        );
        let unchanged = storage.get_agent_run(&run.id)?.ok_or("missing final run")?;
        assert_eq!(unchanged.status, final_run.status);
        // If Completed won first, WaitingApproval could not have succeeded after it.
        if res1.is_ok() && res2.is_ok() {
            assert_eq!(final_run.status, RunStatus::Completed);
        }
        if matches!(res3, Ok(Some(_))) {
            assert_eq!(final_run.status, RunStatus::Failed);
        }
    }
    assert_eq!(illegal_commits, 0);
    Ok(())
}

#[test]
fn list_unread_done_summary_excludes_waiting_for_tasks() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("unread_waiting_tasks.sqlite"))?;
    let waiting_thread = storage.create_thread(None, "Waiting", ThreadMode::Act, None, None)?;
    let done_thread = storage.create_thread(None, "Done", ThreadMode::Act, None, None)?;

    for tid in [&waiting_thread.id, &done_thread.id] {
        storage.append_node(
            tid.clone(),
            None,
            NodeRole::Assistant,
            "reply".to_owned(),
            None,
        )?;
        storage.set_kv_meta(format!("thread.last_viewed_rev:{tid}"), "0".to_owned())?;
    }

    let waiting_run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: waiting_thread.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    storage.update_agent_run(
        waiting_run.id,
        AgentRunUpdate {
            status: Some(RunStatus::WaitingForTasks),
            ..AgentRunUpdate::default()
        },
    )?;

    let done_run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: done_thread.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    storage.update_agent_run(
        done_run.id,
        AgentRunUpdate {
            status: Some(RunStatus::Completed),
            ..AgentRunUpdate::default()
        },
    )?;

    let unread = storage.list_unread_done_summary()?;
    let thread_ids: Vec<&str> = unread.iter().map(|e| e.thread_id.as_str()).collect();
    assert_eq!(thread_ids, vec![done_thread.id.as_str()]);
    Ok(())
}
