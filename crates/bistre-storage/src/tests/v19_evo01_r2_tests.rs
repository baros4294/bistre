//! Tests for v19 subagent isolation & mailbox, `memory_entries_fts`, scoped `history_search`,
//! `EVO-01` revert-fail optimizations, forensic zero-remnant verification, and `R2-S*` hardening.

use std::fs;
use std::io::Write;
use std::path::Path;
use std::sync::atomic::Ordering;

use bistre_protocol::{NodeRole, RunStatus, ThreadMode, UnattendedPolicy};
use tempfile::tempdir;

use crate::wal_maintenance::{ChunkKind, StagedChunkWrite};
use crate::{AgentRunUpdate, CreateAgentRunParams, ScopedHistoryQuery, StorageHandle};

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn v19_subagent_transcript_isolation_and_fifo_mailbox_cascade() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("subagent_v19.sqlite"))?;
    let thread = storage.create_thread(None, "Parent Thread", ThreadMode::Act, None, None)?;
    let _user = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "parent alpha".to_owned(),
        None,
    )?;

    let child_run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::default(),
        worktree_path: Some("/tmp/wt-sub1".to_owned()),
    })?;

    // Verify new v19 columns exist on agent_runs alongside reused worktree_path.
    let reader = storage.open_reader()?;
    let (depth, owner, held_by): (i64, Option<String>, Option<String>) = reader.query_row(
        "SELECT spawn_depth, worktree_owner, held_by FROM agent_runs WHERE id = ?1",
        [&child_run.id],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
    )?;
    assert_eq!(depth, 0);
    assert_eq!(owner, None);
    assert_eq!(held_by, None);
    drop(reader);

    // Child transcript is isolated from parent nodes and default FTS5 search.
    let child_msg = storage.append_subagent_transcript_node(
        child_run.id.clone(),
        thread.id.clone(),
        NodeRole::Assistant,
        "secret_subagent_needle_xyz".to_owned(),
        None,
    )?;
    assert_eq!(
        storage.list_subagent_transcript_nodes(&child_run.id)?,
        vec![child_msg]
    );
    assert!(
        storage
            .search_nodes("secret_subagent_needle_xyz", None, 10)?
            .is_empty(),
        "subagent child transcript must not leak into default FTS5 queries"
    );

    // Durable FIFO steering mailbox preserves seq ordering and marks consumed_by_step.
    let m1 = storage.enqueue_subagent_mailbox(
        child_run.id.clone(),
        "parent",
        "next_step",
        "first steer".to_owned(),
    )?;
    let m2 = storage.enqueue_subagent_mailbox(
        child_run.id.clone(),
        "user",
        "interrupt",
        "second steer".to_owned(),
    )?;
    assert!(m1.seq < m2.seq);
    let c1 = storage
        .consume_next_subagent_mailbox(child_run.id.clone(), 1)?
        .ok_or("expected first mailbox message")?;
    assert_eq!(c1.id, m1.id);
    assert_eq!(c1.consumed_by_step, Some(1));
    let c2 = storage
        .consume_next_subagent_mailbox(child_run.id.clone(), 2)?
        .ok_or("expected second mailbox message")?;
    assert_eq!(c2.id, m2.id);
    assert!(
        storage
            .consume_next_subagent_mailbox(child_run.id.clone(), 3)?
            .is_none()
    );

    // Deleting the parent thread cascades child transcripts and mailbox rows cleanly.
    storage.delete_thread(thread.id)?;
    assert_eq!(
        storage.list_subagent_transcript_nodes(&child_run.id)?.len(),
        0
    );
    storage.shutdown()?;
    Ok(())
}

#[test]
fn v19_memory_entries_fts_and_nul_stripping() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("fts_mem_v19.sqlite"))?;

    storage.upsert_memory_entry(
        None,
        "project".to_owned(),
        "ws-a".to_owned(),
        "Rust SQLite Tuning".to_owned(),
        "Enable secure_delete and FTS5 BM25 ranking for memory".to_owned(),
        None,
        false,
    )?;
    let mem_hits =
        storage.search_memory_entries("BM25\0ranking", Some("project"), Some("ws-a"), 10)?;
    assert_eq!(mem_hits.len(), 1);
    assert_eq!(
        mem_hits.first().map(|m| m.key.as_str()),
        Some("Rust SQLite Tuning")
    );
    storage.shutdown()?;
    Ok(())
}

struct ScopedHistoryFixture {
    storage: std::sync::Arc<StorageHandle>,
    t1_id: String,
    t_priv_id: String,
}

fn seed_scoped_history_fixture(
    path: &Path,
) -> Result<ScopedHistoryFixture, Box<dyn std::error::Error>> {
    let storage = StorageHandle::open(path.join("fts_hist_v19.sqlite"))?;
    let ws_id = "ws_alpha".to_owned();
    storage.write({
        let id = ws_id.clone();
        move |conn| {
            crate::project_repo::upsert_workspace_on(
                conn,
                &id,
                "Alpha WS",
                Some("/repo/alpha"),
                "",
                1,
            )
        }
    })?;
    let t1 = storage.create_thread(Some(ws_id.clone()), "Work 1", ThreadMode::Act, None, None)?;
    let t2 = storage.create_thread(Some(ws_id.clone()), "Work 2", ThreadMode::Act, None, None)?;
    let t_priv = storage.create_thread(
        Some(ws_id),
        "Private",
        ThreadMode::Act,
        Some("private"),
        None,
    )?;
    for (tid, body) in [
        (&t1.id, "alpha_token unique_one"),
        (&t2.id, "alpha_token unique_two"),
        (&t_priv.id, "alpha_token secret_private_payload"),
    ] {
        storage.append_node(
            tid.clone(),
            None,
            NodeRole::Assistant,
            body.to_owned(),
            None,
        )?;
    }
    Ok(ScopedHistoryFixture {
        storage,
        t1_id: t1.id,
        t_priv_id: t_priv.id,
    })
}

#[test]
fn v19_scoped_history_search_enforces_workspace_and_privacy() -> TestResult {
    let dir = tempdir()?;
    let fx = seed_scoped_history_fixture(dir.path())?;
    let local_hits = fx.storage.search_nodes_scoped(
        "alpha_token\0",
        &ScopedHistoryQuery {
            thread_id: &fx.t1_id,
            allow_cross_thread: false,
            workspace_root: Some("/repo/alpha"),
        },
        10,
    )?;
    assert_eq!(local_hits.len(), 1);
    assert_eq!(
        local_hits.first().map(|h| h.thread_id.as_str()),
        Some(fx.t1_id.as_str())
    );
    let cross_hits = fx.storage.search_nodes_scoped(
        "alpha_token",
        &ScopedHistoryQuery {
            thread_id: &fx.t1_id,
            allow_cross_thread: true,
            workspace_root: Some("/repo/alpha"),
        },
        10,
    )?;
    assert_eq!(cross_hits.len(), 2);
    assert!(cross_hits.iter().all(|h| h.thread_id != fx.t_priv_id));
    fx.storage.shutdown()?;
    Ok(())
}

#[test]
fn v19_scoped_history_search_falls_back_to_ranked_or() -> TestResult {
    let dir = tempdir()?;
    let fx = seed_scoped_history_fixture(dir.path())?;
    let or_hits = fx.storage.search_nodes_scoped(
        "unique_one nonexistent_term_zzz",
        &ScopedHistoryQuery {
            thread_id: &fx.t1_id,
            allow_cross_thread: false,
            workspace_root: None,
        },
        10,
    )?;
    assert_eq!(or_hits.len(), 1);
    assert_eq!(
        or_hits.first().map(|h| h.thread_id.as_str()),
        Some(fx.t1_id.as_str())
    );
    fx.storage.shutdown()?;
    Ok(())
}

fn write_fixture_bytes(path: &Path, data: &[u8]) -> TestResult {
    let mut f = fs::File::create(path)?;
    f.write_all(data)?;
    Ok(())
}

fn path_present(path: &Path) -> bool {
    fs::metadata(path).is_ok()
}

/// EVO-01 revert-fail tests:
/// 1. Idle readers stay warm across steady-state `delete_thread` (quiesce does not drain idle).
/// 2. Batched `kv_meta` delete removes all 10 per-thread keys and leaves zero forensic byte remnants.
/// 3. `has_pre_migration_backups` gates filesystem backup scans after the first prune.
#[test]
fn evo01_warm_readers_batched_kv_meta_backup_gate_and_zero_remnants() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("evo01.sqlite");
    let storage = StorageHandle::open(&db_path)?;

    // Warm 2 idle readers into the pool.
    let r1 = storage.open_reader()?;
    let r2 = storage.open_reader()?;
    drop((r1, r2));
    assert_eq!(storage.read_pool.counts().0, 2);

    // Seed a pre-migration backup file; first delete must prune it and clear the gate flag.
    let stale_bak_1 = dir.path().join("evo01.sqlite.pre-v15.bak");
    write_fixture_bytes(&stale_bak_1, b"FORENSIC_BAK_SECRET_1")?;
    assert!(storage.has_pre_migration_backups.load(Ordering::Acquire));

    let needle = "FORENSIC_EVO01_NEEDLE_9F8E7D6C";
    let t1 = storage.create_thread(None, needle, ThreadMode::Act, None, None)?;
    storage.append_node(t1.id.clone(), None, NodeRole::User, needle.to_owned(), None)?;
    for prefix in crate::thread_repo::THREAD_KV_PREFIXES {
        storage.set_kv_meta(format!("{prefix}{}", t1.id), needle.to_owned())?;
    }

    storage.delete_thread(t1.id.clone())?;
    storage.flush_forensic_scrub()?;

    // Optimization 1 revert-fail: idle readers remain warm (not drained) after clean checkpoint.
    assert!(
        storage.read_pool.counts().0 >= 2,
        "EVO-01 regression: idle readers were drained during clean delete_thread"
    );

    // Optimization 2 revert-fail: all 10 per-thread kv_meta keys are gone.
    for prefix in crate::thread_repo::THREAD_KV_PREFIXES {
        assert_eq!(storage.get_kv_meta(&format!("{prefix}{}", t1.id))?, None);
    }

    // Optimization 3 revert-fail: first delete pruned stale_bak_1 and cleared the flag;
    // a subsequent steady-state delete skips the filesystem read_dir walk.
    assert!(!path_present(&stale_bak_1));
    assert!(!storage.has_pre_migration_backups.load(Ordering::Acquire));

    let synthetic_after = dir.path().join("evo01.sqlite.pre-v15.bak");
    write_fixture_bytes(&synthetic_after, b"gate-check")?;
    let t2 = storage.create_thread(None, "Second", ThreadMode::Act, None, None)?;
    storage.append_node(
        t2.id.clone(),
        None,
        NodeRole::User,
        "second".to_owned(),
        None,
    )?;
    storage.delete_thread(t2.id)?;
    storage.flush_forensic_scrub()?;
    assert!(
        path_present(&synthetic_after),
        "EVO-01 regression: steady-state delete walked filesystem despite has_pre_migration_backups == false"
    );
    fs::remove_file(&synthetic_after)?;

    // Forensic zero-remnant byte-scan across DB and WAL files.
    for suffix in ["", "-wal", "-shm"] {
        let p = dir.path().join(format!("evo01.sqlite{suffix}"));
        if path_present(&p) {
            let bytes = fs::read(&p)?;
            assert!(
                !bytes.windows(needle.len()).any(|w| w == needle.as_bytes()),
                "forensic remnant found in {}",
                p.display()
            );
        }
    }

    storage.shutdown()?;
    Ok(())
}

fn read_staged_chunks(
    storage: &StorageHandle,
    run_id: &str,
) -> Result<Vec<(i64, String)>, Box<dyn std::error::Error>> {
    let reader = storage.open_reader()?;
    let mut stmt = reader
        .prepare("SELECT seq, chunk FROM agent_run_chunks WHERE run_id = ?1 ORDER BY seq ASC")?;
    let rows = stmt
        .query_map([run_id], |r| {
            Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?))
        })?
        .collect::<Result<Vec<_>, _>>()?;
    Ok(rows)
}

#[test]
fn r2_s2_monotonic_chunks_and_r2_s7_terminal_clear_and_empty_parent_guard() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("r2_chunks.sqlite"))?;
    let thread = storage.create_thread(None, "Chunks", ThreadMode::Act, None, None)?;
    let run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::default(),
        worktree_path: None,
    })?;

    // R2-S2: second hop starting at seq 0 must not overwrite hop 1 chunks.
    storage.append_agent_run_chunks(vec![StagedChunkWrite {
        run_id: run.id.clone(),
        kind: ChunkKind::Text,
        seq: 0,
        payload: "hop1".to_owned(),
    }])?;
    storage.append_agent_run_chunks(vec![StagedChunkWrite {
        run_id: run.id.clone(),
        kind: ChunkKind::Text,
        seq: 0,
        payload: "hop2".to_owned(),
    }])?;
    let chunks = read_staged_chunks(&storage, &run.id)?;
    assert_eq!(chunks.len(), 2);
    let first = chunks.first().ok_or("missing first chunk")?;
    let second = chunks.get(1).ok_or("missing second chunk")?;
    assert_eq!(first.1, "hop1");
    assert_eq!(second.1, "hop2");
    assert!(second.0 > first.0);

    // R2-S7: non-empty partial_text_buffer preserves chunks; empty string clears them.
    storage.update_agent_run(
        run.id.clone(),
        AgentRunUpdate {
            partial_text_buffer: Some("still-streaming".to_owned()),
            ..AgentRunUpdate::default()
        },
    )?;
    assert_eq!(read_staged_chunks(&storage, &run.id)?.len(), 2);
    storage.update_agent_run(
        run.id.clone(),
        AgentRunUpdate {
            partial_text_buffer: Some(String::new()),
            ..AgentRunUpdate::default()
        },
    )?;
    assert_eq!(read_staged_chunks(&storage, &run.id)?.len(), 0);

    // R2-S7: terminal RunStatus transition clears staged agent_run_chunks.
    storage.append_agent_run_chunks(vec![StagedChunkWrite {
        run_id: run.id.clone(),
        kind: ChunkKind::Text,
        seq: 0,
        payload: "hop3".to_owned(),
    }])?;
    storage.update_agent_run(
        run.id.clone(),
        AgentRunUpdate {
            status: Some(RunStatus::Completed),
            step_index: Some(1),
            ..AgentRunUpdate::default()
        },
    )?;
    assert_eq!(read_staged_chunks(&storage, &run.id)?.len(), 0);

    // R2-S7: commit_assistant_turn_atomic manual-continue rejects empty parent_id.
    let err = storage.commit_assistant_turn_atomic(crate::AtomicAssistantCommit {
        run_id: run.id,
        thread_id: thread.id,
        parent_id: Some("   ".to_owned()),
        source_node_id: Some("source-node".to_owned()),
        content: "hi".to_owned(),
        provider_meta_json: None,
        created_at_ms: 1_700_000_000_000,
        finalization: crate::AtomicTurnFinalization::default(),
    });
    assert!(err.is_err());

    storage.shutdown()?;
    Ok(())
}

#[test]
fn wallet_meta_spend_filters_job_and_model() {
    use crate::wallet_repo::extract_committed_meta_spend;

    let meta = r#"{"request_id":"req-1","provider_id":"p1","model_id":"test-chat-model","cost_micros":500}"#;
    let empty_model_meta =
        r#"{"request_id":"req-1","provider_id":"p1","model_id":"","cost_micros":500}"#;

    assert!(extract_committed_meta_spend(meta, "p1", "test-chat-model", Some("req-1")).is_some());
    assert!(extract_committed_meta_spend(meta, "p1", "test-chat-model", Some("req-2")).is_none());
    assert!(extract_committed_meta_spend(meta, "p1", "test-chat-model", Some("   ")).is_some());
    assert!(
        extract_committed_meta_spend(meta, "p1", "test-reasoning-model", Some("req-1")).is_none()
    );
    assert!(extract_committed_meta_spend(meta, "p1", "", Some("req-1")).is_some());
    assert!(
        extract_committed_meta_spend(empty_model_meta, "p1", "test-chat-model", Some("req-1"))
            .is_some()
    );
}

fn corrupt_fts_shadow(storage: &StorageHandle, shadow_table: &str) -> TestResult {
    let sql = format!("DELETE FROM {shadow_table} WHERE id = 1");
    storage.write_tx(move |tx| {
        tx.execute(&sql, []).map_err(crate::map_sqlite_err)?;
        Ok(())
    })?;
    Ok(())
}

#[test]
fn search_nodes_word_trigram_and_corrupt_fallbacks() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("search_fallbacks.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let thread = storage.create_thread(None, "Search", ThreadMode::Act, None, None)?;
    storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "café au lait alphabet".to_owned(),
        None,
    )?;

    // Diacritic-stripped word match succeeds via unicode61 `nodes_fts` (trigram/LIKE cannot).
    assert_eq!(storage.search_nodes("cafe", Some(&thread.id), 10)?.len(), 1);
    // Mid-word substring misses `nodes_fts` and falls through to `nodes_fts_tri`.
    assert_eq!(storage.search_nodes("lpha", Some(&thread.id), 10)?.len(), 1);

    // Corrupt `nodes_fts_tri` shadow data -> trigram path falls back to scan and persists staleness.
    corrupt_fts_shadow(&storage, "nodes_fts_tri_data")?;
    assert_eq!(storage.search_nodes("lpha", Some(&thread.id), 10)?.len(), 1);
    assert!(storage.fts_stale.load(Ordering::Acquire));
    assert_eq!(
        storage.get_kv_meta("search.fts_stale")?.as_deref(),
        Some("1")
    );
    storage.shutdown()?;

    // Reopen rebuilds stale FTS indexes and clears `search.fts_stale`.
    let storage = StorageHandle::open(&db_path)?;
    assert!(!storage.fts_stale.load(Ordering::Acquire));
    assert_eq!(storage.get_kv_meta("search.fts_stale")?, None);

    // Corrupt `nodes_fts` shadow data -> word path falls back to scan and persists staleness.
    corrupt_fts_shadow(&storage, "nodes_fts_data")?;
    assert_eq!(
        storage
            .search_nodes("alphabet", Some(&thread.id), 10)?
            .len(),
        1
    );
    assert_eq!(
        storage.get_kv_meta("search.fts_stale")?.as_deref(),
        Some("1")
    );

    // ReadPool::rewarm restores idle readers after drain_idle.
    storage.read_pool.drain_idle();
    assert_eq!(storage.read_pool.counts().0, 0);
    storage.read_pool.rewarm();
    assert!(storage.read_pool.counts().0 > 0);

    storage.shutdown()?;
    Ok(())
}

#[test]
fn scoped_search_and_memory_fts_corrupt_and_filter_paths() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("scoped_fallbacks.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let t1 = storage.create_thread(None, "T1", ThreadMode::Act, None, None)?;
    let t2 = storage.create_thread(None, "T2", ThreadMode::Act, None, None)?;
    storage.append_node(
        t1.id.clone(),
        None,
        NodeRole::User,
        "alpha only here".to_owned(),
        None,
    )?;
    storage.append_node(
        t2.id.clone(),
        None,
        NodeRole::User,
        "beta other thread".to_owned(),
        None,
    )?;

    // Single-term miss returns empty; multi-term AND hit stays narrower than OR fallback.
    let scope_t1 = ScopedHistoryQuery {
        thread_id: &t1.id,
        allow_cross_thread: false,
        workspace_root: None,
    };
    assert_eq!(
        storage
            .search_nodes_scoped("zzzmissing", &scope_t1, 10)?
            .len(),
        0
    );
    assert_eq!(
        storage
            .search_nodes_scoped("alpha zzzmissing", &scope_t1, 10)?
            .len(),
        1
    );

    // Whitespace-only workspace_root is ignored when cross-thread search is enabled.
    let blank_ws_scope = ScopedHistoryQuery {
        thread_id: &t1.id,
        allow_cross_thread: true,
        workspace_root: Some("   "),
    };
    assert_eq!(
        storage
            .search_nodes_scoped("beta", &blank_ws_scope, 10)?
            .len(),
        1
    );

    corrupt_fts_shadow(&storage, "nodes_fts_data")?;
    assert_eq!(storage.search_nodes_scoped("beta", &scope_t1, 10)?.len(), 0);
    assert!(storage.fts_stale.load(Ordering::Acquire));
    assert_eq!(
        storage.get_kv_meta("search.fts_stale")?.as_deref(),
        Some("1")
    );
    assert_eq!(
        storage
            .search_nodes_scoped("beta", &blank_ws_scope, 10)?
            .len(),
        1
    );

    // Stale FTS flag also respects `allow_cross_thread`.
    storage.fts_stale.store(true, Ordering::Release);
    assert_eq!(storage.search_nodes_scoped("beta", &scope_t1, 10)?.len(), 0);
    assert_eq!(
        storage
            .search_nodes_scoped("beta", &blank_ws_scope, 10)?
            .len(),
        1
    );

    storage.shutdown()?;
    Ok(())
}

#[test]
fn memory_fts_pinned_mapping_and_corrupt_fallback() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("memory_fts_fallback.sqlite");
    let storage = StorageHandle::open(&db_path)?;

    storage.upsert_memory_entry(
        None,
        "global".to_owned(),
        String::new(),
        "k_pin".to_owned(),
        "quasar pinned".to_owned(),
        None,
        true,
    )?;
    storage.upsert_memory_entry(
        None,
        "global".to_owned(),
        String::new(),
        "k_unpin".to_owned(),
        "quasar regular".to_owned(),
        None,
        false,
    )?;
    let mem_hits = storage.search_memory_entries("quasar", Some("global"), None, 10)?;
    assert_eq!(mem_hits.len(), 2);
    assert!(mem_hits.iter().any(|m| m.key == "k_pin" && m.pinned));
    assert!(mem_hits.iter().any(|m| m.key == "k_unpin" && !m.pinned));

    corrupt_fts_shadow(&storage, "memory_entries_fts_data")?;
    assert_eq!(
        storage
            .search_memory_entries("quasar", Some("global"), None, 10)?
            .len(),
        2
    );
    assert!(storage.fts_stale.load(Ordering::Acquire));
    assert_eq!(
        storage.get_kv_meta("search.fts_stale")?.as_deref(),
        Some("1")
    );
    storage.shutdown()?;

    // Reopen rebuilds `memory_entries_fts` and clears `search.fts_stale`.
    let reopened = StorageHandle::open(&db_path)?;
    assert!(!reopened.fts_stale.load(Ordering::Acquire));
    assert_eq!(reopened.get_kv_meta("search.fts_stale")?, None);
    assert_eq!(
        reopened
            .search_memory_entries("quasar", Some("global"), None, 10)?
            .len(),
        2
    );
    reopened.shutdown()?;
    Ok(())
}

fn count_memory_fts_triggers(storage: &StorageHandle) -> Result<i64, Box<dyn std::error::Error>> {
    let conn = storage.open_reader()?;
    let count: i64 = conn.query_row(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'trigger' \
         AND name IN ('memory_entries_ai', 'memory_entries_ad', 'memory_entries_au')",
        [],
        |r| r.get(0),
    )?;
    Ok(count)
}

#[test]
fn memory_fts_corrupt_recovers_writes_thread_delete_and_rebuilds_on_reopen() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("memory_fts_write_recovery.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let thread = storage.create_thread(None, "MemThread", ThreadMode::Act, None, None)?;
    let removable = storage.upsert_memory_entry(
        None,
        "global".to_owned(),
        String::new(),
        "k_del".to_owned(),
        "ephemeral nebula".to_owned(),
        None,
        false,
    )?;
    storage.upsert_memory_entry(
        None,
        "thread".to_owned(),
        thread.id.clone(),
        "k_thread".to_owned(),
        "thread scoped nebula".to_owned(),
        Some(thread.id.clone()),
        false,
    )?;
    // 1. Corrupt `memory_entries_fts` during `upsert_memory_entry` drops triggers and retries.
    corrupt_fts_shadow(&storage, "memory_entries_fts_data")?;
    storage.upsert_memory_entry(
        None,
        "global".to_owned(),
        String::new(),
        "k_keep".to_owned(),
        "surviving pulsar".to_owned(),
        None,
        true,
    )?;
    assert_eq!(count_memory_fts_triggers(&storage)?, 0);
    assert_eq!(
        storage.get_kv_meta("search.fts_stale")?.as_deref(),
        Some("1")
    );
    storage.shutdown()?;

    // 2. Reopen restores triggers; corrupt again during `delete_memory_entry`.
    let storage = StorageHandle::open(&db_path)?;
    assert_eq!(count_memory_fts_triggers(&storage)?, 3);
    corrupt_fts_shadow(&storage, "memory_entries_fts_data")?;
    storage.delete_memory_entry(removable.id)?;
    assert_eq!(count_memory_fts_triggers(&storage)?, 0);
    assert_eq!(
        storage.get_kv_meta("search.fts_stale")?.as_deref(),
        Some("1")
    );
    storage.shutdown()?;

    // 3. Reopen restores triggers; corrupt again during `delete_thread`.
    let storage = StorageHandle::open(&db_path)?;
    assert_eq!(count_memory_fts_triggers(&storage)?, 3);
    corrupt_fts_shadow(&storage, "memory_entries_fts_data")?;
    storage.delete_thread(thread.id)?;
    assert_eq!(count_memory_fts_triggers(&storage)?, 0);
    assert_eq!(
        storage.get_kv_meta("search.fts_stale")?.as_deref(),
        Some("1")
    );
    storage.shutdown()?;

    // 4. Final reopen repairs `memory_entries_fts`, restores triggers, and serves FTS hits.
    let reopened = StorageHandle::open(&db_path)?;
    assert!(!reopened.fts_stale.load(Ordering::Acquire));
    assert_eq!(reopened.get_kv_meta("search.fts_stale")?, None);
    assert_eq!(count_memory_fts_triggers(&reopened)?, 3);
    let hits = reopened.search_memory_entries("pulsar", Some("global"), None, 10)?;
    assert_eq!(hits.len(), 1);
    assert_eq!(hits.first().map(|m| m.key.as_str()), Some("k_keep"));
    reopened.shutdown()?;
    Ok(())
}
