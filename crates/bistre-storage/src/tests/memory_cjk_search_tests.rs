//! Integration tests for `memory_entries_fts_cjk`: EXPLAIN QUERY PLAN routing, Latin-only
//! zero-bloat indexing, write-path sync, corruption fallback/rebuild with `secure-delete = 1`,
//! and strict workspace/scope isolation.

use std::sync::Arc;
use std::sync::atomic::Ordering;

use bistre_protocol::{
    AppSettings, BistreError, BistreResult, DiagnosticKey, HybridSourceKind, MemoryEntryRecord,
    MemoryScopeKind, ThreadMode,
};
use rusqlite::{Connection, params_from_iter};
use tempfile::tempdir;

use crate::scoped_search::{
    MemoryAccessScope, MemoryFtsIndex, MemoryScopeFilter, build_memory_fts_query,
};
use crate::{HybridSearchQuery, SettingsBundleTxInput, StorageHandle, map_sqlite_err};

fn io_err() -> BistreError {
    BistreError::new(DiagnosticKey::StorageIoError)
}

fn open_temp_store(name: &str) -> BistreResult<(tempfile::TempDir, Arc<StorageHandle>)> {
    let dir = tempdir().map_err(|_| io_err())?;
    let store = StorageHandle::open_test_ephemeral(dir.path().join(name))?;
    Ok((dir, store))
}

fn explain_plan(
    conn: &Connection,
    sql: &str,
    bind: &[rusqlite::types::Value],
) -> BistreResult<Vec<String>> {
    let mut stmt = conn
        .prepare(&format!("EXPLAIN QUERY PLAN {sql}"))
        .map_err(map_sqlite_err)?;
    stmt.query_map(params_from_iter(bind.iter()), |r| r.get::<_, String>(3))
        .map_err(map_sqlite_err)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(map_sqlite_err)
}

fn assert_uses_memory_cjk_index(plan: &[String], label: &str) {
    assert!(
        plan.iter().any(|l| l.contains("memory_entries_fts_cjk")),
        "{label} missed memory_entries_fts_cjk: {plan:?}"
    );
    assert!(
        !plan.iter().any(|l| {
            l == "SCAN memory_entries"
                || l.starts_with("SCAN memory_entries ")
                || l == "SCAN m"
                || l.starts_with("SCAN m ")
        }),
        "{label} performed full-table SCAN on memory_entries: {plan:?}"
    );
}

#[test]
fn memory_cjk_query_plans_use_index_without_table_scan() -> BistreResult<()> {
    let (_dir, store) = open_temp_store("mem_cjk_plans.db")?;
    let t = store.create_thread(Some("ws-plan".into()), "Plan", ThreadMode::Act, None, None)?;
    store.upsert_memory_entry(
        None,
        MemoryScopeKind::Thread,
        t.id.clone(),
        "設計方針".to_owned(),
        "API設計メモ".to_owned(),
        Some(t.id.clone()),
        false,
    )?;

    let reader = store.open_reader()?;
    let access = MemoryAccessScope::new(&t.id, Some("ws-plan"));

    let q_unscoped = build_memory_fts_query(
        MemoryFtsIndex::Cjk,
        "\"設計\"",
        &[],
        MemoryScopeFilter::Unscoped(Some(MemoryScopeKind::Thread), Some(&t.id)),
        10,
        false,
    );
    assert_uses_memory_cjk_index(
        &explain_plan(&reader, &q_unscoped.sql, &q_unscoped.bind)?,
        "search_memory_entries",
    );

    let q_scoped = build_memory_fts_query(
        MemoryFtsIndex::Cjk,
        "\"設計\"",
        &["API"],
        MemoryScopeFilter::Scoped(None, &access),
        10,
        false,
    );
    assert_uses_memory_cjk_index(
        &explain_plan(&reader, &q_scoped.sql, &q_scoped.bind)?,
        "search_memory_entries_scoped",
    );

    let q_hybrid = build_memory_fts_query(
        MemoryFtsIndex::Cjk,
        "\"設計\"",
        &["API"],
        MemoryScopeFilter::Scoped(None, &access),
        20,
        true,
    );
    assert_uses_memory_cjk_index(
        &explain_plan(&reader, &q_hybrid.sql, &q_hybrid.bind)?,
        "hybrid_search",
    );

    // Clearing memory_entries_fts_cjk proves all three live CJK query paths route through it.
    store.write_tx(|tx| {
        tx.execute("DELETE FROM memory_entries_fts_cjk", [])
            .map_err(map_sqlite_err)?;
        Ok(())
    })?;
    assert_eq!(
        store.search_memory_entries("設計", None, None, 10)?.len(),
        0
    );
    assert_eq!(
        store
            .search_memory_entries_scoped("設計", None, &access, 10)?
            .len(),
        0
    );
    let mut hq = HybridSearchQuery::new("設計", &t.id);
    hq.include_nodes = false;
    assert_eq!(store.hybrid_search(&hq)?.len(), 0);
    Ok(())
}

#[test]
fn memory_cjk_latin_only_entries_do_not_populate_cjk_index() -> BistreResult<()> {
    let (_dir, store) = open_temp_store("mem_cjk_latin_zero_bloat.db")?;
    let t = store.create_thread(None, "Latin", ThreadMode::Act, None, None)?;
    let latin = store.upsert_memory_entry(
        None,
        MemoryScopeKind::Global,
        String::new(),
        "architecture_rule".to_owned(),
        "pure latin memory content 12345".to_owned(),
        Some(t.id.clone()),
        false,
    )?;

    let reader = store.open_reader()?;
    let cjk_count: i64 = reader
        .query_row("SELECT COUNT(*) FROM memory_entries_fts_cjk", [], |r| {
            r.get(0)
        })
        .map_err(map_sqlite_err)?;
    assert_eq!(cjk_count, 0);

    // Updating a Latin entry to CJK populates exactly one row; updating back to Latin clears it.
    store.upsert_memory_entry(
        Some(latin.id.clone()),
        MemoryScopeKind::Global,
        String::new(),
        "設計ルール".to_owned(),
        "latin body".to_owned(),
        Some(t.id.clone()),
        false,
    )?;
    let after_cjk: i64 = reader
        .query_row("SELECT COUNT(*) FROM memory_entries_fts_cjk", [], |r| {
            r.get(0)
        })
        .map_err(map_sqlite_err)?;
    assert_eq!(after_cjk, 1);

    store.upsert_memory_entry(
        Some(latin.id),
        MemoryScopeKind::Global,
        String::new(),
        "architecture_rule".to_owned(),
        "back to latin only".to_owned(),
        Some(t.id),
        false,
    )?;
    let after_latin: i64 = reader
        .query_row("SELECT COUNT(*) FROM memory_entries_fts_cjk", [], |r| {
            r.get(0)
        })
        .map_err(map_sqlite_err)?;
    assert_eq!(after_latin, 0);
    assert_eq!(
        store.search_memory_entries("設計", None, None, 10)?.len(),
        0
    );
    Ok(())
}

#[test]
fn memory_cjk_write_paths_keep_index_synchronized() -> BistreResult<()> {
    let (_dir, store) = open_temp_store("mem_cjk_sync.db")?;
    let t1 = store.create_thread(None, "T1", ThreadMode::Act, None, None)?;
    let t2 = store.create_thread(None, "T2", ThreadMode::Act, None, None)?;

    // 1. Insert + update replaces old CJK tokens cleanly.
    let m1 = store.upsert_memory_entry(
        None,
        MemoryScopeKind::Global,
        String::new(),
        "初期設計".to_owned(),
        "旧プロトコル仕様".to_owned(),
        Some(t1.id.clone()),
        false,
    )?;
    assert_eq!(
        store
            .search_memory_entries("初期設計", None, None, 10)?
            .len(),
        1
    );
    store.upsert_memory_entry(
        Some(m1.id.clone()),
        MemoryScopeKind::Global,
        String::new(),
        "改訂仕様".to_owned(),
        "新アーキテクチャ記録".to_owned(),
        Some(t1.id.clone()),
        false,
    )?;
    assert_eq!(
        store
            .search_memory_entries("初期設計", None, None, 10)?
            .len(),
        0
    );
    assert_eq!(
        store
            .search_memory_entries("改訂仕様", None, None, 10)?
            .len(),
        1
    );

    // 2. Single-entry delete removes CJK tokens.
    store.delete_memory_entry(m1.id)?;
    assert_eq!(
        store
            .search_memory_entries("改訂仕様", None, None, 10)?
            .len(),
        0
    );

    // 3. Thread-scoped bulk delete removes thread memories from CJK index.
    store.upsert_memory_entry(
        None,
        MemoryScopeKind::Thread,
        t1.id.clone(),
        "スレッド記憶".to_owned(),
        "削除対象の日本語ノート".to_owned(),
        Some(t1.id.clone()),
        false,
    )?;
    store.upsert_memory_entry(
        None,
        MemoryScopeKind::Global,
        String::new(),
        "永続記憶".to_owned(),
        "リセット対象の日本語ノート".to_owned(),
        Some(t2.id.clone()),
        false,
    )?;
    assert_eq!(
        store
            .search_memory_entries("スレッド記憶", None, None, 10)?
            .len(),
        1
    );
    store.delete_threads_batch(vec![t1.id])?;
    assert_eq!(
        store
            .search_memory_entries("スレッド記憶", None, None, 10)?
            .len(),
        0
    );

    // 4. Factory settings reset clears memory_entries_fts_cjk completely.
    assert_eq!(
        store
            .search_memory_entries("永続記憶", None, None, 10)?
            .len(),
        1
    );
    store.reset_user_settings_tables()?;
    assert_eq!(
        store
            .search_memory_entries("永続記憶", None, None, 10)?
            .len(),
        0
    );
    let reader = store.open_reader()?;
    let remaining: i64 = reader
        .query_row("SELECT COUNT(*) FROM memory_entries_fts_cjk", [], |r| {
            r.get(0)
        })
        .map_err(map_sqlite_err)?;
    assert_eq!(remaining, 0);
    Ok(())
}

fn trigger_exists(conn: &Connection, name: &str) -> BistreResult<bool> {
    let exists: i64 = conn
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'trigger' AND name = ?1)",
            [name],
            |r| r.get(0),
        )
        .map_err(map_sqlite_err)?;
    Ok(exists != 0)
}

fn memory_cjk_secure_delete(conn: &Connection) -> BistreResult<i64> {
    conn.query_row(
        "SELECT v FROM memory_entries_fts_cjk_config WHERE k = 'secure-delete'",
        [],
        |r| r.get(0),
    )
    .map_err(map_sqlite_err)
}

fn corrupt_memory_cjk_index(store: &StorageHandle) -> BistreResult<()> {
    store.write_tx(|tx| {
        tx.execute("DELETE FROM memory_entries_fts_cjk_data WHERE id = 1", [])
            .map_err(map_sqlite_err)?;
        Ok(())
    })
}

fn mk_memory(
    scope: MemoryScopeKind,
    scope_id: &str,
    key: &str,
    content: &str,
) -> MemoryEntryRecord {
    MemoryEntryRecord {
        id: String::new(),
        scope,
        scope_id: scope_id.to_owned(),
        key: key.to_owned(),
        content: content.to_owned(),
        source_thread_id: None,
        pinned: false,
        updated_at_ms: 0,
    }
}

#[test]
fn memory_cjk_corrupt_index_falls_back_rebuilds_and_keeps_secure_delete() -> BistreResult<()> {
    let dir = tempdir().map_err(|_| io_err())?;
    let db_path = dir.path().join("mem_cjk_corrupt.sqlite");
    let store = StorageHandle::open(&db_path)?;
    let t = store.create_thread(Some("ws-r".into()), "Rebuild", ThreadMode::Act, None, None)?;
    store.upsert_memory_entry(
        None,
        MemoryScopeKind::Thread,
        t.id.clone(),
        "設計メモ".to_owned(),
        "破損復旧テストの日本語記録".to_owned(),
        Some(t.id.clone()),
        false,
    )?;
    store.upsert_memory_entry(
        None,
        MemoryScopeKind::Global,
        String::new(),
        "latin_only".to_owned(),
        "english note".to_owned(),
        Some(t.id.clone()),
        false,
    )?;

    let reader = store.open_reader()?;
    let sd_before: i64 = reader
        .query_row(
            "SELECT v FROM memory_entries_fts_cjk_config WHERE k = 'secure-delete'",
            [],
            |r| r.get(0),
        )
        .map_err(map_sqlite_err)?;
    assert_eq!(sd_before, 1);
    drop(reader);

    store.write_tx(|tx| {
        tx.execute("DELETE FROM memory_entries_fts_cjk_data WHERE id = 1", [])
            .map_err(map_sqlite_err)?;
        Ok(())
    })?;

    // Corrupt CJK index triggers scan fallback, marks FTS stale, and drops search triggers.
    let hits = store.search_memory_entries("破損復旧", None, None, 10)?;
    assert_eq!(hits.len(), 1);
    assert!(store.shared.fts_stale.load(Ordering::Acquire));
    assert_eq!(store.get_kv_meta("search.fts_stale")?.as_deref(), Some("1"));
    let r_stale = store.open_reader()?;
    assert!(!trigger_exists(&r_stale, "memory_entries_ai")?);
    assert!(!trigger_exists(&r_stale, "nodes_ai")?);
    drop(r_stale);
    store.shutdown()?;

    // Reopen rebuilds memory_entries_fts_cjk, clears stale flag, restores triggers, and keeps secure-delete = 1.
    let rebuilt = StorageHandle::open(&db_path)?;
    assert!(!rebuilt.shared.fts_stale.load(Ordering::Acquire));
    assert_eq!(rebuilt.get_kv_meta("search.fts_stale")?, None);
    let r2 = rebuilt.open_reader()?;
    assert!(trigger_exists(&r2, "memory_entries_ai")?);
    assert!(trigger_exists(&r2, "nodes_ai")?);
    assert_eq!(memory_cjk_secure_delete(&r2)?, 1);
    let cjk_rows: i64 = r2
        .query_row("SELECT COUNT(*) FROM memory_entries_fts_cjk", [], |r| {
            r.get(0)
        })
        .map_err(map_sqlite_err)?;
    assert_eq!(cjk_rows, 1);
    assert_eq!(
        rebuilt
            .search_memory_entries("破損復旧", None, None, 10)?
            .len(),
        1
    );
    Ok(())
}

fn upsert_mem(
    store: &StorageHandle,
    scope: MemoryScopeKind,
    scope_id: &str,
    key: &str,
    content: &str,
    source_thread_id: Option<&str>,
) -> BistreResult<MemoryEntryRecord> {
    store.upsert_memory_entry(
        None,
        scope,
        scope_id.to_owned(),
        key.to_owned(),
        content.to_owned(),
        source_thread_id.map(str::to_owned),
        false,
    )
}

#[test]
fn memory_cjk_corrupt_read_allows_mutations_and_rebuilds() -> BistreResult<()> {
    let dir = tempdir().map_err(|_| io_err())?;
    let db_path = dir.path().join("mem_cjk_corrupt_writes.db");
    let store = StorageHandle::open(&db_path)?;
    let t1 = store.create_thread(None, "keep", ThreadMode::Act, None, None)?;
    let t2 = store.create_thread(None, "drop", ThreadMode::Act, None, None)?;
    upsert_mem(
        &store,
        MemoryScopeKind::Global,
        "",
        "破損検知",
        "初期メモリ破損検知",
        Some(&t1.id),
    )?;
    upsert_mem(
        &store,
        MemoryScopeKind::Thread,
        &t2.id,
        "削除スレッド",
        "スレッド削除対象メモリ",
        Some(&t2.id),
    )?;

    corrupt_memory_cjk_index(&store)?;
    assert_eq!(
        store
            .search_memory_entries("破損検知", None, None, 10)?
            .len(),
        1
    );
    let r_stale = store.open_reader()?;
    assert!(!trigger_exists(&r_stale, "memory_entries_ai")?);
    assert!(!trigger_exists(&r_stale, "nodes_ai")?);
    drop(r_stale);

    let latin = upsert_mem(
        &store,
        MemoryScopeKind::Global,
        "",
        "latin_stale",
        "latin survives",
        Some(&t1.id),
    )?;
    let cjk = upsert_mem(
        &store,
        MemoryScopeKind::Global,
        "",
        "新規漢字",
        "破損後書込テスト",
        Some(&t1.id),
    )?;
    let scope = MemoryAccessScope::new(&t1.id, None);
    let scoped_latin = store.upsert_memory_entry_scoped(
        &scope,
        mk_memory(
            MemoryScopeKind::Thread,
            &t1.id,
            "scoped_latin",
            "scoped english note",
        ),
    )?;
    let scoped_cjk = store.upsert_memory_entry_scoped(
        &scope,
        mk_memory(
            MemoryScopeKind::Thread,
            &t1.id,
            "範囲漢字",
            "範囲限定メモリ",
        ),
    )?;
    store.delete_memory_entry(latin.id)?;
    store.delete_memory_entry_scoped(scoped_cjk.id, &scope)?;
    store.import_settings_bundle_atomic(SettingsBundleTxInput {
        settings: AppSettings::default(),
        kv_sets: Vec::new(),
        kv_deletes: Vec::new(),
        assistants: Vec::new(),
        memories: vec![
            mk_memory(
                MemoryScopeKind::Global,
                "",
                "bundle_latin",
                "imported latin entry",
            ),
            mk_memory(
                MemoryScopeKind::Global,
                "",
                "設定取込",
                "インポート漢字メモリ",
            ),
        ],
        cron_jobs: Vec::new(),
    })?;
    store.delete_thread(t2.id)?;

    for q in ["破損後書込", "設定取込", "imported"] {
        assert_eq!(store.search_memory_entries(q, None, None, 10)?.len(), 1);
    }
    assert!(!scoped_latin.id.is_empty() && !cjk.id.is_empty());
    store.shutdown()?;

    let rebuilt = StorageHandle::open(&db_path)?;
    let r2 = rebuilt.open_reader()?;
    assert!(!rebuilt.shared.fts_stale.load(Ordering::Acquire));
    assert_eq!(memory_cjk_secure_delete(&r2)?, 1);
    assert!(trigger_exists(&r2, "memory_entries_ai")?);
    assert!(trigger_exists(&r2, "nodes_ai")?);
    for q in ["破損後書込", "設定取込", "imported"] {
        assert_eq!(rebuilt.search_memory_entries(q, None, None, 10)?.len(), 1);
    }
    Ok(())
}

#[test]
fn memory_cjk_corrupt_read_allows_factory_reset_and_rebuilds() -> BistreResult<()> {
    let dir = tempdir().map_err(|_| io_err())?;
    let db_path = dir.path().join("mem_cjk_corrupt_reset.db");
    let store = StorageHandle::open(&db_path)?;
    store.upsert_memory_entry(
        None,
        MemoryScopeKind::Global,
        String::new(),
        "初期化対象".to_owned(),
        "リセット前メモリ".to_owned(),
        None,
        false,
    )?;

    corrupt_memory_cjk_index(&store)?;
    assert_eq!(
        store
            .search_memory_entries("初期化対象", None, None, 10)?
            .len(),
        1
    );
    store.reset_user_settings_tables()?;
    assert_eq!(store.list_memory_entries(None)?, Vec::new());
    store.shutdown()?;

    let rebuilt = StorageHandle::open(&db_path)?;
    let r2 = rebuilt.open_reader()?;
    assert!(!rebuilt.shared.fts_stale.load(Ordering::Acquire));
    assert_eq!(memory_cjk_secure_delete(&r2)?, 1);
    assert!(trigger_exists(&r2, "memory_entries_ai")?);
    assert!(trigger_exists(&r2, "nodes_ai")?);
    let cjk_rows: i64 = r2
        .query_row("SELECT COUNT(*) FROM memory_entries_fts_cjk", [], |r| {
            r.get(0)
        })
        .map_err(map_sqlite_err)?;
    assert_eq!(cjk_rows, 0);
    Ok(())
}

#[test]
fn memory_cjk_enforces_strict_workspace_and_scope_isolation() -> BistreResult<()> {
    let (_dir, store) = open_temp_store("mem_cjk_iso.db")?;
    let a1 = store.create_thread(Some("ws-a".into()), "A1", ThreadMode::Act, None, None)?;
    let b1 = store.create_thread(Some("ws-b".into()), "B1", ThreadMode::Act, None, None)?;

    let m_a_ws = store.upsert_memory_entry(
        None,
        MemoryScopeKind::Workspace,
        "ws-a".to_owned(),
        "機密設計".to_owned(),
        "ワークスペースAの機密設計メモ".to_owned(),
        Some(a1.id.clone()),
        false,
    )?;
    store.upsert_memory_entry(
        None,
        MemoryScopeKind::Workspace,
        "ws-b".to_owned(),
        "機密設計".to_owned(),
        "ワークスペースBの機密設計メモ".to_owned(),
        Some(b1.id.clone()),
        false,
    )?;
    store.upsert_memory_entry(
        None,
        MemoryScopeKind::Global,
        String::new(),
        "機密設計".to_owned(),
        "ワークスペースB由来のグローバル機密設計".to_owned(),
        Some(b1.id.clone()),
        false,
    )?;
    store.upsert_memory_entry(
        None,
        MemoryScopeKind::Thread,
        b1.id.clone(),
        "機密設計".to_owned(),
        "別スレッドの機密設計".to_owned(),
        Some(b1.id.clone()),
        false,
    )?;

    let scope_a = MemoryAccessScope::new(&a1.id, Some("ws-a"));
    for stale in [false, true] {
        store.shared.fts_stale.store(stale, Ordering::Release);
        let scoped = store.search_memory_entries_scoped("機密設計", None, &scope_a, 10)?;
        assert_eq!(scoped.len(), 1);
        assert_eq!(
            scoped.first().map(|m| m.id.as_str()),
            Some(m_a_ws.id.as_str())
        );

        let mut hq = HybridSearchQuery::new("機密設計", &a1.id);
        hq.include_nodes = false;
        let hybrid = store.hybrid_search(&hq)?;
        assert_eq!(hybrid.len(), 1);
        assert_eq!(
            hybrid.first().map(|h| h.source_kind),
            Some(HybridSourceKind::MemoryEntry)
        );
        assert_eq!(
            hybrid.first().map(|h| h.id.as_str()),
            Some(m_a_ws.id.as_str())
        );
    }
    store.shared.fts_stale.store(false, Ordering::Release);
    Ok(())
}
