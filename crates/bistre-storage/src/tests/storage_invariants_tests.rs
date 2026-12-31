//! Unit tests for storage invariants across durability, read-pool lifecycle,
//! run chunk retention, FTS/trigram/scan fallbacks, wallet reconciliation, and v19 cascade rebuild.

use std::sync::atomic::Ordering;

use bistre_protocol::{DiagnosticKey, NodeRole, ThreadMode, UnattendedPolicy};
use rusqlite::Connection;
use tempfile::tempdir;

use crate::durability::{checkpoint_truncate_checked_with_pool, enable_fts5_secure_delete};
use crate::wal_maintenance::{ChunkKind, StagedChunkWrite};
use crate::wallet_repo::extract_committed_meta_spend;
use crate::{AgentRunUpdate, CreateAgentRunParams, ScopedHistoryQuery, StorageHandle};

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn fts5_secure_delete_clears_word_flag() -> TestResult {
    let conn = Connection::open_in_memory()?;
    conn.execute_batch(
        "CREATE VIRTUAL TABLE nodes_fts USING fts5(content);
         CREATE TABLE memory_entries_fts(x TEXT);",
    )?;
    let status = enable_fts5_secure_delete(&conn)?;
    assert!(
        status.nodes_word,
        "failure on memory_entries_fts must not mark nodes_fts secure-delete disabled"
    );
    assert!(
        !status.memory_entries,
        "failure on memory_entries_fts must mark memory_entries secure-delete disabled"
    );
    Ok(())
}

#[test]
fn checkpoint_truncate_drains_idle_readers() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("ckpt_drain.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let _thread = storage.create_thread(None, "WalThread", ThreadMode::Act, None, None)?;
    drop(storage.open_reader()?);
    assert!(storage.read_pool.counts().0 > 0);

    let blocker = Connection::open(&db_path)?;
    blocker.execute_batch("BEGIN DEFERRED; SELECT count(*) FROM threads;")?;
    let writer = Connection::open(&db_path)?;
    let res = checkpoint_truncate_checked_with_pool(&writer, 0, Some(&storage.read_pool));
    assert!(
        matches!(res, Err(ref err) if err.key == DiagnosticKey::StorageBusy),
        "expected StorageBusy while external reader holds snapshot, got {res:?}"
    );
    assert_eq!(
        storage.read_pool.counts().0,
        0,
        "busy checkpoint must drain idle pooled readers on first retry"
    );
    blocker.execute_batch("COMMIT;")?;
    Ok(())
}

#[test]
fn read_pool_quiesce_blocks_rewarm_drop() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("pool_cap.sqlite"))?;

    let guard = storage.read_pool.quiesce();
    storage.read_pool.drain_idle();
    assert_eq!(
        storage.read_pool.counts().0,
        0,
        "idle pool must stay empty while quiescing > 0"
    );
    drop(guard);

    let reader = storage.read_pool.checkout()?;
    storage.read_pool.drain_idle();
    let pool_clone = std::sync::Arc::clone(&storage);
    let (started_tx, started_rx) = std::sync::mpsc::channel();
    let handle = std::thread::spawn(move || {
        assert!(started_tx.send(()).is_ok());
        let q = pool_clone.read_pool.quiesce();
        let idle = pool_clone.read_pool.counts().0;
        drop(q);
        idle
    });
    started_rx.recv()?;
    std::thread::park_timeout(std::time::Duration::from_millis(20));
    drop(reader);
    let idle_while_quiescing = handle.join().map_err(|_| "quiesce thread panicked")?;
    assert_eq!(
        idle_while_quiescing, 0,
        "dropping a reader while quiescing must close it instead of returning to idle"
    );
    Ok(())
}

#[test]
fn deferred_snapshot_releases_txn_on_unwind() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("snapshot_unwind.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let _thread = storage.create_thread(None, "UnwindThread", ThreadMode::Act, None, None)?;

    let panicked = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let res = crate::node_lookup::with_deferred_snapshot(
            &storage,
            "unwind_test",
            |snap| -> bistre_protocol::BistreResult<()> {
                let rows: i64 = snap
                    .query_row("SELECT count(*) FROM threads", [], |r| r.get(0))
                    .map_err(crate::durability::map_sqlite_err)?;
                assert_eq!(rows, 1);
                assert!(!snap.is_autocommit());
                std::panic::resume_unwind(Box::new("simulated snapshot panic"));
            },
        );
        assert!(res.is_ok());
    }));
    assert!(panicked.is_err());

    let count = crate::node_lookup::with_deferred_snapshot(&storage, "post_unwind", |snap| {
        snap.query_row("SELECT count(*) FROM threads", [], |r| r.get::<_, i64>(0))
            .map_err(crate::durability::map_sqlite_err)
    })?;
    assert_eq!(count, 1);

    let writer = Connection::open(&db_path)?;
    checkpoint_truncate_checked_with_pool(&writer, 1, Some(&storage.read_pool))?;
    Ok(())
}

#[test]
fn pooled_reader_drop_rolls_back_open_txn() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("reader_drop_rollback.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let _thread = storage.create_thread(None, "RollbackThread", ThreadMode::Act, None, None)?;

    {
        let reader = storage.read_pool.checkout()?;
        reader.execute_batch("BEGIN DEFERRED; SELECT count(*) FROM threads;")?;
        assert!(!reader.is_autocommit());
    }

    let reused = storage.read_pool.checkout()?;
    assert!(
        reused.is_autocommit(),
        "returned pooled reader must be in autocommit mode"
    );
    drop(reused);

    let writer = Connection::open(&db_path)?;
    checkpoint_truncate_checked_with_pool(&writer, 1, Some(&storage.read_pool))?;
    Ok(())
}

#[test]
fn update_agent_run_preserves_clears_chunks() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("run_chunks.sqlite"))?;
    let thread = storage.create_thread(None, "ChunkThread", ThreadMode::Act, None, None)?;
    let run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id,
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
        seq: 1,
        payload: "hello".to_owned(),
    }])?;

    storage.update_agent_run(
        run.id.clone(),
        AgentRunUpdate {
            partial_text_buffer: Some("hello".to_owned()),
            ..Default::default()
        },
    )?;
    let reader = storage.open_reader()?;
    let count_after_partial: i64 = reader.query_row(
        "SELECT COUNT(*) FROM agent_run_chunks WHERE run_id = ?1",
        [&run.id],
        |r| r.get(0),
    )?;
    assert_eq!(count_after_partial, 1);

    storage.update_agent_run(
        run.id.clone(),
        AgentRunUpdate {
            partial_text_buffer: Some(String::new()),
            ..Default::default()
        },
    )?;
    let count_after_clear: i64 = reader.query_row(
        "SELECT COUNT(*) FROM agent_run_chunks WHERE run_id = ?1",
        [&run.id],
        |r| r.get(0),
    )?;
    assert_eq!(count_after_clear, 0);
    Ok(())
}

#[test]
fn search_nodes_exercises_fts_trigram_errors() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("search_paths.sqlite"))?;
    let thread = storage.create_thread(None, "SearchThread", ThreadMode::Act, None, None)?;
    storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "xy zw abcdef xqz".to_owned(),
        None,
    )?;

    // Multi-short-token word FTS match returns clean snippet with highlight ranges (no brackets).
    let word_hits = storage.search_nodes("xy zw", Some(&thread.id), 10)?;
    assert_eq!(word_hits.len(), 1);
    assert!(word_hits.first().is_some_and(|h| h.snippet.contains("xy")
        && !h.snippet.contains('[')
        && h.highlight_ranges.len() == 2));

    // 2-char substring (< 3): word FTS misses, falls back to LIKE scan (no brackets, with highlight range).
    let short_hits = storage.search_nodes("qz", Some(&thread.id), 10)?;
    assert_eq!(short_hits.len(), 1);
    assert!(short_hits.first().is_some_and(|h| h.snippet.contains("qz")
        && !h.snippet.contains('[')
        && h.highlight_ranges.len() == 1));

    // Substrings fall back to bounded LIKE scan (no FTS brackets).
    let sub_hits = storage.search_nodes("def", Some(&thread.id), 10)?;
    assert_eq!(sub_hits.len(), 1);
    let quad_hits = storage.search_nodes("cdef", Some(&thread.id), 10)?;
    assert_eq!(quad_hits.len(), 1);

    // Non-corrupt SQLite error on word FTS table must propagate instead of falling back to scan.
    storage.write(|conn| {
        conn.execute_batch("DROP TABLE nodes_fts;")
            .map_err(crate::map_sqlite_err)?;
        Ok(())
    })?;
    assert!(storage.search_nodes("xy", Some(&thread.id), 10).is_err());
    Ok(())
}

#[test]
fn scoped_search_enforces_thread_workspace_errors() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("scoped_paths.sqlite"))?;
    let t_a = storage.create_thread(None, "A", ThreadMode::Act, None, None)?;
    let t_b = storage.create_thread(None, "B", ThreadMode::Act, None, None)?;
    storage.append_node(
        t_a.id.clone(),
        None,
        NodeRole::User,
        "zephyr token".to_owned(),
        None,
    )?;
    storage.append_node(
        t_b.id.clone(),
        None,
        NodeRole::User,
        "zephyr token".to_owned(),
        None,
    )?;

    // Single-thread filter excludes other threads.
    let single_hits = storage.search_nodes_scoped(
        "zephyr",
        &ScopedHistoryQuery {
            thread_id: &t_a.id,
            workspace_id: None,
            allow_cross_thread: false,
        },
        10,
    )?;
    assert_eq!(single_hits.len(), 1);
    assert_eq!(
        single_hits.first().map(|h| h.thread_id.as_str()),
        Some(t_a.id.as_str())
    );

    // Stale-FTS scan respects allow_cross_thread == false.
    storage.shared.fts_stale.store(true, Ordering::Release);
    let stale_hits = storage.search_nodes_scoped(
        "zephyr",
        &ScopedHistoryQuery {
            thread_id: &t_a.id,
            workspace_id: None,
            allow_cross_thread: false,
        },
        10,
    )?;
    storage.shared.fts_stale.store(false, Ordering::Release);
    assert_eq!(stale_hits.len(), 1);
    assert_eq!(
        stale_hits.first().map(|h| h.thread_id.as_str()),
        Some(t_a.id.as_str())
    );

    // Non-corrupt error on nodes_fts propagates instead of scanning.
    storage.write(|conn| {
        conn.execute_batch("DROP TABLE nodes_fts;")
            .map_err(crate::map_sqlite_err)?;
        Ok(())
    })?;
    assert!(
        storage
            .search_nodes_scoped(
                "zephyr",
                &ScopedHistoryQuery {
                    thread_id: &t_a.id,
                    workspace_id: None,
                    allow_cross_thread: false,
                },
                10,
            )
            .is_err()
    );
    Ok(())
}

#[test]
fn scoped_search_corrupt_vtab_respects_scope() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("scoped_corrupt.sqlite"))?;
    let t_a = storage.create_thread(None, "A", ThreadMode::Act, None, None)?;
    let t_b = storage.create_thread(None, "B", ThreadMode::Act, None, None)?;
    storage.append_node(
        t_a.id.clone(),
        None,
        NodeRole::User,
        "quasar_beacon".to_owned(),
        None,
    )?;
    storage.append_node(
        t_b.id.clone(),
        None,
        NodeRole::User,
        "quasar_beacon".to_owned(),
        None,
    )?;

    // Pinned bit round-trips through search_memory_entries.
    storage.upsert_memory_entry(
        None,
        bistre_protocol::MemoryScopeKind::Global,
        String::new(),
        "pin_key".to_owned(),
        "quasar_memory_note".to_owned(),
        Some(t_a.id.clone()),
        true,
    )?;
    let mem_hits = storage.search_memory_entries(
        "quasar_memory_note",
        Some(bistre_protocol::MemoryScopeKind::Global),
        None,
        10,
    )?;
    assert_eq!(mem_hits.len(), 1);
    assert_eq!(mem_hits.first().map(|m| m.pinned), Some(true));

    // Non-corrupt error on memory_entries_fts propagates instead of scanning while FTS is healthy.
    storage.write(|conn| {
        conn.execute_batch("DROP TABLE memory_entries_fts;")
            .map_err(crate::map_sqlite_err)?;
        Ok(())
    })?;
    assert!(
        storage
            .search_memory_entries(
                "quasar_memory_note",
                Some(bistre_protocol::MemoryScopeKind::Global),
                None,
                10
            )
            .is_err()
    );

    // Corrupt nodes_fts_data to trigger SQLITE_CORRUPT_VTAB fallback while keeping thread scope.
    {
        let raw = Connection::open(&*storage.db_path).map_err(crate::map_sqlite_err)?;
        raw.busy_timeout(std::time::Duration::from_secs(5))
            .map_err(crate::map_sqlite_err)?;
        raw.execute("DELETE FROM nodes_fts_data WHERE id = 1", [])
            .map_err(crate::map_sqlite_err)?;
    }
    let corrupt_hits = storage.search_nodes_scoped(
        "quasar_beacon",
        &ScopedHistoryQuery {
            thread_id: &t_a.id,
            workspace_id: None,
            allow_cross_thread: false,
        },
        10,
    )?;
    assert_eq!(corrupt_hits.len(), 1);
    assert_eq!(
        corrupt_hits.first().map(|h| h.thread_id.as_str()),
        Some(t_a.id.as_str())
    );
    Ok(())
}

#[test]
fn extract_meta_spend_enforces_job_model() {
    let meta = r#"{"request_id":"req-1","provider_id":"openai","model_id":"test-chat-model","cost_micros":500}"#;
    assert!(
        extract_committed_meta_spend(meta, "openai", "test-chat-model", Some("req-1")).is_some()
    );
    assert!(
        extract_committed_meta_spend(meta, "openai", "test-chat-model", Some("req-2")).is_none()
    );
    assert!(extract_committed_meta_spend(meta, "openai", "test-chat-model", Some("   ")).is_some());
    assert!(extract_committed_meta_spend(meta, "openai", "test-other-model", None).is_none());
    assert!(extract_committed_meta_spend(meta, "openai", "", None).is_some());

    let empty_model =
        r#"{"request_id":"req-1","provider_id":"openai","model_id":"","cost_micros":500}"#;
    assert!(extract_committed_meta_spend(empty_model, "openai", "test-chat-model", None).is_some());
}

#[test]
fn non_draft_revision_skips_draft_writes() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("non_draft_rev.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    assert_eq!(storage.non_draft_revision(), 0);
    assert_eq!(storage.write_commit_count(), 0);

    let thread = storage.create_thread(None, "RevThread", ThreadMode::Act, None, None)?;
    assert_eq!(storage.non_draft_revision(), 1);
    assert_eq!(storage.write_commit_count(), 1);

    storage.save_draft(thread.id.clone(), "draft 1".to_owned())?;
    storage.save_draft(thread.id.clone(), "draft 2".to_owned())?;
    assert_eq!(storage.non_draft_revision(), 1);
    assert_eq!(storage.write_commit_count(), 3);

    storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "hello".to_owned(),
        None,
    )?;
    assert_eq!(storage.non_draft_revision(), 2);
    assert_eq!(storage.write_commit_count(), 4);

    let backup_path = dir.path().join("backup.sqlite3");
    storage.backup_database(&backup_path)?;
    let before_restore = storage.non_draft_revision();
    storage.restore_database(&backup_path)?;
    assert_eq!(storage.non_draft_revision(), before_restore + 1);
    Ok(())
}

#[test]
fn nodes_payload_json_not_null_enforced() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("payload_not_null.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let thread = storage.create_thread(None, "SchemaGuard", ThreadMode::Act, None, None)?;

    let conn = Connection::open(&db_path)?;
    let err = conn
        .execute(
            "INSERT INTO nodes (id, thread_id, parent_id, role, content, payload_json, created_at_ms)
             VALUES ('null-payload-node', ?1, NULL, 'user', 'hi', NULL, 1)",
            [&thread.id],
        )
        .err()
        .ok_or("expected NOT NULL constraint error for NULL payload_json")?;
    let rusqlite::Error::SqliteFailure(sqlite_err, Some(ref msg)) = err else {
        return Err(format!("expected SqliteFailure with message, got {err:?}").into());
    };
    assert_eq!(
        sqlite_err.extended_code,
        rusqlite::ffi::SQLITE_CONSTRAINT_NOTNULL
    );
    assert!(msg.contains("nodes.payload_json"), "unexpected msg: {msg}");
    Ok(())
}

fn count_prod_sloc(src: &str) -> usize {
    let mut in_block_comment = false;
    let mut count = 0;
    for line in src.lines() {
        let trimmed = line.trim();
        if in_block_comment {
            if let Some(idx) = trimmed.find("*/") {
                in_block_comment = false;
                let rest = trimmed.get(idx + 2..).unwrap_or("").trim();
                if !rest.is_empty() && !rest.starts_with("//") {
                    count += 1;
                }
            }
            continue;
        }
        if trimmed.is_empty() || trimmed.starts_with("//") {
            continue;
        }
        if trimmed.starts_with("/*") {
            if !trimmed.contains("*/") {
                in_block_comment = true;
            }
            continue;
        }
        count += 1;
    }
    count
}

fn collect_prod_rs_files(
    dir: &std::path::Path,
    src_root: &std::path::Path,
    out: &mut Vec<(String, std::path::PathBuf)>,
) -> std::io::Result<()> {
    for entry in std::fs::read_dir(dir)? {
        let entry = entry?;
        let path = entry.path();
        let file_type = entry.file_type()?;
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if file_type.is_dir() {
            if name != "tests" {
                collect_prod_rs_files(&path, src_root, out)?;
            }
            continue;
        }
        if path
            .extension()
            .is_none_or(|ext| !ext.eq_ignore_ascii_case("rs"))
            || name == "tests.rs"
            || name.ends_with("_tests.rs")
        {
            continue;
        }
        let rel = path
            .strip_prefix(src_root)
            .unwrap_or(&path)
            .to_string_lossy()
            .replace('\\', "/");
        out.push((rel, path));
    }
    Ok(())
}

#[test]
fn bistre_storage_prod_files_stay_within_sloc_budget() -> TestResult {
    const MAX_PROD_SLOC: usize = 450;
    const MIN_PROD_SLOC: usize = 30;

    let src_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
    let mut files = Vec::new();
    collect_prod_rs_files(&src_root, &src_root, &mut files)?;

    let mut checked = std::collections::BTreeSet::new();
    let mut violations = Vec::new();
    for (rel, path) in files {
        let src = bistre_protocol::read_bounded_to_string(&path, 16 * 1024 * 1024)?;
        let sloc = count_prod_sloc(&src);
        let is_mod = path
            .file_name()
            .and_then(|n| n.to_str())
            .is_some_and(|n| n == "mod.rs");
        if sloc > MAX_PROD_SLOC {
            violations.push(format!(
                "crates/bistre-storage/src/{rel}: {sloc} prod SLOC (budget <= {MAX_PROD_SLOC})"
            ));
        } else if !is_mod && sloc < MIN_PROD_SLOC {
            violations.push(format!(
                "crates/bistre-storage/src/{rel}: {sloc} prod SLOC (no <{MIN_PROD_SLOC}-SLOC splinters)"
            ));
        }
        checked.insert(rel);
    }

    assert!(
        violations.is_empty(),
        "bistre-storage SLOC budget violations:\n{}",
        violations.join("\n")
    );
    assert!(
        checked.len() >= 40,
        "expected at least 40 production files under crates/bistre-storage/src/, found {}",
        checked.len()
    );
    for required in [
        "lib.rs",
        "writer.rs",
        "query_util.rs",
        "hybrid_search.rs",
        "search/mod.rs",
        "search/tokenizer.rs",
        "search/sql_builder.rs",
        "search/maintenance.rs",
        "schema/mod.rs",
        "schema/ddl.rs",
        "thread_queries/mod.rs",
        "thread_queries/branch.rs",
        "durability/mod.rs",
        "durability/sentinel.rs",
        "durability/integrity.rs",
    ] {
        assert!(
            checked.contains(required),
            "expected {required} to be covered by SLOC guard"
        );
    }
    Ok(())
}

fn find_static_sql_select_format_violations(src: &str) -> Vec<(usize, String)> {
    let bytes = src.as_bytes();
    let mut violations = Vec::new();
    let mut i = 0;
    let mut line = 1_usize;
    while let Some(&cur) = bytes.get(i) {
        if bytes.get(i..i + 2) == Some(b"//") {
            while let Some(&b) = bytes.get(i) {
                i += 1;
                if b == b'\n' {
                    line += 1;
                    break;
                }
            }
            continue;
        }
        let prev_is_ident = i
            .checked_sub(1)
            .and_then(|p| bytes.get(p))
            .is_some_and(|&b| b.is_ascii_alphanumeric() || b == b'_');
        if prev_is_ident || bytes.get(i..i + 8) != Some(b"format!(") {
            if cur == b'\n' {
                line += 1;
            }
            i += 1;
            continue;
        }
        let call_line = line;
        let args_start = i + 8;
        let mut j = args_start;
        let mut depth = 1_usize;
        let mut in_str = false;
        while depth > 0
            && let Some(&b) = bytes.get(j)
        {
            if b == b'\n' {
                line += 1;
            }
            if in_str {
                if b == b'\\' {
                    if bytes.get(j + 1) == Some(&b'\n') {
                        line += 1;
                    }
                    j = (j + 2).min(bytes.len());
                    continue;
                }
                if b == b'"' {
                    in_str = false;
                }
            } else if b == b'"' {
                in_str = true;
            } else if b == b'(' {
                depth += 1;
            } else if b == b')' {
                depth -= 1;
            }
            j += 1;
        }
        if let Some(span) = src.get(args_start..j.saturating_sub(1)) {
            for tok in
                span.split(|c: char| !(c.is_ascii_uppercase() || c.is_ascii_digit() || c == '_'))
            {
                if (tok.ends_with("_SELECT") || tok.starts_with("SELECT_"))
                    && tok.len() > "SELECT_".len()
                {
                    violations.push((call_line, tok.to_owned()));
                }
            }
        }
        i = j;
    }
    violations
}

#[test]
fn no_runtime_format_on_static_sql_select_constants() -> TestResult {
    assert_eq!(
        find_static_sql_select_format_violations(
            "let sql = format!(\"{THREAD_SELECT} WHERE id = ?1\");\nlet s2 = format!(\n    \"{SELECT_DAG_NODE} WHERE id = ?1\"\n);\nlet ok = format!(\"emoji:{emoji}\");"
        ),
        vec![
            (1, "THREAD_SELECT".to_owned()),
            (2, "SELECT_DAG_NODE".to_owned()),
        ]
    );

    let src_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
    let mut files = Vec::new();
    collect_prod_rs_files(&src_root, &src_root, &mut files)?;

    let mut violations = Vec::new();
    for (rel, path) in &files {
        let src = bistre_protocol::read_bounded_to_string(path, 16 * 1024 * 1024)?;
        for (line, ident) in find_static_sql_select_format_violations(&src) {
            violations.push(format!(
                "crates/bistre-storage/src/{rel}:{line} uses format! with static SQL constant {ident}"
            ));
        }
    }

    assert!(
        files.len() >= 40,
        "expected at least 40 production files under crates/bistre-storage/src/, found {}",
        files.len()
    );
    assert!(
        violations.is_empty(),
        "runtime format! on static *_SELECT / SELECT_* SQL constants is forbidden:\n{}",
        violations.join("\n")
    );
    Ok(())
}

#[test]
fn upsert_background_task_rejects_regression_from_terminal_states() -> TestResult {
    use bistre_protocol::{BackgroundTaskRecord, BackgroundTaskStatus};

    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bg_monotonic.sqlite"))?;
    let thread = storage.create_thread(None, "BgMono", ThreadMode::Act, None, None)?;

    let terminal_cases = [
        ("task_completed", BackgroundTaskStatus::Completed, Some(0)),
        ("task_failed", BackgroundTaskStatus::Failed, Some(1)),
        ("task_killed", BackgroundTaskStatus::Killed, None),
        ("task_interrupted", BackgroundTaskStatus::Interrupted, None),
    ];

    for (task_id, terminal_status, exit_code) in terminal_cases {
        let running = BackgroundTaskRecord {
            id: task_id.to_owned(),
            thread_id: thread.id.clone(),
            run_id: Some("run_mono".to_owned()),
            label: "mono".to_owned(),
            command: "echo ok".to_owned(),
            status: BackgroundTaskStatus::Running,
            is_daemon: false,
            exit_code: None,
            output_tail: "initial".to_owned(),
            output_overflow_path: None,
            started_at_ms: 1_000,
            finished_at_ms: None,
        };
        assert!(storage.upsert_background_task(running.clone())?);

        let mut progress = running.clone();
        progress.output_tail = "progress".to_owned();
        assert!(storage.upsert_background_task(progress)?);

        let mut terminal = running.clone();
        terminal.status = terminal_status;
        terminal.exit_code = exit_code;
        terminal.output_tail = "final_output".to_owned();
        terminal.finished_at_ms = Some(2_000);
        assert!(storage.upsert_background_task(terminal)?);

        assert!(!storage.upsert_background_task(running)?);

        let stored = storage
            .get_background_task(task_id)?
            .ok_or("missing persisted background task")?;
        assert_eq!(stored.status, terminal_status);
        assert_eq!(stored.exit_code, exit_code);
        assert_eq!(stored.output_tail, "final_output");
        assert_eq!(stored.finished_at_ms, Some(2_000));
    }

    storage.shutdown()?;
    Ok(())
}
