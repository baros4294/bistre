//! Deterministic SQLite query-plan (`EXPLAIN QUERY PLAN`), VM counter (`StatementStatus`),
//! `load_boot_snapshot` contract, and `data_dir` relocation tests.

use std::path::PathBuf;

use bistre_protocol::{DATA_DIR_PATH_PREFIX, SpendPurpose};
use rusqlite::{StatementStatus, params};
use tempfile::tempdir;

use crate::search::{
    SEARCH_ALL_SQL, SEARCH_CJK_ALL_SQL, SEARCH_CJK_IN_THREAD_SQL, SEARCH_IN_THREAD_SQL,
};
use crate::*;

type TestResult = Result<(), Box<dyn std::error::Error>>;

pub(super) fn explain_plan(
    conn: &Connection,
    sql: &str,
    args: &[&dyn rusqlite::ToSql],
) -> BistreResult<Vec<String>> {
    let mut stmt = conn
        .prepare(&format!("EXPLAIN QUERY PLAN {sql}"))
        .map_err(map_sqlite_err)?;
    stmt.query_map(args, |row| row.get::<_, String>(3))
        .map_err(map_sqlite_err)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(map_sqlite_err)
}

pub(super) fn has_full_table_scan(plan: &[String], table: &str) -> bool {
    let exact = format!("SCAN {table}");
    let prefix = format!("SCAN {table} ");
    plan.iter().any(|line| {
        if line.contains("USING COVERING INDEX")
            || line.contains("USING INDEX")
            || line.contains("VIRTUAL TABLE INDEX")
        {
            return false;
        }
        line == &exact || line.starts_with(&prefix)
    })
}

fn seed_searchable_corpus(
    storage: &StorageHandle,
    threads: usize,
    nodes_per_thread: usize,
) -> TestResult {
    let mut conn = Connection::open(storage.db_path())?;
    conn.execute_batch("PRAGMA synchronous = OFF;")?;
    let tx = conn.transaction()?;
    {
        let mut ins_t = tx.prepare(
            "INSERT INTO threads (id, workspace_id, title, mode, topic, assistant_id, is_pinned, active_head_node_id, created_at_ms, updated_at_ms)
             VALUES (?1, ?2, ?3, 'act', 'general', ?4, 0, NULL, ?5, ?5)",
        )?;
        let mut ins_n = tx.prepare(
            "INSERT INTO nodes (id, thread_id, parent_id, role, content, provider_meta_json, payload_json, created_at_ms)
             VALUES (?1, ?2, ?3, ?4, ?5, NULL, '{\"kind\":\"message\",\"role\":\"user\",\"content\":\"\"}', ?6)",
        )?;
        for t in 0..threads {
            let tid = format!("t-plan-{t:03}");
            let base_ts = 1_700_000_000_000_i64 + i64::try_from(t).unwrap_or(0) * 10_000;
            ins_t.execute(params![
                &tid,
                DEFAULT_WORKSPACE_ID,
                format!("Thread {t}"),
                DEFAULT_ASSISTANT_ID,
                base_ts
            ])?;
            let mut parent: Option<String> = None;
            for n in 0..nodes_per_thread {
                let nid = format!("n-plan-{t:03}-{n:03}");
                let role = if n % 2 == 0 { "user" } else { "assistant" };
                let body = format!(
                    "Entry {n} in thread {t}: alpha_signal_{t} sepia folio 日本語テスト substring_needle_{t}"
                );
                ins_n.execute(params![
                    &nid,
                    &tid,
                    parent.as_deref(),
                    role,
                    &body,
                    base_ts + i64::try_from(n).unwrap_or(0)
                ])?;
                search::sync_node_cjk_insert(&tx, tx.last_insert_rowid(), &body, true)?;
                parent = Some(nid);
            }
        }
    }
    tx.commit()?;
    Ok(())
}

#[test]
fn hot_queries_use_indexes_bounded_vm() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("plans.sqlite"))?;
    seed_searchable_corpus(&storage, 12, 40)?;
    let conn = storage.open_reader()?;

    let threads_plan = explain_plan(&conn, thread_queries::LIST_THREADS_ALL_SQL, &[])?;
    assert!(
        !has_full_table_scan(&threads_plan, "threads"),
        "list_threads scanned threads: {threads_plan:?}"
    );
    let mut threads_stmt = conn.prepare(thread_queries::LIST_THREADS_ALL_SQL)?;
    let count = threads_stmt.query_map([], map_thread_row)?.count();
    assert_eq!(count, 12);
    assert_eq!(threads_stmt.get_status(StatementStatus::Sort), 0);

    let window_sql =
        "SELECT id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms
        FROM nodes WHERE thread_id = ?1 AND rowid < ?2 ORDER BY rowid DESC LIMIT ?3";
    let win_plan = explain_plan(&conn, window_sql, params!["t-plan-000", i64::MAX, 20_i64])?;
    assert!(
        !has_full_table_scan(&win_plan, "nodes"),
        "list_nodes_window scanned nodes: {win_plan:?}"
    );
    let mut win_stmt = conn.prepare(window_sql)?;
    let win_count = win_stmt
        .query_map(
            params!["t-plan-000", i64::MAX, 20_i64],
            thread_repo::map_node_row,
        )?
        .count();
    assert_eq!(win_count, 20);
    assert_eq!(win_stmt.get_status(StatementStatus::FullscanStep), 0);
    assert_eq!(win_stmt.get_status(StatementStatus::Sort), 0);
    assert!(
        win_stmt.get_status(StatementStatus::VmStep) < 2_000,
        "window vm_step={}",
        win_stmt.get_status(StatementStatus::VmStep)
    );
    Ok(())
}

#[test]
fn fts5_word_trigram_plans_push_limit() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("fts_plans.sqlite"))?;
    seed_searchable_corpus(&storage, 10, 30)?;
    let conn = storage.open_reader()?;

    for (label, sql, has_tid, q) in [
        ("word_all", SEARCH_ALL_SQL, false, "\"alpha_signal_0\"*"),
        (
            "word_thread",
            SEARCH_IN_THREAD_SQL,
            true,
            "\"alpha_signal_0\"*",
        ),
        ("cjk_all", SEARCH_CJK_ALL_SQL, false, "\"日本\""),
        ("cjk_thread", SEARCH_CJK_IN_THREAD_SQL, true, "\"日本\""),
    ] {
        let plan = if has_tid {
            explain_plan(&conn, sql, params![q, "t-plan-000", 10_i64])?
        } else {
            explain_plan(&conn, sql, params![q, 10_i64])?
        };
        assert!(
            plan.iter().any(|s| s.contains("VIRTUAL TABLE INDEX")),
            "{label} missed FTS virtual index: {plan:?}"
        );
        assert!(
            !has_full_table_scan(&plan, "nodes") && !has_full_table_scan(&plan, "n"),
            "{label} performed a full nodes scan: {plan:?}"
        );
    }

    let word_hits = storage.search_nodes("alpha_signal_0", None, 10)?;
    assert_eq!(word_hits.len(), 10);
    assert!(word_hits.first().is_some_and(|h| {
        h.snippet.contains("alpha_signal_0")
            && !h.snippet.contains('[')
            && !h.highlight_ranges.is_empty()
    }));
    let tri_hits = storage.search_nodes("日本語テスト", Some("t-plan-000"), 10)?;
    assert_eq!(tri_hits.len(), 10);
    Ok(())
}

#[test]
fn fork_delete_plans_avoid_child_scans() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("fork_del.sqlite"))?;
    seed_searchable_corpus(&storage, 4, 25)?;
    let conn = storage.open_reader()?;

    let branch_sql = "WITH RECURSIVE branch(id, depth) AS (
        SELECT id, 0 FROM nodes WHERE id = ?2 AND thread_id = ?1
        UNION ALL
        SELECT n.parent_id, b.depth + 1 FROM branch b JOIN nodes n ON n.id = b.id
        WHERE n.parent_id IS NOT NULL AND b.depth < ?3
    )
    SELECT n.id, n.thread_id, n.parent_id, n.role, n.content, n.provider_meta_json, n.created_at_ms
    FROM branch b CROSS JOIN nodes n ON n.id = b.id AND n.thread_id = ?1";
    let mut stmt = conn.prepare(branch_sql)?;
    let rows = stmt
        .query_map(
            params!["t-plan-000", "n-plan-000-024", MAX_BRANCH_DEPTH],
            thread_repo::map_node_row,
        )?
        .count();
    assert_eq!(rows, 25);
    assert_eq!(stmt.get_status(StatementStatus::Sort), 0);
    assert_eq!(stmt.get_status(StatementStatus::FullscanStep), 0);

    drop(stmt);
    drop(conn);

    // Explain write plans on a standard connection (`EXPLAIN QUERY PLAN` plans without mutating).
    let plan_conn = Connection::open(storage.db_path())?;
    for del_sql in [
        "DELETE FROM engine_events_log WHERE thread_id = ?1",
        "DELETE FROM agent_runs WHERE thread_id = ?1",
        "DELETE FROM kv_meta WHERE key = ?1",
    ] {
        let plan = explain_plan(&plan_conn, del_sql, params!["t-plan-000"])?;
        assert!(
            !plan.iter().any(|s| s.starts_with("SCAN ")),
            "{del_sql} scanned table: {plan:?}"
        );
    }
    drop(plan_conn);

    let dag_thread = storage.create_thread(None, "DagForkPlan", ThreadMode::Act, None, None)?;
    let mut parent = None;
    for i in 0..25_usize {
        let role = if i % 2 == 0 {
            NodeRole::User
        } else {
            NodeRole::Assistant
        };
        let node = storage.append_node(
            dag_thread.id.clone(),
            parent,
            role,
            format!("dag entry {i}"),
            None,
        )?;
        parent = Some(node.id);
    }
    let leaf_id = parent.ok_or("missing dag leaf")?;
    let forked = storage.fork_thread(&dag_thread.id, &leaf_id, &[])?;
    assert_eq!(storage.list_nodes(&forked.id)?.len(), 25);
    storage.delete_thread(forked.id.clone())?;
    assert!(storage.get_thread(&forked.id)?.is_none());
    Ok(())
}

#[test]
fn load_boot_snapshot_window_meta_spend() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("boot.sqlite"))?;
    let empty_snap = storage.load_boot_snapshot(10)?;
    assert_eq!(empty_snap.active_thread_id, None);
    assert_eq!(empty_snap.active_nodes.len(), 0);
    assert!(!empty_snap.active_has_earlier_nodes);

    let t = storage.create_thread(None, "Boot Folio", ThreadMode::Act, None, None)?;
    let mut parent = None;
    for i in 0..5 {
        let n = storage.append_node(t.id.clone(), parent, NodeRole::User, format!("m{i}"), None)?;
        parent = Some(n.id);
    }
    storage.set_kv_meta(
        "settings.ui_prefs".to_owned(),
        r#"{"chatDensity":"compact","sidebarTab":"pinned"}"#.to_owned(),
    )?;
    storage.set_kv_meta(
        "settings.default_models".to_owned(),
        r#"{"globalProviderId":"openai","globalModelId":"test-chat-model","translationTargetLanguage":"Japanese"}"#.to_owned(),
    )?;
    storage.set_kv_meta(format!("thread_context_start:{}", t.id), "pin-1".to_owned())?;
    storage.save_draft(t.id.clone(), "unsent note".to_owned())?;
    storage.enqueue_steering_message(
        t.id.clone(),
        None,
        "steer now",
        "[]".to_owned(),
        bistre_protocol::SteeringLane::Steer,
    )?;
    storage.save_workspace_checkpoint(
        t.id.clone(),
        None,
        None,
        "notes.md".to_owned(),
        "b1".to_owned(),
        "a1".to_owned(),
        vec![1, 2, 3],
    )?;
    storage.record_wallet_entry_with_usage(
        Some(t.id.clone()),
        "openai".to_owned(),
        "test-chat-model".to_owned(),
        MoneyMicros::from_micros(42_000),
        10,
        20,
        bistre_protocol::WalletLedgerStatus::Settled,
        SpendPurpose::Chat,
    )?;

    let full = storage.load_boot_snapshot(10)?;
    assert_eq!(full.active_thread_id.as_deref(), Some(t.id.as_str()));
    assert_eq!(full.active_nodes.len(), 0);
    let full_proj = full
        .active_render_projection
        .as_ref()
        .ok_or("missing full active_render_projection")?;
    assert_eq!(full_proj.rows.len(), 5);
    assert!(!full.active_has_earlier_nodes);
    assert_eq!(full.active_thread_spend_micros, None);
    assert_eq!(full.ui_prefs.chat_density, "compact");
    assert_eq!(full.ui_prefs.sidebar_tab.as_deref(), Some("pinned"));
    assert!(!full.ui_prefs.extra.contains_key("sidebarTab"));
    assert_eq!(full.default_models.global_provider_id, "openai");
    assert_eq!(full.default_models.global_model_id, "test-chat-model");
    assert_eq!(full.default_models.translation_target_language, "Japanese");
    assert_eq!(full.active_draft.as_deref(), Some("unsent note"));
    assert_eq!(full.active_pending_steering.len(), 0);
    assert_eq!(full.active_checkpoints.len(), 0);
    assert_eq!(full.active_pinned_nodes.len(), 0);
    assert_eq!(full.active_todos.len(), 0);
    assert_eq!(full.active_background_tasks.len(), 0);
    assert_eq!(full.active_context_start_pin.as_deref(), Some("pin-1"));

    let (audited, queries) = query_util::capture_sql_queries(|| storage.load_boot_snapshot(24));
    let audited = audited?;
    assert_eq!(
        queries.len(),
        1,
        "common-case boot_snapshot must execute a single batched SQL query, got {}: {:?}",
        queries.len(),
        queries
    );
    let audited_proj = audited
        .active_render_projection
        .as_ref()
        .ok_or("missing audited active_render_projection")?;
    assert!(
        audited_proj
            .rows
            .iter()
            .filter(|r| !r.body.is_empty())
            .all(|r| r.display_frame_bin.is_some()),
        "boot_snapshot must pre-project DisplayFrame bytes for non-empty markdown rows"
    );
    for sql in &queries {
        let lower = sql.to_ascii_lowercase();
        assert!(
            !lower.contains("count("),
            "boot_snapshot ran COUNT(*) scan: {sql}"
        );
        assert!(
            !lower.contains("checkpoints"),
            "boot_snapshot queried checkpoints: {sql}"
        );
        assert!(
            !lower.contains("steering"),
            "boot_snapshot queried steering: {sql}"
        );
        assert!(
            !lower.contains("todos"),
            "boot_snapshot queried todos: {sql}"
        );
        assert!(
            !lower.contains("background_tasks"),
            "boot_snapshot queried background_tasks: {sql}"
        );
    }

    let paged = storage.load_boot_snapshot(3)?;
    let expected = storage.list_nodes_window(&t.id, None, 3)?;
    assert!(paged.active_has_earlier_nodes);
    assert_eq!(paged.active_nodes.len(), 0);
    assert_eq!(paged.active_thread_spend_micros, Some(42_000));
    let boot_proj = paged
        .active_render_projection
        .as_ref()
        .ok_or("missing active_render_projection")?;
    assert_eq!(boot_proj.thread_id, t.id);
    assert_eq!(boot_proj.rows.len(), expected.len());
    assert!(boot_proj.has_earlier);
    assert!(paged.active_history_rev > 0);
    Ok(())
}

#[test]
fn load_boot_snapshot_caps_preprojection_8_rows_older_rows() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("boot_cap.sqlite"))?;
    let t = storage.create_thread(None, "Long Boot Thread", ThreadMode::Act, None, None)?;
    let mut parent = None;
    for i in 0..12 {
        let role = if i % 2 == 0 {
            NodeRole::User
        } else {
            NodeRole::Assistant
        };
        let n = storage.append_node(
            t.id.clone(),
            parent,
            role,
            format!("**Message {i}** with `markdown`"),
            None,
        )?;
        parent = Some(n.id);
    }

    let snap = storage.load_boot_snapshot(24)?;
    let proj = snap
        .active_render_projection
        .as_ref()
        .ok_or("missing active_render_projection")?;
    assert_eq!(proj.rows.len(), 12);

    // Older 4 rows remain unprojected during synchronous boot snapshot load.
    for row in proj.rows.iter().take(4) {
        assert!(
            row.display_frame_bin.is_none(),
            "older row {} must remain lazily unprojected on boot",
            row.key
        );
        let lazy_frame = bistre_protocol::project_markdown_display_frame(&row.body, false);
        assert!(
            !lazy_frame.blocks.is_empty(),
            "lazy projection of older row {} must produce display blocks",
            row.key
        );
    }

    // Newest 8 rows (visible viewport tail) are synchronously pre-projected.
    for row in proj.rows.iter().skip(4) {
        let bin = row
            .display_frame_bin
            .as_deref()
            .ok_or("newest 8 rows must carry pre-projected display_frame_bin")?;
        let decoded = bistre_protocol::decode_display_frame(bin)?;
        assert_ne!(decoded.blocks.len(), 0);
    }
    Ok(())
}

#[test]
fn load_boot_snapshot_decodes_goal_fails_closed_on_malformed_json() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("boot_goal.sqlite"))?;
    let t = storage.create_thread(None, "Goal Boot", ThreadMode::Act, None, None)?;
    let goal = bistre_protocol::ThreadGoal {
        objective: "Ship typed boot goal".to_owned(),
        completed: false,
        summary: "working".to_owned(),
        verification: "just check-all".to_owned(),
        status: bistre_protocol::GoalStatus::Active,
        check_count: 1,
        max_checks: 4,
        updated_at_ms: 1_700_000_000_000,
    };
    storage.set_kv_meta(
        format!("thread_goal:{}", t.id),
        serde_json::to_string(&goal)?,
    )?;

    let snap = storage.load_boot_snapshot(10)?;
    assert_eq!(snap.active_goal, Some(goal));

    storage.set_kv_meta(
        format!("thread_goal:{}", t.id),
        "{not valid json".to_owned(),
    )?;
    let Err(err) = storage.load_boot_snapshot(10) else {
        return Err("malformed thread_goal json must fail closed".into());
    };
    assert_eq!(err.key, DiagnosticKey::InvalidInput);
    assert_eq!(err.detail_code.as_deref(), Some("goal_decode"));
    Ok(())
}

#[test]
fn boot_card_flags_derive_solely_from_chat_density() {
    let compact = bistre_protocol::UiPrefsRecord::from_json(Some(r#"{"chatDensity":"compact"}"#));
    assert_eq!(
        boot_snapshot::boot_card_flags_from_ui_prefs(&compact),
        (false, false)
    );

    let balanced_legacy = bistre_protocol::UiPrefsRecord::from_json(Some(
        r#"{"chatDensity":"balanced","showThinkingCards":false,"showToolCards":false,"showUserName":false}"#,
    ));
    assert_eq!(
        boot_snapshot::boot_card_flags_from_ui_prefs(&balanced_legacy),
        (true, true)
    );

    let detailed = bistre_protocol::UiPrefsRecord::from_json(Some(r#"{"chatDensity":"detailed"}"#));
    assert_eq!(
        boot_snapshot::boot_card_flags_from_ui_prefs(&detailed),
        (true, true)
    );

    let default_prefs = bistre_protocol::UiPrefsRecord::from_json(None);
    assert_eq!(
        boot_snapshot::boot_card_flags_from_ui_prefs(&default_prefs),
        (true, true)
    );
}

#[test]
fn load_boot_snapshot_batches_kv_meta_ignores_legacy_key_reads() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("boot_kv_batch.sqlite"))?;
    let t = storage.create_thread(None, "KV Batch", ThreadMode::Act, None, None)?;
    let n = storage.append_node(t.id.clone(), None, NodeRole::User, "hi".to_owned(), None)?;
    let cursor = storage.append_engine_event_log(
        Some(t.id.clone()),
        &bistre_protocol::EngineEvent::NodeCommitted { node: n },
    )?;

    // Legacy `ui.display_prefs` must be ignored when `settings.ui_prefs` is absent.
    storage.set_kv_meta(
        "ui.display_prefs".to_owned(),
        r#"{"chatDensity":"compact"}"#.to_owned(),
    )?;
    let legacy_only = storage.load_boot_snapshot(10)?;
    assert_eq!(legacy_only.ui_prefs.chat_density, "balanced");
    assert_eq!(legacy_only.health.thread_count, 1);
    assert_eq!(legacy_only.health.node_count, 0);
    assert_eq!(storage.health()?.node_count, 1);
    assert_eq!(legacy_only.event_cursor, i64::try_from(cursor)?);

    // Batched read loads settings.ui_prefs, settings.default_models, and app_settings_v1 together.
    let custom_settings = AppSettings {
        font_size_px: 20,
        ..Default::default()
    };
    storage.save_settings(custom_settings)?;
    storage.set_kv_meta(
        "settings.ui_prefs".to_owned(),
        r#"{"chatDensity":"compact"}"#.to_owned(),
    )?;
    storage.set_kv_meta(
        "settings.default_models".to_owned(),
        r#"{"globalProviderId":"openrouter","globalModelId":"test-chat-model"}"#.to_owned(),
    )?;
    let loaded = storage.load_boot_snapshot(10)?;
    assert_eq!(loaded.ui_prefs.chat_density, "compact");
    assert_eq!(loaded.default_models.global_provider_id, "openrouter");
    assert_eq!(loaded.settings.font_size_px, 20);

    // Corrupt app_settings_v1 must still fail closed.
    storage.set_kv_meta(KV_APP_SETTINGS_KEY.to_owned(), "{corrupt".to_owned())?;
    let Err(err) = storage.load_boot_snapshot(10) else {
        return Err("corrupt app_settings_v1 must fail closed".into());
    };
    assert_eq!(err.key, DiagnosticKey::InvalidInput);
    assert_eq!(err.detail_code.as_deref(), Some("settings_json_corrupt"));
    Ok(())
}

#[test]
fn load_thread_snapshot_single_tx_reads_metadata_optional_panels() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("thread_snap.sqlite"))?;
    let t = storage.create_thread(None, "Thread Snap", ThreadMode::Act, None, None)?;
    let n1 = storage.append_node(t.id.clone(), None, NodeRole::User, "hello".to_owned(), None)?;
    let n2 = storage.append_node(
        t.id.clone(),
        Some(n1.id.clone()),
        NodeRole::Assistant,
        "world".to_owned(),
        None,
    )?;
    storage.set_kv_meta(format!("thread_context_start:{}", t.id), n1.id.clone())?;
    storage.set_kv_meta(
        format!("thread_pinned_nodes:{}", t.id),
        serde_json::to_string(std::slice::from_ref(&n2.id))?,
    )?;
    storage.set_kv_meta(
        format!("thread_reply_prefill:{}", t.id),
        "Draft:".to_owned(),
    )?;
    storage.set_kv_meta(format!("thread_spend_limit:{}", t.id), "95000".to_owned())?;
    storage.set_kv_meta(format!("thread_persistent:{}", t.id), "1".to_owned())?;
    storage.save_draft(t.id.clone(), "wip draft".to_owned())?;
    storage.enqueue_steering_message(
        t.id.clone(),
        None,
        "queued steer",
        "[]".to_owned(),
        bistre_protocol::SteeringLane::Steer,
    )?;

    let base_req = bistre_protocol::ThreadSnapshotRequest {
        thread_id: t.id.clone(),
        node_window_limit: 10,
        ..Default::default()
    };
    let snap = storage.load_thread_snapshot(&base_req)?;
    assert_eq!(snap.nodes.len(), 2);
    assert!(!snap.has_earlier_nodes);
    assert!(snap.history_rev > 0);
    assert_eq!(snap.context_start_pin.as_deref(), Some(n1.id.as_str()));
    assert_eq!(snap.pinned_node_ids, vec![n2.id.clone()]);
    assert_eq!(snap.pinned_nodes.len(), 1);
    assert_eq!(snap.reply_prefill.as_deref(), Some("Draft:"));
    assert_eq!(snap.spend_limit_micros, Some(95_000));
    assert_eq!(snap.persistent_override, Some(true));
    assert_eq!(snap.draft.as_deref(), Some("wip draft"));
    assert_eq!(snap.pending_steering.len(), 1);
    assert!(snap.thread_summary.is_none());
    assert!(snap.tree_outline.is_none());

    let full_req = bistre_protocol::ThreadSnapshotRequest {
        include_thread_summary: true,
        include_tree_outline: true,
        ..base_req
    };
    let full = storage.load_thread_snapshot(&full_req)?;
    assert_eq!(full.thread_summary.as_ref().map(|s| s.total_nodes), Some(2));
    assert_eq!(full.tree_outline.as_ref().map(Vec::len), Some(2));
    Ok(())
}

#[test]
fn load_thread_snapshot_batched_single_query_and_plan() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("thread_snap_plan.sqlite"))?;
    let t = storage.create_thread(None, "Batched Thread", ThreadMode::Act, None, None)?;
    let mut parent = None;
    for i in 0..16_usize {
        let role = if i % 2 == 0 {
            NodeRole::User
        } else {
            NodeRole::Assistant
        };
        let meta = (i == 4).then(|| {
            r#"{"attachments":[{"id":"a1","blake3_hex":"aaaa1111","blob_rel_path":"attachments/aaaa1111.txt"}]}"#.to_owned()
        });
        let n = storage.append_node(t.id.clone(), parent, role, format!("Turn {i}"), meta)?;
        parent = Some(n.id);
    }
    storage.save_draft(t.id.clone(), "draft body".to_owned())?;
    storage.set_kv_meta(
        format!("thread_reply_prefill:{}", t.id),
        "Reply:".to_owned(),
    )?;
    storage.set_kv_meta(format!("thread_spend_limit:{}", t.id), "50000".to_owned())?;
    storage.set_kv_meta(format!("thread_persistent:{}", t.id), "true".to_owned())?;
    storage.enqueue_steering_message(
        t.id.clone(),
        None,
        "steer 1",
        "[]".to_owned(),
        bistre_protocol::SteeringLane::Steer,
    )?;
    storage.save_workspace_checkpoint(
        t.id.clone(),
        None,
        None,
        "src/lib.rs".to_owned(),
        "before".to_owned(),
        "after".to_owned(),
        vec![1, 2, 3, 4],
    )?;
    storage.create_todo(CreateTodoInput {
        thread_id: t.id.clone(),
        title: "Verify batch".to_owned(),
        details: String::new(),
        status: TodoStatus::Pending,
        priority: 1,
        position: Some(0),
        created_at_node_id: None,
        completed_at_node_id: None,
        proof_links: Vec::new(),
    })?;
    storage.upsert_background_task(bistre_protocol::BackgroundTaskRecord {
        id: "bg-1".to_owned(),
        thread_id: t.id.clone(),
        run_id: None,
        label: "build".to_owned(),
        command: "cargo check".to_owned(),
        status: bistre_protocol::BackgroundTaskStatus::Completed,
        is_daemon: false,
        exit_code: Some(0),
        output_tail: "ok".to_owned(),
        output_overflow_path: None,
        started_at_ms: 1_700_000_000_000,
        finished_at_ms: Some(1_700_000_001_000),
    })?;

    let req = bistre_protocol::ThreadSnapshotRequest {
        thread_id: t.id.clone(),
        node_window_limit: 24,
        ..Default::default()
    };
    let (snap, queries) = query_util::capture_sql_queries(|| storage.load_thread_snapshot(&req));
    let snap = snap?;
    assert_eq!(
        queries.len(),
        1,
        "common-case load_thread_snapshot must execute 1 batched SQL query, got {}: {:?}",
        queries.len(),
        queries
    );
    assert_eq!(snap.nodes.len(), 16);
    assert!(!snap.has_earlier_nodes);
    assert!(snap.history_rev >= 16);
    assert_eq!(snap.draft.as_deref(), Some("draft body"));
    assert_eq!(snap.reply_prefill.as_deref(), Some("Reply:"));
    assert_eq!(snap.spend_limit_micros, Some(50_000));
    assert_eq!(snap.persistent_override, Some(true));
    assert_eq!(snap.pending_steering.len(), 1);
    assert_eq!(snap.checkpoints.len(), 1);
    assert_eq!(snap.todos.len(), 1);
    assert_eq!(snap.chat_file_nodes.len(), 1);
    assert_eq!(snap.background_tasks.len(), 1);

    let conn = storage.open_reader()?;
    let args = params![&t.id, 25_i64, 50_i64, 500_i64, 50_i64];
    let plan = explain_plan(
        &conn,
        thread_snapshot_query::BATCHED_THREAD_SNAPSHOT_SQL,
        args,
    )?;
    for table in [
        "nodes",
        "threads",
        "kv_meta",
        "drafts",
        "steering_queue",
        "workspace_checkpoints",
        "todo_items",
        "background_tasks",
    ] {
        assert!(
            !has_full_table_scan(&plan, table),
            "batched thread snapshot scanned {table}: {plan:?}"
        );
    }
    let mut stmt = conn.prepare_cached(thread_snapshot_query::BATCHED_THREAD_SNAPSHOT_SQL)?;
    assert!(stmt.query_map(args, |r| r.get::<_, i64>(0))?.count() >= 20);
    assert_eq!(stmt.get_status(StatementStatus::Sort), 0);
    assert_eq!(stmt.get_status(StatementStatus::FullscanStep), 0);
    assert_eq!(stmt.get_status(StatementStatus::RePrepare), 0);
    drop(stmt);
    let mut cached_stmt =
        conn.prepare_cached(thread_snapshot_query::BATCHED_THREAD_SNAPSHOT_SQL)?;
    assert!(cached_stmt.query_map(args, |r| r.get::<_, i64>(0))?.count() >= 20);
    assert_eq!(cached_stmt.get_status(StatementStatus::RePrepare), 0);
    Ok(())
}

#[test]
fn data_dir_relocation_preserves_kv_paths() -> TestResult {
    let dir_a = tempdir()?;
    let dir_b = tempdir()?;
    let external_dir = tempdir()?;
    let db_a = dir_a.path().join("bistre.sqlite");
    let internal_ws_a = dir_a.path().join("workspaces").join("folio");
    let external_ws = external_dir.path().join("bistre_external_repo_marker");

    {
        let storage = StorageHandle::open(&db_a)?;
        storage.set_kv_meta(
            "agent.workspace_root".to_owned(),
            internal_ws_a.to_string_lossy().into_owned(),
        )?;
        let folders_json = serde_json::to_string(&[
            internal_ws_a.to_string_lossy().into_owned(),
            external_ws.to_string_lossy().into_owned(),
        ])?;
        storage.set_kv_meta("agent.workspace_folders".to_owned(), folders_json)?;
        storage.shutdown()?;
    }

    // Inspect raw SQLite rows to verify `${DATA_DIR}/...` persistence on disk.
    {
        let raw_conn = Connection::open(&db_a)?;
        let raw_root: String = raw_conn.query_row(
            "SELECT value FROM kv_meta WHERE key = 'agent.workspace_root'",
            [],
            |r| r.get(0),
        )?;
        assert!(raw_root.starts_with(DATA_DIR_PATH_PREFIX), "{raw_root}");
    }

    // Relocate the database into `dir_b` and verify every internal path resolves onto `dir_b`.
    let db_b = dir_b.path().join("bistre.sqlite");
    std::fs::copy(&db_a, &db_b)?;
    let relocated = StorageHandle::open(&db_b)?;
    let expected_ws_b = dir_b.path().join("workspaces").join("folio");
    let root_b = relocated
        .get_kv_meta("agent.workspace_root")?
        .ok_or("missing root")?;
    assert_eq!(PathBuf::from(&root_b), expected_ws_b);
    let folders_b: Vec<String> = serde_json::from_str(
        &relocated
            .get_kv_meta("agent.workspace_folders")?
            .ok_or("missing folders")?,
    )?;
    assert_eq!(folders_b.first().map(PathBuf::from), Some(expected_ws_b));
    assert_eq!(folders_b.get(1).map(PathBuf::from), Some(external_ws));
    Ok(())
}

#[test]
fn get_node_roles_use_id_index() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("node_lookup.sqlite"))?;
    seed_searchable_corpus(&storage, 6, 40)?;
    let conn = storage.open_reader()?;

    let get_node_sql =
        "SELECT id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms
         FROM nodes WHERE id = ?1 AND thread_id = ?2";
    let node_plan = explain_plan(&conn, get_node_sql, params!["n-plan-000-015", "t-plan-000"])?;
    assert!(
        node_plan
            .iter()
            .any(|line| line.contains("sqlite_autoindex_nodes_1")),
        "get_node missed unique id index: {node_plan:?}"
    );
    assert!(!has_full_table_scan(&node_plan, "nodes"));
    let mut node_stmt = conn.prepare(get_node_sql)?;
    assert_eq!(
        node_stmt
            .query_map(
                params!["n-plan-000-015", "t-plan-000"],
                thread_repo::map_node_row
            )?
            .count(),
        1
    );
    assert_eq!(node_stmt.get_status(StatementStatus::FullscanStep), 0);

    for batch_len in [1_usize, MAX_NODE_ROLE_LOOKUP_IDS] {
        let roles_sql = node_lookup::node_roles_lookup_sql(batch_len);
        let owned_ids: Vec<String> = (0..batch_len)
            .map(|i| format!("n-plan-000-{:03}", i % 40))
            .collect();
        let mut args: Vec<&dyn rusqlite::ToSql> = Vec::with_capacity(batch_len + 1);
        let tid = "t-plan-000";
        args.push(&tid);
        for id in &owned_ids {
            args.push(id);
        }
        let plan = explain_plan(&conn, &roles_sql, &args)?;
        assert!(
            plan.iter()
                .any(|line| line.contains("sqlite_autoindex_nodes_1")),
            "get_node_roles({batch_len}) missed unique id index: {plan:?}"
        );
        assert!(!has_full_table_scan(&plan, "nodes"));
    }

    assert!(storage.get_node("t-plan-000", "n-plan-000-015")?.is_some());
    assert!(storage.get_node("t-plan-001", "n-plan-000-015")?.is_none());
    assert!(storage.get_node("t-plan-000", "missing-id")?.is_none());
    Ok(())
}

#[test]
fn get_node_roles_dedups_filters_thread() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("node_roles.sqlite"))?;
    seed_searchable_corpus(&storage, 2, 4)?;

    let roles = storage.get_node_roles(
        "t-plan-000",
        &[
            "n-plan-000-000",
            "n-plan-000-000",
            "n-plan-000-001",
            "n-plan-001-000",
            "missing-id",
            " ",
        ],
    )?;
    assert_eq!(roles.len(), 2);
    assert_eq!(roles.get("n-plan-000-000"), Some(&NodeRole::User));
    assert_eq!(roles.get("n-plan-000-001"), Some(&NodeRole::Assistant));
    assert!(storage.get_node_roles("t-plan-000", &[])?.is_empty());

    let exact_max = vec!["n-plan-000-000"; MAX_NODE_ROLE_LOOKUP_IDS];
    let exact_roles = storage.get_node_roles("t-plan-000", &exact_max)?;
    assert_eq!(exact_roles.len(), 1);
    assert_eq!(exact_roles.get("n-plan-000-000"), Some(&NodeRole::User));

    let too_many = vec!["n-plan-000-000"; MAX_NODE_ROLE_LOOKUP_IDS + 1];
    let err = storage
        .get_node_roles("t-plan-000", &too_many)
        .err()
        .ok_or("expected node_ids_limit error")?;
    assert_eq!(err.key, DiagnosticKey::InvalidInput);
    assert_eq!(err.detail_code.as_deref(), Some("node_ids_limit"));

    assert_eq!(
        node_lookup::dedup_node_ids(&[" n-1 ", "n-1", "", "   ", "n-2", "n-2 "]),
        vec!["n-1", "n-2"]
    );
    Ok(())
}

#[test]
fn attachment_meta_projections_skip_others() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("proj.sqlite"))?;
    let t1 = storage.create_thread(None, "T1", ThreadMode::Act, None, None)?;
    let t2 = storage.create_thread(None, "T2", ThreadMode::Act, None, None)?;

    let u1 = storage.append_node(
        t1.id.clone(),
        None,
        NodeRole::User,
        "plain body".to_owned(),
        Some(r#"{"usage":{"input_tokens":10}}"#.to_owned()),
    )?;
    let att_meta_1 = r#"{"attachments":[{"id":"a1","blake3_hex":"aaaa1111","blob_rel_path":"attachments/aaaa1111.txt"}]}"#;
    storage.append_node(
        t1.id.clone(),
        Some(u1.id),
        NodeRole::User,
        "with file".to_owned(),
        Some(att_meta_1.to_owned()),
    )?;
    let att_meta_2 = r#"{"attachments":[{"id":"a2","blake3_hex":"bbbb2222","blob_rel_path":"attachments/bbbb2222.txt"}]}"#;
    storage.append_node(
        t2.id.clone(),
        None,
        NodeRole::User,
        "other thread".to_owned(),
        Some(att_meta_2.to_owned()),
    )?;
    super::seed_attachment_row(
        &storage,
        &t1.id,
        None,
        "sha-t1",
        "attachments/aaaa1111.pdf",
        &"X".repeat(64 * 1024),
    )?;
    storage.enqueue_steering_message(
        t2.id.clone(),
        None,
        "steer",
        r#"[{"blob_rel_path":"attachments/steer.txt"}]"#.to_owned(),
        bistre_protocol::SteeringLane::Steer,
    )?;

    let refs = storage.list_attachment_refs(&t1.id)?;
    assert_eq!(
        refs,
        vec![AttachmentRef {
            sha256: "sha-t1".to_owned(),
            storage_rel_path: "attachments/aaaa1111.pdf".to_owned(),
        }]
    );
    let t1_meta = storage.list_thread_attachment_meta_jsons(&t1.id)?;
    assert_eq!(t1_meta, vec![att_meta_1.to_owned()]);

    let live_att = storage.collect_live_attachment_refs()?;
    assert!(
        live_att
            .attachment_rel_paths
            .contains("attachments/aaaa1111.pdf")
    );
    assert_eq!(live_att.node_meta_jsons.len(), 2);
    assert!(
        live_att
            .node_meta_jsons
            .iter()
            .all(|m| m.contains("\"attachments\""))
    );

    let full_snap = storage.collect_live_storage_refs()?;
    assert_eq!(full_snap.node_meta_jsons.len(), 2);
    assert_eq!(full_snap.steering_attachments_jsons.len(), 1);
    Ok(())
}

#[test]
fn attachment_queries_use_partial_index() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("att_plan.sqlite"))?;
    let t1 = storage.create_thread(None, "T1", ThreadMode::Act, None, None)?;
    let att_meta = r#"{"attachments":[{"id":"a1","blake3_hex":"aaaa1111","blob_rel_path":"attachments/aaaa1111.txt"}]}"#;
    storage.append_node(
        t1.id.clone(),
        None,
        NodeRole::User,
        "with file".to_owned(),
        Some(att_meta.to_owned()),
    )?;

    let reader = storage.open_reader()?;
    let thread_meta_plan = explain_plan(
        &reader,
        node_lookup::LIST_THREAD_ATTACHMENT_META_SQL,
        &[&t1.id],
    )?;
    assert!(
        !has_full_table_scan(&thread_meta_plan, "nodes"),
        "list_thread_attachment_meta_jsons scanned nodes: {thread_meta_plan:?}"
    );
    assert!(
        thread_meta_plan.iter().any(|l| l
            .contains("SEARCH nodes USING INDEX idx_nodes_attachments_thread_rowid (thread_id=?)")),
        "expected partial index SEARCH for list_thread_attachment_meta_jsons: {thread_meta_plan:?}"
    );
    assert!(
        !thread_meta_plan.iter().any(|l| l.contains("TEMP B-TREE")),
        "unexpected temp B-tree sort for list_thread_attachment_meta_jsons: {thread_meta_plan:?}"
    );

    let files_plan = explain_plan(
        &reader,
        node_lookup::LIST_NODES_WITH_FILES_SQL,
        &[&t1.id, &50_i64],
    )?;
    assert!(
        !has_full_table_scan(&files_plan, "nodes"),
        "list_nodes_with_files scanned nodes: {files_plan:?}"
    );
    assert!(
        files_plan.iter().any(|l| l
            .contains("SEARCH nodes USING INDEX idx_nodes_attachments_thread_rowid (thread_id=?)")),
        "expected partial index SEARCH for list_nodes_with_files: {files_plan:?}"
    );
    assert!(
        !files_plan.iter().any(|l| l.contains("TEMP B-TREE")),
        "unexpected temp B-tree sort for list_nodes_with_files: {files_plan:?}"
    );

    let live_plan = explain_plan(
        &reader,
        node_lookup::COLLECT_LIVE_NODE_ATTACHMENT_META_SQL,
        &[],
    )?;
    assert!(
        !has_full_table_scan(&live_plan, "nodes"),
        "live attachment ref scan full-scanned nodes: {live_plan:?}"
    );
    assert!(
        live_plan
            .iter()
            .any(|l| { l.contains("SCAN nodes USING INDEX idx_nodes_attachments_thread_rowid") }),
        "expected partial index SCAN for live attachment refs: {live_plan:?}"
    );
    Ok(())
}

#[test]
fn unread_done_summary_uses_indexed_seeks() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("unread_plan.sqlite"))?;
    seed_searchable_corpus(&storage, 20, 150)?;
    {
        let mut conn = Connection::open(storage.db_path())?;
        let tx = conn.transaction()?;
        {
            let mut ins_run = tx.prepare(
                "INSERT INTO agent_runs (id, thread_id, mode, status, max_steps, last_heartbeat_ms, created_at_ms, updated_at_ms)
                 VALUES (?1, ?2, 'act', ?3, 4, 1700000000000, 1700000000000, 1700000000000)",
            )?;
            for t in 0..20 {
                let st = match t % 4 {
                    0 => "completed",
                    1 => "failed",
                    2 => "running",
                    _ => "cancelled",
                };
                ins_run.execute(params![format!("run-{t:03}"), format!("t-plan-{t:03}"), st])?;
            }
        }
        tx.commit()?;
    }
    for i in 0..40 {
        storage.set_kv_meta(format!("thread_todos:t-other-{i:03}"), "[]".to_owned())?;
    }
    for (tid, rev) in [
        ("t-plan-000", "10"),
        ("t-plan-001", "not-a-num"),
        ("t-plan-002", "0"),
        ("t-plan-003", "0"),
        ("t-plan-004", "999999"),
        ("deleted-thread", "0"),
    ] {
        storage.set_kv_meta(format!("thread.last_viewed_rev:{tid}"), rev.to_owned())?;
    }

    for analyzed in [false, true] {
        let reader = Connection::open(storage.db_path())?;
        if analyzed {
            reader.execute_batch("ANALYZE;")?;
        }
        let plan = explain_plan(&reader, thread_queries::UNREAD_DONE_SUMMARY_SQL, &[])?;
        assert!(
            plan.iter()
                .any(|l| l.contains("SEARCH kv USING INDEX sqlite_autoindex_kv_meta_1"))
                && plan
                    .iter()
                    .any(|l| l.contains("SEARCH n USING COVERING INDEX idx_nodes_thread_rowid"))
                && plan
                    .iter()
                    .any(|l| l.contains("SEARCH ar") && l.contains("idx_agent_runs_thread_status")),
            "expected indexed SEARCHes (analyzed={analyzed}): {plan:?}"
        );
        assert!(
            !plan.iter().any(|l| l.contains("TEMP B-TREE FOR GROUP BY"))
                && ["kv_meta", "nodes", "agent_runs", "kv", "n", "ar"]
                    .iter()
                    .all(|t| !has_full_table_scan(&plan, t)),
            "unexpected GROUP BY temp B-tree or full scan (analyzed={analyzed}): {plan:?}"
        );
        let mut stmt = reader.prepare(thread_queries::UNREAD_DONE_SUMMARY_SQL)?;
        let rows: Vec<(String, i64, i64, i64)> = stmt
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?
            .collect::<Result<_, _>>()?;
        let got: Vec<(&str, i64, i64)> = rows.iter().map(|r| (r.0.as_str(), r.2, r.3)).collect();
        assert_eq!(got, vec![("t-plan-001", 0, 1), ("t-plan-000", 10, 1)]);
        assert_eq!(stmt.get_status(StatementStatus::FullscanStep), 0);
        let vm_steps = stmt.get_status(StatementStatus::VmStep);
        assert!(
            vm_steps < 1_000,
            "bounded VmStep (analyzed={analyzed}): {vm_steps}"
        );
    }
    Ok(())
}

#[test]
fn pinned_nodes_batched_512_branch_id_dag_plans_use_indexes() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("pin_plan.sqlite"))?;
    let t1 = storage.create_thread(None, "Pins", ThreadMode::Act, None, None)?;
    let t2 = storage.create_thread(None, "Other", ThreadMode::Act, None, None)?;
    let other_node = storage.append_node(t2.id, None, NodeRole::User, "other".to_owned(), None)?;

    let mut node_ids = Vec::with_capacity(512);
    let mut parent = None;
    for i in 0..512_usize {
        let n = storage.append_node(
            t1.id.clone(),
            parent,
            if i % 2 == 0 {
                NodeRole::User
            } else {
                NodeRole::Assistant
            },
            format!("msg-{i}"),
            None,
        )?;
        parent = Some(n.id.clone());
        node_ids.push(n.id);
    }
    // Store pinned IDs in reverse order + include a cross-thread ID to verify chronological filtering.
    let mut pinned_input: Vec<String> = node_ids.iter().rev().take(511).cloned().collect();
    pinned_input.push(other_node.id);
    storage.set_kv_meta(
        format!("thread_pinned_nodes:{}", t1.id),
        serde_json::to_string(&pinned_input)?,
    )?;

    let pinned = storage.list_pinned_nodes(&t1.id)?;
    let got_ids: Vec<&str> = pinned.iter().map(|n| n.id.as_str()).collect();
    let expected_ids: Vec<&str> = node_ids.iter().skip(1).map(String::as_str).collect();
    assert_eq!(got_ids, expected_ids);

    let conn = storage.open_reader()?;
    let pin_sql = thread_queries::pinned_nodes_lookup_sql(4);
    let [n0, n1, n2, n3, ..] = node_ids.as_slice() else {
        return Err("expected at least 4 nodes".into());
    };
    let pin_plan = explain_plan(&conn, &pin_sql, params![&t1.id, n0, n1, n2, n3])?;
    assert!(
        !has_full_table_scan(&pin_plan, "nodes"),
        "pin plan: {pin_plan:?}"
    );

    let head = node_ids.last().ok_or("missing head")?;
    let id_plan = explain_plan(
        &conn,
        thread_queries::LIST_BRANCH_NODE_IDS_SQL,
        params![&t1.id, head, MAX_BRANCH_DEPTH],
    )?;
    assert!(
        !has_full_table_scan(&id_plan, "nodes"),
        "branch id plan: {id_plan:?}"
    );

    let dag_plan = explain_plan(
        &conn,
        dag::WALK_DAG_BRANCH_SQL,
        params![&t1.id, head, MAX_BRANCH_DEPTH],
    )?;
    assert!(
        !has_full_table_scan(&dag_plan, "nodes"),
        "dag walk plan: {dag_plan:?}"
    );
    assert!(
        !has_full_table_scan(&dag_plan, "dag_edges"),
        "dag edge plan: {dag_plan:?}"
    );

    let subgraph_plan = explain_plan(
        &conn,
        dag::LOAD_REACHABLE_DAG_SUBGRAPH_SQL,
        params![&t1.id, head, MAX_BRANCH_DEPTH],
    )?;
    assert!(
        !has_full_table_scan(&subgraph_plan, "nodes"),
        "dag subgraph nodes plan: {subgraph_plan:?}"
    );
    assert!(
        !has_full_table_scan(&subgraph_plan, "dag_edges"),
        "dag subgraph edges plan: {subgraph_plan:?}"
    );
    assert!(
        subgraph_plan
            .iter()
            .any(|line| line.contains("sqlite_autoindex_nodes_1")),
        "expected nodes unique index in subgraph plan: {subgraph_plan:?}"
    );
    assert!(
        subgraph_plan.iter().any(|line| {
            line.contains("COVERING INDEX idx_dag_edges_child_ord_parent")
                && line.contains("thread_id=? AND child_id=?")
        }),
        "expected covering dag_edges child/ord/parent index lookup in subgraph plan: {subgraph_plan:?}"
    );
    Ok(())
}

#[test]
fn redundant_prefix_indexes_removed_queries_stay_indexed() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("prefix_idx.sqlite"))?;
    let conn = storage.open_reader()?;

    for removed in [
        "idx_wallet_ledger_created",
        "idx_agent_runs_thread",
        "idx_steering_queue_thread_status",
    ] {
        let count: i64 = conn.query_row(
            "SELECT COUNT(*) FROM sqlite_master WHERE type = 'index' AND name = ?1",
            params![removed],
            |r| r.get(0),
        )?;
        assert_eq!(count, 0, "redundant index {removed} should not exist");
    }

    let wallet_plan = explain_plan(
        &conn,
        "SELECT COALESCE(SUM(cost_micros), 0) FROM wallet_ledger WHERE created_at_ms >= ?1",
        params![1_700_000_000_000_i64],
    )?;
    assert!(
        wallet_plan
            .iter()
            .any(|l| l.contains("idx_wallet_ledger_created_cost")),
        "wallet_ledger query missed covering index: {wallet_plan:?}"
    );
    assert!(!has_full_table_scan(&wallet_plan, "wallet_ledger"));

    let runs_plan = explain_plan(
        &conn,
        "SELECT id FROM agent_runs WHERE thread_id = ?1",
        params!["t-1"],
    )?;
    assert!(
        runs_plan
            .iter()
            .any(|l| l.contains("idx_agent_runs_thread_updated")
                || l.contains("idx_agent_runs_thread_status")),
        "agent_runs query missed composite index: {runs_plan:?}"
    );
    assert!(!has_full_table_scan(&runs_plan, "agent_runs"));

    let steer_plan = explain_plan(
        &conn,
        "SELECT id FROM steering_queue WHERE thread_id = ?1 AND status = 'pending'",
        params!["t-1"],
    )?;
    assert!(
        steer_plan
            .iter()
            .any(|l| l.contains("idx_steering_queue_thread_status_lane")),
        "steering_queue query missed composite index: {steer_plan:?}"
    );
    assert!(!has_full_table_scan(&steer_plan, "steering_queue"));
    Ok(())
}

#[test]
fn dag_threads_split_queries_use_composite_indexes() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("split_dag.sqlite"))?;
    seed_searchable_corpus(&storage, 6, 30)?;
    let conn = storage.open_reader()?;

    let dag_kind_plan = explain_plan(
        &conn,
        dag::LIST_DAG_NODES_BY_KIND_SQL,
        params!["t-plan-000", "branch_fold"],
    )?;
    assert!(
        dag_kind_plan
            .iter()
            .any(|l| l.contains("SEARCH nodes USING INDEX idx_nodes_thread_kind"))
            && !dag_kind_plan.iter().any(|l| l.contains("TEMP B-TREE")),
        "filtered list_dag_nodes plan: {dag_kind_plan:?}"
    );
    let mut dag_stmt = conn.prepare(dag::LIST_DAG_NODES_BY_KIND_SQL)?;
    assert_eq!(
        dag_stmt
            .query_map(params!["t-plan-000", "branch_fold"], |_| Ok(()))?
            .count(),
        0
    );
    assert_eq!(dag_stmt.get_status(StatementStatus::Sort), 0);
    assert_eq!(dag_stmt.get_status(StatementStatus::FullscanStep), 0);

    let dag_all_plan = explain_plan(&conn, dag::LIST_DAG_NODES_SQL, params!["t-plan-000"])?;
    assert!(!has_full_table_scan(&dag_all_plan, "nodes"));

    let ws_plan = explain_plan(
        &conn,
        thread_queries::LIST_THREADS_BY_WORKSPACE_SQL,
        params![DEFAULT_WORKSPACE_ID],
    )?;
    assert!(
        ws_plan
            .iter()
            .any(|l| l.contains("SEARCH threads USING INDEX idx_threads_ws_pinned_updated"))
            && !ws_plan.iter().any(|l| l.contains("TEMP B-TREE")),
        "workspace list_threads plan: {ws_plan:?}"
    );
    let mut ws_stmt = conn.prepare(thread_queries::LIST_THREADS_BY_WORKSPACE_SQL)?;
    assert_eq!(
        ws_stmt
            .query_map(params![DEFAULT_WORKSPACE_ID], map_thread_row)?
            .count(),
        6
    );
    assert_eq!(ws_stmt.get_status(StatementStatus::Sort), 0);
    assert_eq!(ws_stmt.get_status(StatementStatus::FullscanStep), 0);

    let all_plan = explain_plan(&conn, thread_queries::LIST_THREADS_ALL_SQL, &[])?;
    assert!(
        all_plan
            .iter()
            .any(|l| l.contains("idx_threads_pinned_updated"))
            && !all_plan.iter().any(|l| l.contains("TEMP B-TREE")),
        "all-workspace list_threads plan: {all_plan:?}"
    );
    let mut all_stmt = conn.prepare(thread_queries::LIST_THREADS_ALL_SQL)?;
    assert_eq!(all_stmt.query_map([], map_thread_row)?.count(), 6);
    assert_eq!(all_stmt.get_status(StatementStatus::Sort), 0);
    Ok(())
}

#[test]
fn steering_split_queries_use_composite_indexes() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("split_steer.sqlite"))?;
    seed_searchable_corpus(&storage, 3, 5)?;
    let conn = storage.open_reader()?;

    let lane_plan = explain_plan(
        &conn,
        steering_repo::PENDING_STEERING_BY_LANE_SQL,
        params!["t-plan-000", "steer"],
    )?;
    assert!(
        lane_plan.iter().any(|l| {
            l.contains("SEARCH steering_queue USING INDEX idx_steering_queue_thread_status_lane")
        }) && !lane_plan.iter().any(|l| l.contains("TEMP B-TREE")),
        "lane pending_steering plan: {lane_plan:?}"
    );
    let mut stmt = conn.prepare(steering_repo::PENDING_STEERING_BY_LANE_SQL)?;
    assert_eq!(
        stmt.query_map(params!["t-plan-000", "steer"], |_| Ok(()))?
            .count(),
        0
    );
    assert_eq!(stmt.get_status(StatementStatus::Sort), 0);

    let all_plan = explain_plan(
        &conn,
        steering_repo::PENDING_STEERING_ALL_SQL,
        params!["t-plan-000"],
    )?;
    assert!(!has_full_table_scan(&all_plan, "steering_queue"));
    drop(stmt);
    drop(conn);

    let rw = Connection::open(storage.db_path())?;
    for (sql, args) in [
        (
            steering_repo::DRAIN_STEERING_BY_LANE_SQL,
            params!["t-plan-000", "steer"],
        ),
        (steering_repo::DRAIN_STEERING_ALL_SQL, params!["t-plan-000"]),
        (
            steering_repo::TAKE_PENDING_STEERING_BY_ID_SQL,
            params!["t-plan-000", "s-1"],
        ),
        (
            steering_repo::TAKE_PENDING_STEERING_LATEST_SQL,
            params!["t-plan-000"],
        ),
    ] {
        let plan = explain_plan(&rw, sql, args)?;
        assert!(
            !has_full_table_scan(&plan, "steering_queue"),
            "steering write scanned table ({sql}): {plan:?}"
        );
    }
    Ok(())
}

#[test]
fn harness_prompt_split_queries_use_indexes() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("split_hp.sqlite"))?;
    seed_searchable_corpus(&storage, 3, 5)?;
    let conn = storage.open_reader()?;

    for (label, sql) in [
        ("by_thread", harness::LIST_AGENT_RUNS_BY_THREAD_SQL),
        (
            "active_by_thread",
            harness::LIST_AGENT_RUNS_ACTIVE_BY_THREAD_SQL,
        ),
    ] {
        let plan = explain_plan(&conn, sql, params!["t-plan-000", 20_i64])?;
        assert!(
            plan.iter().any(|l| {
                l.contains("SEARCH agent_runs USING INDEX idx_agent_runs_thread_updated")
            }) && !plan.iter().any(|l| l.contains("TEMP B-TREE")),
            "list_agent_runs({label}) plan: {plan:?}"
        );
        let mut stmt = conn.prepare(sql)?;
        assert_eq!(
            stmt.query_map(params!["t-plan-000", 20_i64], |_| Ok(()))?
                .count(),
            0
        );
        assert_eq!(stmt.get_status(StatementStatus::Sort), 0);
    }

    let all_plan = explain_plan(&conn, harness::LIST_AGENT_RUNS_ALL_SQL, params![20_i64])?;
    assert!(
        all_plan
            .iter()
            .any(|l| l.contains("idx_agent_runs_updated"))
            && !all_plan.iter().any(|l| l.contains("TEMP B-TREE")),
        "list_agent_runs(all) plan: {all_plan:?}"
    );
    let mut all_stmt = conn.prepare(harness::LIST_AGENT_RUNS_ALL_SQL)?;
    assert_eq!(all_stmt.query_map(params![20_i64], |_| Ok(()))?.count(), 0);
    assert_eq!(all_stmt.get_status(StatementStatus::Sort), 0);

    let active_plan = explain_plan(&conn, harness::LIST_AGENT_RUNS_ACTIVE_SQL, params![20_i64])?;
    assert!(!has_full_table_scan(&active_plan, "agent_runs"));
    Ok(())
}

#[test]
fn background_tasks_split_queries_use_indexes() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("split_bg.sqlite"))?;
    let conn = storage.open_reader()?;

    let by_thread = explain_plan(
        &conn,
        bg_tasks::LIST_BG_TASKS_BY_THREAD_SQL,
        params!["t-bg-001", 50_i64],
    )?;
    assert!(
        by_thread
            .iter()
            .any(|l| l.contains("SEARCH background_tasks USING INDEX idx_bg_tasks_thread_started"))
            && !by_thread.iter().any(|l| l.contains("TEMP B-TREE")),
        "list_background_tasks(by_thread) plan: {by_thread:?}"
    );

    let all = explain_plan(&conn, bg_tasks::LIST_BG_TASKS_ALL_SQL, params![50_i64])?;
    assert!(
        all.iter().any(|l| l.contains("idx_bg_tasks_started"))
            && !all.iter().any(|l| l.contains("TEMP B-TREE")),
        "list_background_tasks(all) plan: {all:?}"
    );
    Ok(())
}

fn seed_dag_linear_thread(
    storage: &StorageHandle,
    thread_id: &str,
    node_count: usize,
) -> Result<String, Box<dyn std::error::Error>> {
    let mut conn = Connection::open(storage.db_path())?;
    conn.execute_batch("PRAGMA synchronous = OFF;")?;
    let tx = conn.transaction()?;
    let mut parent: Option<String> = None;
    {
        let mut ins_n = tx.prepare(
            "INSERT INTO nodes (id, thread_id, parent_id, kind, role, content, provider_meta_json, payload_json, created_at_ms)
             VALUES (?1, ?2, ?3, 'message', ?4, ?5, NULL, '{\"content\":\"\",\"kind\":\"message\",\"role\":\"user\"}', ?6)",
        )?;
        let mut ins_e = tx.prepare(
            "INSERT INTO dag_edges (thread_id, child_id, parent_id, ord) VALUES (?1, ?2, ?3, 0)",
        )?;
        for i in 0..node_count {
            let nid = format!("{thread_id}-n{i:04}");
            let role = if i % 2 == 0 { "user" } else { "assistant" };
            ins_n.execute(params![
                &nid,
                thread_id,
                parent.as_deref(),
                role,
                format!("msg {i}"),
                1_700_000_000_000_i64 + i64::try_from(i).unwrap_or(0)
            ])?;
            if let Some(p) = parent.as_deref() {
                ins_e.execute(params![thread_id, &nid, p])?;
            }
            parent = Some(nid);
        }
    }
    tx.commit()?;
    parent.ok_or_else(|| "empty chain".into())
}

#[test]
fn unfolded_branch_walk_records_stay_o1_indexed() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("branch_o1.sqlite"))?;
    let mut cases = Vec::new();
    for count in [50_usize, 200, 1_000] {
        let t = storage.create_thread(None, &format!("N{count}"), ThreadMode::Act, None, None)?;
        let leaf = seed_dag_linear_thread(&storage, &t.id, count)?;
        cases.push((count, t.id, leaf));
    }

    let conn = storage.open_reader()?;
    for (count, tid, leaf) in &cases {
        let (walk_res, walk_qs) = query_util::capture_sql_queries(|| {
            thread_queries::walk_unfolded_branch_on(&conn, tid, leaf)
        });
        let entries = walk_res?;
        assert_eq!(entries.len(), *count);
        assert_eq!(walk_qs.len(), 2, "walk N={count} queries: {walk_qs:?}");

        let (rec_res, rec_qs) = query_util::capture_sql_queries(|| {
            thread_queries::list_unfolded_branch_records_on(&conn, tid, leaf)
        });
        let recs = rec_res?;
        assert_eq!(recs.len(), *count);
        assert_eq!(rec_qs.len(), 2, "records N={count} queries: {rec_qs:?}");
    }

    let (_, tid, _) = cases.last().ok_or("missing seeded case")?;
    let nodes_plan = explain_plan(&conn, thread_queries::WALK_UNFOLDED_NODES_SQL, params![tid])?;
    let edges_plan = explain_plan(&conn, thread_queries::WALK_UNFOLDED_EDGES_SQL, params![tid])?;
    let recs_plan = explain_plan(
        &conn,
        thread_queries::LIST_UNFOLDED_RECORDS_SQL,
        params![tid],
    )?;
    assert!(!has_full_table_scan(&nodes_plan, "nodes"), "{nodes_plan:?}");
    assert!(
        !has_full_table_scan(&edges_plan, "dag_edges")
            && !edges_plan.iter().any(|l| l.contains("TEMP B-TREE")),
        "{edges_plan:?}"
    );
    assert!(!has_full_table_scan(&recs_plan, "nodes"), "{recs_plan:?}");
    Ok(())
}

#[test]
fn unfolded_branch_parity_handles_legacy_pinned_nested_folds() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("branch_folds.sqlite"))?;
    let t_legacy = storage.create_thread(None, "Legacy", ThreadMode::Act, None, None)?;
    let t_fold = storage.create_thread(None, "NestedFold", ThreadMode::Act, None, None)?;

    let rw = Connection::open(storage.db_path())?;
    let ins_node = "INSERT INTO nodes (id, thread_id, parent_id, kind, role, content, provider_meta_json, payload_json, created_at_ms)
                    VALUES (?1, ?2, ?3, ?4, 'user', ?5, NULL, '{\"content\":\"\",\"kind\":\"message\",\"role\":\"user\"}', ?6)";
    let ins_edge =
        "INSERT INTO dag_edges (thread_id, child_id, parent_id, ord) VALUES (?1, ?2, ?3, ?4)";

    // Legacy non-DAG chain (no dag_edges rows, relies on nodes.parent_id).
    rw.execute(
        ins_node,
        params!["l0", &t_legacy.id, None::<&str>, "message", "l0", 1_i64],
    )?;
    rw.execute(
        ins_node,
        params!["l1", &t_legacy.id, Some("l0"), "message", "l1", 2_i64],
    )?;
    rw.execute(
        ins_node,
        params!["l2", &t_legacy.id, Some("l1"), "message", "l2", 3_i64],
    )?;

    // Nested pinned-prefix BranchFold:
    // p0 -> m1 -> m2 -> f_inner(anc=p0, head=m2) -> m3 -> f_outer(anc=p0, head=m3) -> tail
    // Unfolded chronological order must be: [p0, m1, m2, f_inner, m3, f_outer, tail].
    for (id, parent, kind, ts) in [
        ("p0", None, "message", 1_i64),
        ("m1", Some("p0"), "message", 2),
        ("m2", Some("m1"), "message", 3),
        ("f_inner", Some("p0"), "branch_fold", 4),
        ("m3", Some("f_inner"), "message", 5),
        ("f_outer", Some("p0"), "branch_fold", 6),
        ("tail", Some("f_outer"), "message", 7),
    ] {
        rw.execute(ins_node, params![id, &t_fold.id, parent, kind, id, ts])?;
    }
    for (child, parent, ord) in [
        ("m1", "p0", 0_i64),
        ("m2", "m1", 0),
        ("f_inner", "p0", 0),
        ("f_inner", "m2", 1),
        ("m3", "f_inner", 0),
        ("f_outer", "p0", 0),
        ("f_outer", "m3", 1),
        ("tail", "f_outer", 0),
    ] {
        rw.execute(ins_edge, params![&t_fold.id, child, parent, ord])?;
    }
    drop(rw);

    let conn = storage.open_reader()?;
    let legacy_ids: Vec<String> =
        thread_queries::walk_unfolded_branch_on(&conn, &t_legacy.id, "l2")?
            .into_iter()
            .map(|e| e.id)
            .collect();
    assert_eq!(legacy_ids, vec!["l0", "l1", "l2"]);

    let unfolded = thread_queries::walk_unfolded_branch_on(&conn, &t_fold.id, "tail")?;
    let unfolded_ids: Vec<&str> = unfolded.iter().map(|e| e.id.as_str()).collect();
    assert_eq!(
        unfolded_ids,
        vec!["p0", "m1", "m2", "f_inner", "m3", "f_outer", "tail"]
    );
    let fold_flags: Vec<bool> = unfolded.iter().map(|e| e.is_branch_fold).collect();
    assert_eq!(
        fold_flags,
        vec![false, false, false, true, false, true, false]
    );

    let record_ids: Vec<String> =
        thread_queries::list_unfolded_branch_records_on(&conn, &t_fold.id, "tail")?
            .into_iter()
            .map(|r| r.id)
            .collect();
    assert_eq!(record_ids, vec!["p0", "m1", "m2", "m3", "tail"]);
    assert!(thread_queries::walk_unfolded_branch_on(&conn, &t_fold.id, "missing")?.is_empty());
    Ok(())
}

#[test]
fn unfolded_branch_detects_cycles_traversal_limit() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("branch_errors.sqlite"))?;
    let t_cycle = storage.create_thread(None, "Cycle", ThreadMode::Act, None, None)?;
    let t_limit = storage.create_thread(None, "Limit", ThreadMode::Act, None, None)?;
    let leaf = seed_dag_linear_thread(&storage, &t_limit.id, 12)?;

    let rw = Connection::open(storage.db_path())?;
    rw.execute_batch("PRAGMA foreign_keys = OFF;")?;
    let ins_node = "INSERT INTO nodes (id, thread_id, parent_id, kind, role, content, provider_meta_json, payload_json, created_at_ms)
                    VALUES (?1, ?2, ?3, 'message', 'user', 'x', NULL, '{\"content\":\"x\",\"kind\":\"message\",\"role\":\"user\"}', 1)";
    rw.execute(ins_node, params!["c1", &t_cycle.id, Some("c2")])?;
    rw.execute(ins_node, params!["c2", &t_cycle.id, Some("c1")])?;
    rw.execute(
        "INSERT INTO dag_edges (thread_id, child_id, parent_id, ord) VALUES (?1, 'c1', 'c2', 0), (?1, 'c2', 'c1', 0)",
        params![&t_cycle.id],
    )?;
    drop(rw);

    let conn = storage.open_reader()?;
    let cycle_err = thread_queries::walk_unfolded_branch_on(&conn, &t_cycle.id, "c2")
        .err()
        .ok_or("expected cycle error")?;
    assert_eq!(cycle_err.key, DiagnosticKey::InvalidInput);
    assert_eq!(cycle_err.detail_code.as_deref(), Some("dag_cycle_detected"));

    let limit_err = thread_queries::walk_unfolded_branch_with_limit(&conn, &t_limit.id, &leaf, 10)
        .err()
        .ok_or("expected traversal limit error")?;
    assert_eq!(limit_err.key, DiagnosticKey::InvalidInput);
    assert_eq!(
        limit_err.detail_code.as_deref(),
        Some("dag_traversal_limit")
    );

    let exact_ok = thread_queries::walk_unfolded_branch_with_limit(&conn, &t_limit.id, &leaf, 12)?;
    assert_eq!(exact_ok.len(), 12);
    Ok(())
}

#[test]
fn walk_dag_branch_single_query_with_secondary_edges() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("walk_single.sqlite"))?;
    let t = storage.create_thread(None, "WalkSingle", ThreadMode::Act, None, None)?;
    let n1 = storage.put_dag_node(DagNode::new(
        t.id.clone(),
        Vec::new(),
        NodePayload::Message {
            role: NodeRole::User,
            content: "first".to_owned(),
            provider_meta_json: None,
            legacy_node_id: None,
        },
        10,
    )?)?;
    let n2 = storage.put_dag_node(DagNode::new(
        t.id.clone(),
        vec![n1.id],
        NodePayload::Message {
            role: NodeRole::Assistant,
            content: "second".to_owned(),
            provider_meta_json: None,
            legacy_node_id: None,
        },
        20,
    )?)?;
    let fold = storage.put_dag_node(DagNode::new(
        t.id.clone(),
        vec![n1.id, n2.id],
        NodePayload::BranchFold {
            summary: "folded".to_owned(),
            folded_branch_head: n2.id,
            folded_count: 1,
        },
        30,
    )?)?;

    let (walked, queries) =
        query_util::capture_sql_queries(|| storage.walk_dag_branch(&t.id, &fold.id));
    let walked = walked?;
    assert_eq!(
        queries.len(),
        1,
        "walk_dag_branch must execute 1 query, got {}: {queries:?}",
        queries.len()
    );
    assert_eq!(walked.len(), 2);
    assert_eq!(walked.first().map(|n| n.id), Some(n1.id));
    assert_eq!(walked.get(1).map(|n| n.id), Some(fold.id));
    assert_eq!(
        walked.get(1).map(|n| n.parents.as_slice()),
        Some(&[n1.id, n2.id][..])
    );
    Ok(())
}

#[test]
fn render_projection_unfold_snapshots_single_query_indexed() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("rp_single.sqlite"))?;
    let t = storage.create_thread(None, "RPSingle", ThreadMode::Act, None, None)?;
    let mut parent = None;
    let mut ids = Vec::new();
    for i in 0..20_usize {
        let role = if i % 2 == 0 {
            NodeRole::User
        } else {
            NodeRole::Assistant
        };
        let n = storage.append_node(t.id.clone(), parent, role, format!("turn {i}"), None)?;
        parent = Some(n.id.clone());
        ids.push(n.id);
    }
    let first_id = ids.first().cloned().unwrap_or_default();
    let mid_id = ids.get(10).cloned().unwrap_or_default();
    let last_id = ids.last().cloned().unwrap_or_default();
    storage.set_kv_meta(format!("thread_excluded:{}", t.id), "[]".to_owned())?;
    storage.set_kv_meta(format!("thread_context_start:{}", t.id), first_id.clone())?;

    // Default window with has_earlier=true and non-mid-turn predecessor executes 1 query.
    let (snap, qs) = query_util::capture_sql_queries(|| {
        storage.load_render_projection_snapshot(&t.id, None, None, 10)
    });
    let snap = snap?;
    assert_eq!(qs.len(), 1, "default render projection queries: {qs:?}");
    assert_eq!(snap.nodes.len(), 10);
    assert!(snap.has_earlier);
    assert_eq!(
        snap.pinned_context_node_id.as_deref(),
        Some(first_id.as_str())
    );

    // Cursor `before_node_id` window executes 1 query.
    let (before_snap, before_qs) = query_util::capture_sql_queries(|| {
        storage.load_render_projection_snapshot(&t.id, Some(&mid_id), None, 10)
    });
    let before_snap = before_snap?;
    assert_eq!(
        before_qs.len(),
        1,
        "before render projection queries: {before_qs:?}"
    );
    assert_eq!(before_snap.nodes.len(), 10);
    assert!(!before_snap.has_earlier);

    // Unfold branch snapshot executes 1 query and returns span + kv_meta.
    let head_id = NodeId::parse(&last_id)?;
    let (unfold_snap, unfold_qs) = query_util::capture_sql_queries(|| {
        storage.load_unfold_branch_snapshot(&t.id, &head_id, None)
    });
    let unfold_snap = unfold_snap?;
    assert_eq!(unfold_qs.len(), 1, "unfold snapshot queries: {unfold_qs:?}");
    assert_eq!(unfold_snap.unfolded_nodes.len(), 20);
    assert_eq!(
        unfold_snap.pinned_context_node_id.as_deref(),
        Some(first_id.as_str())
    );
    Ok(())
}

#[test]
fn unfold_and_reachable_dag_use_covering_edges_and_open_optimize_populates_stat1() -> TestResult {
    assert!(
        !render_projection_query::UNFOLD_BRANCH_SNAPSHOT_SQL.contains("substr("),
        "UNFOLD_BRANCH_SNAPSHOT_SQL must not scan payload_json with substr()"
    );
    assert!(
        !render_projection_query::UNFOLD_BRANCH_SNAPSHOT_SQL.contains("instr("),
        "UNFOLD_BRANCH_SNAPSHOT_SQL must not use instr() inside recursive CTE"
    );
    assert!(
        !dag::LOAD_REACHABLE_DAG_SUBGRAPH_SQL.contains("instr("),
        "LOAD_REACHABLE_DAG_SUBGRAPH_SQL must not use instr() inside recursive CTE"
    );

    let dir = tempdir()?;
    let db_path = dir.path().join("covering_unfold.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let t = storage.create_thread(None, "CoveringUnfold", ThreadMode::Act, None, None)?;

    let p0 = storage.put_dag_node(DagNode::new(
        t.id.clone(),
        Vec::new(),
        NodePayload::Message {
            role: NodeRole::User,
            content: "pinned".to_owned(),
            provider_meta_json: None,
            legacy_node_id: None,
        },
        1,
    )?)?;
    let m1 = storage.put_dag_node(DagNode::new(
        t.id.clone(),
        vec![p0.id],
        NodePayload::Message {
            role: NodeRole::Assistant,
            content: "inner-1".to_owned(),
            provider_meta_json: None,
            legacy_node_id: None,
        },
        2,
    )?)?;
    let f_inner = storage.put_dag_node(DagNode::new(
        t.id.clone(),
        vec![p0.id, m1.id],
        NodePayload::BranchFold {
            summary: "inner fold".to_owned(),
            folded_branch_head: m1.id,
            folded_count: 1,
        },
        3,
    )?)?;
    let m2 = storage.put_dag_node(DagNode::new(
        t.id.clone(),
        vec![f_inner.id],
        NodePayload::Message {
            role: NodeRole::User,
            content: "inner-2".to_owned(),
            provider_meta_json: None,
            legacy_node_id: None,
        },
        4,
    )?)?;
    let f_outer = storage.put_dag_node(DagNode::new(
        t.id.clone(),
        vec![p0.id, m2.id],
        NodePayload::BranchFold {
            summary: "outer fold".to_owned(),
            folded_branch_head: m2.id,
            folded_count: 2,
        },
        5,
    )?)?;

    let unfold_snap = storage.load_unfold_branch_snapshot(&t.id, &m2.id, Some(&f_outer.id))?;
    let unfolded_ids: Vec<NodeId> = unfold_snap.unfolded_nodes.iter().map(|n| n.id).collect();
    assert_eq!(unfolded_ids, vec![m1.id, m2.id]);

    let conn = storage.open_reader()?;
    let m2_hex = m2.id.to_hex();
    let fold_hex = f_outer.id.to_hex();
    let unfold_plan = explain_plan(
        &conn,
        render_projection_query::UNFOLD_BRANCH_SNAPSHOT_SQL,
        params![
            &t.id,
            m2_hex.as_str(),
            Some(fold_hex.as_str()),
            MAX_BRANCH_DEPTH,
            "thread_excluded:x",
            "thread_context_start:x",
            "thread_pinned_nodes:x",
        ],
    )?;
    assert!(
        unfold_plan.iter().any(|line| {
            line.contains("COVERING INDEX idx_dag_edges_child_ord_parent")
                && line.contains("thread_id=? AND child_id=?")
        }),
        "unfold plan missed covering dag_edges child lookup: {unfold_plan:?}"
    );
    assert!(
        !has_full_table_scan(&unfold_plan, "nodes")
            && !has_full_table_scan(&unfold_plan, "dag_edges"),
        "unfold plan performed full scan: {unfold_plan:?}"
    );

    let reach_plan = explain_plan(
        &conn,
        dag::LOAD_REACHABLE_DAG_SUBGRAPH_SQL,
        params![&t.id, fold_hex.as_str(), MAX_BRANCH_DEPTH],
    )?;
    assert!(
        reach_plan.iter().any(|line| {
            line.contains("COVERING INDEX idx_dag_edges_child_ord_parent")
                && line.contains("thread_id=? AND child_id=?")
        }),
        "reachable subgraph plan missed covering dag_edges child lookup: {reach_plan:?}"
    );
    assert!(
        !has_full_table_scan(&reach_plan, "nodes")
            && !has_full_table_scan(&reach_plan, "dag_edges"),
        "reachable subgraph plan performed full scan: {reach_plan:?}"
    );
    drop(conn);
    storage.shutdown()?;

    // Drop sqlite_stat1 to simulate an older database lacking planner stats, then reopen
    // and verify writer-open `PRAGMA optimize(65538)` repopulates `sqlite_stat1`.
    {
        let raw = Connection::open(&db_path)?;
        raw.execute_batch("DROP TABLE IF EXISTS sqlite_stat1;")?;
    }
    let reopened = StorageHandle::open(&db_path)?;
    reopened.set_kv_meta("optimize_probe".to_owned(), "1".to_owned())?;
    let stat_rows: i64 =
        reopened
            .open_reader()?
            .query_row("SELECT COUNT(*) FROM sqlite_stat1", [], |r| r.get(0))?;
    assert!(
        stat_rows > 0,
        "PRAGMA optimize(65538) on writer open must populate sqlite_stat1 rows"
    );
    reopened.shutdown()?;
    Ok(())
}
