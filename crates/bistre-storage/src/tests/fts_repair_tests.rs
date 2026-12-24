//! Tests for the declarative FTS5 manifest, post-boot FTS5 verification, `DROP`+`CREATE`
//! rebuild fallback, coalesced online background repair, settings import/reset resilience,
//! forensic scrub hardening, and restore `secure-delete` ordering.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Condvar, Mutex, mpsc};
use std::time::{Duration, Instant};

use bistre_protocol::{
    AppSettings, DiagnosticKey, MemoryEntryRecord, NodeRole, ThreadMode, lock_or_recover,
};
use tempfile::tempdir;

use crate::durability::{
    FtsSecureDeleteStatus, enable_fts5_secure_delete, open_readonly_connection,
    open_writer_connection,
};
use crate::maintenance::forensic_scrub::{
    KV_FORENSIC_SCRUB_PENDING_KEY, WriterTimerEvent, mark_forensic_scrub_pending, next_writer_wait,
    run_online_fts_repair, run_pending_forensic_scrub_with_quiesce, scrub_fts5_for_forensic_delete,
};
use crate::maintenance::fts_repair::{
    FTS_REPAIR_INITIAL_BACKOFF, FTS_REPAIR_MAX_BACKOFF, FTS5_MANIFEST, FtsRepairContext,
    MAX_FTS_REPAIR_RETRIES, compute_repair_backoff, verify_fts5_integrity_commands,
    verify_fts5_read_only,
};
use crate::maintenance::post_boot::{PostBootSignal, run_post_boot_fts_verification};
use crate::{SettingsBundleTxInput, StorageHandle};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn wait_until_fts_healthy(storage: &StorageHandle) -> TestResult {
    let deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < deadline {
        if !storage.fts_stale.load(Ordering::Acquire)
            && storage.get_kv_meta("search.fts_stale")?.is_none()
        {
            return Ok(());
        }
        std::thread::park_timeout(Duration::from_millis(25));
    }
    Err("timed out waiting for online FTS5 repair to clear fts_stale".into())
}

fn count_all_fts_triggers(storage: &StorageHandle) -> Result<i64, Box<dyn std::error::Error>> {
    let conn = storage.open_reader()?;
    let count: i64 = conn.query_row(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'trigger' \
         AND name IN ('nodes_ai','nodes_ad','nodes_au','nodes_tri_ai','nodes_tri_ad',\
                      'nodes_tri_au','nodes_cjk_ad','memory_entries_ai','memory_entries_ad',\
                      'memory_entries_au')",
        [],
        |r| r.get(0),
    )?;
    Ok(count)
}

fn read_fts_secure_delete(
    storage: &StorageHandle,
    table: &str,
) -> Result<Option<i64>, Box<dyn std::error::Error>> {
    let conn = storage.open_reader()?;
    let sql = format!("SELECT v FROM {table}_config WHERE k = 'secure-delete'");
    let val: Option<i64> =
        rusqlite::OptionalExtension::optional(conn.query_row(&sql, [], |r| r.get(0)))?;
    Ok(val)
}

#[test]
fn post_boot_detects_missing_trigger_and_row_count_drift_and_repairs_automatically() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("post_boot_fts_drift.sqlite");
    let thread_id = {
        let storage = StorageHandle::open(&db_path)?;
        let thread = storage.create_thread(None, "Drift", ThreadMode::Act, None, None)?;
        storage.append_node(
            thread.id.clone(),
            None,
            NodeRole::User,
            "seeded baseline message".to_owned(),
            None,
        )?;
        storage.shutdown()?;
        thread.id
    };

    // Drop a sync trigger and insert a drifted node row outside FTS5 triggers.
    {
        let conn = open_writer_connection(&db_path, false)?;
        conn.execute_batch("DROP TRIGGER nodes_ai; DROP TRIGGER nodes_tri_ai;")?;
        conn.execute(
            "INSERT INTO nodes (id, thread_id, parent_id, role, content, created_at_ms)
             VALUES ('drifted_node', ?1, NULL, 'user', 'unindexed_drifted_token', 2)",
            [&thread_id],
        )?;
        let Err(err) = verify_fts5_read_only(&conn) else {
            return Err(
                "missing triggers and row-count drift must fail verify_fts5_read_only".into(),
            );
        };
        assert_eq!(err.key, DiagnosticKey::StorageSearchIndexCorrupt);
    }

    let reopened = StorageHandle::open(&db_path)?;
    reopened.flush_post_boot_maintenance();
    wait_until_fts_healthy(&reopened)?;
    assert_eq!(count_all_fts_triggers(&reopened)?, 10);
    let hits = reopened.search_nodes("unindexed_drifted_token", None, 10)?;
    assert_eq!(hits.len(), 1);
    assert_eq!(
        hits.first().map(|h| h.node_id.as_str()),
        Some("drifted_node")
    );
    reopened.shutdown()?;
    Ok(())
}

#[test]
fn rebuild_recovers_dropped_nodes_fts_and_corrupt_shadow_table_via_drop_and_create() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("drop_create_fallback.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        let thread = storage.create_thread(None, "Fallback", ThreadMode::Act, None, None)?;
        storage.append_node(
            thread.id,
            None,
            NodeRole::User,
            "phoenix_rebuild_signal".to_owned(),
            None,
        )?;
        storage.shutdown()?;
    }

    // 1. Drop nodes_fts entirely and mark stale -> boot rebuild recreates it via DROP+CREATE.
    {
        let conn = open_writer_connection(&db_path, false)?;
        conn.execute_batch(
            "DROP TABLE nodes_fts;
             INSERT OR REPLACE INTO kv_meta (key, value) VALUES ('search.fts_stale', '1');",
        )?;
    }
    let storage = StorageHandle::open(&db_path)?;
    assert!(!storage.fts_stale.load(Ordering::Acquire));
    assert_eq!(count_all_fts_triggers(&storage)?, 10);
    let hits = storage.search_nodes("phoenix_rebuild_signal", None, 10)?;
    assert_eq!(hits.len(), 1);

    // 2. Corrupt nodes_fts_config version so VALUES('rebuild') fails -> online repair recovers via DROP+CREATE.
    storage.write(|conn| {
        conn.execute_batch(
            "UPDATE nodes_fts_config SET v = 999 WHERE k = 'version';
             INSERT OR REPLACE INTO kv_meta (key, value) VALUES ('search.fts_stale', '1');",
        )
        .map_err(crate::map_sqlite_err)?;
        Ok(())
    })?;
    storage.fts_stale.store(true, Ordering::Release);
    storage.schedule_fts_repair();
    wait_until_fts_healthy(&storage)?;
    assert_eq!(read_fts_secure_delete(&storage, "nodes_fts")?, Some(1));
    assert_eq!(
        storage
            .search_nodes("phoenix_rebuild_signal", None, 10)?
            .len(),
        1
    );
    storage.shutdown()?;
    Ok(())
}

#[test]
fn read_side_corrupt_vtab_degrades_to_scan_then_heals_online_without_restart() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("online_heal.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let thread = storage.create_thread(None, "OnlineHeal", ThreadMode::Act, None, None)?;
    storage.append_node(
        thread.id,
        None,
        NodeRole::User,
        "solstice_beacon_payload".to_owned(),
        None,
    )?;

    storage.write(|conn| {
        conn.execute("DELETE FROM nodes_fts_data WHERE id = 1", [])
            .map_err(crate::map_sqlite_err)?;
        Ok(())
    })?;

    // Read-side SQLITE_CORRUPT_VTAB falls back to LIKE scan and marks stale.
    let fallback_hits = storage.search_nodes("solstice_beacon_payload", None, 10)?;
    assert_eq!(fallback_hits.len(), 1);
    assert!(storage.fts_stale.load(Ordering::Acquire));

    // Online repair worker heals the index in the same session without restart.
    wait_until_fts_healthy(&storage)?;
    assert!(!storage.fts_stale.load(Ordering::Acquire));
    assert_eq!(read_fts_secure_delete(&storage, "nodes_fts")?, Some(1));
    assert_eq!(
        read_fts_secure_delete(&storage, "memory_entries_fts")?,
        Some(1)
    );
    let healed_hits = storage.search_nodes("solstice_beacon_payload", None, 10)?;
    assert_eq!(healed_hits.len(), 1);
    storage.shutdown()?;
    Ok(())
}

#[test]
fn settings_import_and_reset_succeed_with_corrupt_memory_fts_and_schedule_repair() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("settings_corrupt_fts.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    storage.upsert_memory_entry(
        None,
        "global".to_owned(),
        String::new(),
        "seed_key".to_owned(),
        "seed_memory_content".to_owned(),
        None,
        false,
    )?;

    // Corrupt memory_entries_fts_data and import a settings bundle containing a memory entry.
    storage.write(|conn| {
        conn.execute("DELETE FROM memory_entries_fts_data WHERE id = 1", [])
            .map_err(crate::map_sqlite_err)?;
        Ok(())
    })?;
    let input = SettingsBundleTxInput {
        settings: AppSettings::default(),
        kv_sets: Vec::new(),
        kv_deletes: Vec::new(),
        assistants: Vec::new(),
        projects: Vec::new(),
        memories: vec![MemoryEntryRecord {
            id: "mem_imported_1".to_owned(),
            scope: "global".to_owned(),
            scope_id: String::new(),
            key: "imported_key".to_owned(),
            content: "imported_nebula_value".to_owned(),
            source_thread_id: None,
            pinned: true,
            updated_at_ms: 100,
        }],
        cron_jobs: Vec::new(),
    };
    storage.import_settings_bundle_atomic(input)?;
    assert!(storage.fts_stale.load(Ordering::Acquire));
    wait_until_fts_healthy(&storage)?;
    assert_eq!(count_all_fts_triggers(&storage)?, 10);
    assert_eq!(
        storage
            .search_memory_entries("imported_nebula_value", Some("global"), None, 10)?
            .len(),
        1
    );

    // Corrupt memory_entries_fts_data again and run factory settings reset.
    storage.write(|conn| {
        conn.execute("DELETE FROM memory_entries_fts_data WHERE id = 1", [])
            .map_err(crate::map_sqlite_err)?;
        Ok(())
    })?;
    storage.reset_user_settings_tables()?;
    assert!(storage.fts_stale.load(Ordering::Acquire));
    wait_until_fts_healthy(&storage)?;
    assert_eq!(count_all_fts_triggers(&storage)?, 10);
    assert_eq!(storage.list_memory_entries(Some("global"))?.len(), 0);
    storage.shutdown()?;
    Ok(())
}

#[test]
fn forensic_scrub_preserves_pending_when_stale_and_scrubs_memory_fts() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("forensic_fts_hardening.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.upsert_memory_entry(
            None,
            "global".to_owned(),
            String::new(),
            "secret_mem".to_owned(),
            "topsecret_memory_token_991".to_owned(),
            None,
            false,
        )?;
        storage.shutdown()?;
    }

    let conn = open_writer_connection(&db_path, false)?;
    // 1. Stale FTS must not clear storage.forensic_scrub_pending.
    mark_forensic_scrub_pending(&conn)?;
    conn.execute(
        "INSERT OR REPLACE INTO kv_meta (key, value) VALUES ('search.fts_stale', '1')",
        [],
    )?;
    let ran = run_pending_forensic_scrub_with_quiesce(
        &conn,
        &db_path,
        FtsSecureDeleteStatus {
            nodes_word: true,
            nodes_cjk: true,
            memory_entries: true,
        },
        None,
        None,
        None,
    )?;
    assert!(!ran);
    assert_eq!(
        crate::boot_snapshot::get_kv_meta_on(&conn, KV_FORENSIC_SCRUB_PENDING_KEY)?.as_deref(),
        Some("1"),
        "pending forensic scrub flag must stay armed while FTS5 is stale"
    );

    // 2. When memory_entries_fts has secure-delete disabled, forensic scrub optimizes/scrubs it.
    conn.execute("DELETE FROM kv_meta WHERE key = 'search.fts_stale'", [])?;
    conn.execute(
        "INSERT INTO memory_entries_fts(memory_entries_fts, rank) VALUES('secure-delete', 0)",
        [],
    )?;
    conn.execute("DELETE FROM memory_entries WHERE key = 'secret_mem'", [])?;
    mark_forensic_scrub_pending(&conn)?;
    let ran = run_pending_forensic_scrub_with_quiesce(
        &conn,
        &db_path,
        FtsSecureDeleteStatus {
            nodes_word: true,
            nodes_cjk: true,
            memory_entries: false,
        },
        None,
        None,
        None,
    )?;
    assert!(ran);
    let residual_mem_blobs: i64 = conn.query_row(
        "SELECT COUNT(*) FROM memory_entries_fts_data WHERE instr(CAST(block AS TEXT), 'topsecret_memory_token_991') > 0",
        [],
        |r| r.get(0),
    )?;
    assert_eq!(residual_mem_blobs, 0);
    Ok(())
}

#[test]
fn forensic_scrub_marks_fts_stale_on_corrupt_error() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("forensic_corrupt_scrub.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.shutdown()?;
    }
    let conn = open_writer_connection(&db_path, false)?;
    let repair_ctx = FtsRepairContext::new(
        false,
        FtsSecureDeleteStatus {
            nodes_word: true,
            nodes_cjk: true,
            memory_entries: true,
        },
    );
    conn.execute_batch(
        "INSERT INTO workspaces (id, name, created_at_ms) VALUES ('ws_f', 'F', 1);
         INSERT INTO threads (id, workspace_id, title, mode, topic, assistant_id, is_pinned, created_at_ms, updated_at_ms)
         VALUES ('t_f', 'ws_f', 'F', 'act', 'general', 'default_assistant', 0, 1, 1);
         INSERT INTO nodes (id, thread_id, parent_id, role, content, created_at_ms)
         VALUES ('n_f1', 't_f', NULL, 'user', 'alpha forensic segment', 1);
         INSERT INTO nodes (id, thread_id, parent_id, role, content, created_at_ms)
         VALUES ('n_f2', 't_f', 'n_f1', 'user', 'beta forensic segment', 2);
         DELETE FROM nodes_fts_tri_data WHERE id = 10;
         DROP TABLE nodes_fts_tri_docsize;",
    )?;
    mark_forensic_scrub_pending(&conn)?;
    let Err(err) = run_pending_forensic_scrub_with_quiesce(
        &conn,
        &db_path,
        repair_ctx.secure_delete_status(),
        Some(&repair_ctx),
        None,
        None,
    ) else {
        return Err("corrupt FTS5 scrub must return StorageSearchIndexCorrupt".into());
    };
    assert_eq!(err.key, DiagnosticKey::StorageSearchIndexCorrupt);
    assert!(repair_ctx.fts_stale.load(Ordering::Acquire));
    assert_eq!(
        crate::boot_snapshot::get_kv_meta_on(&conn, "search.fts_stale")?.as_deref(),
        Some("1")
    );
    assert_eq!(
        crate::boot_snapshot::get_kv_meta_on(&conn, KV_FORENSIC_SCRUB_PENDING_KEY)?.as_deref(),
        Some("1")
    );
    Ok(())
}

#[test]
fn restore_rebuilds_stale_fts_before_enabling_secure_delete() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("live.sqlite");
    let backup_path = dir.path().join("stale_backup.sqlite3");
    let storage = StorageHandle::open(&db_path)?;
    let thread = storage.create_thread(None, "RestoreFts", ThreadMode::Act, None, None)?;
    storage.append_node(
        thread.id,
        None,
        NodeRole::User,
        "restored_search_anchor".to_owned(),
        None,
    )?;
    storage.upsert_memory_entry(
        None,
        "global".to_owned(),
        String::new(),
        "restore_mem".to_owned(),
        "restored_memory_anchor".to_owned(),
        None,
        false,
    )?;
    storage.backup_database(&backup_path)?;

    // Mark the backup stale with secure-delete disabled so rebuild must run before secure-delete.
    {
        let conn = open_writer_connection(&backup_path, false)?;
        conn.execute_batch(
            "INSERT INTO nodes_fts(nodes_fts, rank) VALUES('secure-delete', 0);
             INSERT INTO memory_entries_fts(memory_entries_fts, rank) VALUES('secure-delete', 0);
             INSERT OR REPLACE INTO kv_meta (key, value) VALUES ('search.fts_stale', '1');",
        )?;
    }

    storage.restore_database(&backup_path)?;
    assert!(!storage.fts_stale.load(Ordering::Acquire));
    assert_eq!(storage.get_kv_meta("search.fts_stale")?, None);
    assert_eq!(read_fts_secure_delete(&storage, "nodes_fts")?, Some(1));
    assert_eq!(
        read_fts_secure_delete(&storage, "memory_entries_fts")?,
        Some(1)
    );
    assert_eq!(read_fts_secure_delete(&storage, "nodes_fts_tri")?, Some(0));
    assert_eq!(
        storage
            .search_nodes("restored_search_anchor", None, 10)?
            .len(),
        1
    );
    assert_eq!(
        storage
            .search_memory_entries("restored_memory_anchor", Some("global"), None, 10)?
            .len(),
        1
    );
    storage.shutdown()?;
    Ok(())
}

#[test]
fn manifest_and_repair_backoff_invariants_are_bounded() -> TestResult {
    assert_eq!(FTS5_MANIFEST.len(), 4);
    assert_eq!(compute_repair_backoff(0), None);
    assert_eq!(compute_repair_backoff(1), Some(FTS_REPAIR_INITIAL_BACKOFF));
    let mut prev = Duration::ZERO;
    for attempt in 1..=MAX_FTS_REPAIR_RETRIES {
        let Some(delay) = compute_repair_backoff(attempt) else {
            return Err("attempt within limit must return Some".into());
        };
        assert!(delay >= prev && delay <= FTS_REPAIR_MAX_BACKOFF);
        prev = delay;
    }
    assert_eq!(compute_repair_backoff(MAX_FTS_REPAIR_RETRIES + 1), None);
    Ok(())
}

#[test]
fn secure_delete_status_and_repair_context_timers_are_exact() -> TestResult {
    let cases = [
        (false, false, false, 0_u8),
        (true, false, false, 1_u8),
        (false, true, false, 2_u8),
        (true, true, false, 3_u8),
        (false, false, true, 4_u8),
        (true, false, true, 5_u8),
        (false, true, true, 6_u8),
        (true, true, true, 7_u8),
    ];
    for (nodes_word, memory_entries, nodes_cjk, bits) in cases {
        let status = FtsSecureDeleteStatus {
            nodes_word,
            nodes_cjk,
            memory_entries,
        };
        assert_eq!(status.to_bits(), bits);
        assert_eq!(FtsSecureDeleteStatus::from_bits(bits), status);
        assert_eq!(status.is_hardened("nodes_fts"), nodes_word);
        assert_eq!(status.is_hardened("nodes_fts_cjk"), nodes_cjk);
        assert_eq!(status.is_hardened("memory_entries_fts"), memory_entries);
        assert!(!status.is_hardened("nodes_fts_tri"));
    }

    let ctx = FtsRepairContext::new(false, FtsSecureDeleteStatus::from_bits(7));
    let before_arm = Instant::now();
    assert!(ctx.arm_repair(Duration::from_secs(10)));
    assert!(!ctx.arm_repair(Duration::from_secs(10)));
    let armed_at = lock_or_recover(&ctx.repair_deadline, "fts_repair_deadline")
        .ok_or("deadline must be armed")?;
    assert!(armed_at > before_arm);

    let before_retry = Instant::now();
    ctx.schedule_retry(Duration::from_secs(10));
    let retry_at = lock_or_recover(&ctx.repair_deadline, "fts_repair_deadline")
        .ok_or("retry deadline must be set")?;
    assert!(retry_at > before_retry);

    ctx.clear_deadline();
    assert!(lock_or_recover(&ctx.repair_deadline, "fts_repair_deadline").is_none());

    let now = Instant::now();
    let sooner = now + Duration::from_secs(1);
    let later = now + Duration::from_secs(5);
    assert_eq!(
        next_writer_wait(&Mutex::new(Some(later)), &Mutex::new(Some(sooner))).map(|(_, e)| e),
        Some(WriterTimerEvent::FtsRepair)
    );
    assert_eq!(
        next_writer_wait(&Mutex::new(Some(sooner)), &Mutex::new(Some(later))).map(|(_, e)| e),
        Some(WriterTimerEvent::ForensicScrub)
    );
    assert_eq!(
        next_writer_wait(&Mutex::new(Some(sooner)), &Mutex::new(Some(sooner))).map(|(_, e)| e),
        Some(WriterTimerEvent::FtsRepair)
    );
    Ok(())
}

#[test]
fn forensic_scrub_skips_missing_vtab_and_preserves_non_corrupt_errors() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("scrub_edges.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.shutdown()?;
    }

    // 1. Read-only connection returns a non-corrupt error and must not mark FTS stale.
    let ro_conn = open_readonly_connection(&db_path)?;
    let repair_ctx = FtsRepairContext::new(false, FtsSecureDeleteStatus::from_bits(7));
    let Err(ro_err) = scrub_fts5_for_forensic_delete(
        &ro_conn,
        repair_ctx.secure_delete_status(),
        Some(&repair_ctx),
    ) else {
        return Err("readonly forensic scrub must return an error".into());
    };
    assert_ne!(ro_err.key, DiagnosticKey::StorageSearchIndexCorrupt);
    assert!(!repair_ctx.fts_stale.load(Ordering::Acquire));
    drop(ro_conn);

    // 2. Dropped trigram table is skipped cleanly instead of failing.
    let mut conn = open_writer_connection(&db_path, false)?;
    conn.execute_batch("DROP TABLE nodes_fts_tri;")?;
    assert!(scrub_fts5_for_forensic_delete(
        &conn,
        FtsSecureDeleteStatus::from_bits(7),
        None
    )?);

    // 3. Online repair re-arms pending forensic scrub with a future deadline.
    mark_forensic_scrub_pending(&conn)?;
    conn.execute(
        "INSERT OR REPLACE INTO kv_meta (key, value) VALUES ('search.fts_stale', '1')",
        [],
    )?;
    repair_ctx.fts_stale.store(true, Ordering::Release);
    let scrub_deadline = Mutex::new(None);
    let mut attempts = 1_u32;
    let before_repair = Instant::now();
    run_online_fts_repair(&mut conn, &repair_ctx, &scrub_deadline, &mut attempts);
    assert!(!repair_ctx.fts_stale.load(Ordering::Acquire));
    assert_eq!(attempts, 0);
    let armed_scrub = lock_or_recover(&scrub_deadline, "forensic_scrub_deadline")
        .ok_or("online repair must arm pending forensic scrub deadline")?;
    assert!(armed_scrub > before_repair);
    Ok(())
}

#[test]
fn verify_fts5_integrity_commands_detects_corrupt_data_and_skips_readonly() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("integrity_cmd.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        let thread = storage.create_thread(None, "Cmd", ThreadMode::Act, None, None)?;
        storage.append_node(
            thread.id,
            None,
            NodeRole::User,
            "integrity_command_probe".to_owned(),
            None,
        )?;
        storage.shutdown()?;
    }

    let ro_conn = open_readonly_connection(&db_path)?;
    verify_fts5_integrity_commands(&ro_conn)?;
    drop(ro_conn);

    let conn = open_writer_connection(&db_path, false)?;
    conn.execute("DELETE FROM nodes_fts_data", [])?;
    verify_fts5_read_only(&conn)?;
    let Err(err) = verify_fts5_integrity_commands(&conn) else {
        return Err("corrupt nodes_fts_data must fail verify_fts5_integrity_commands".into());
    };
    assert_eq!(err.key, DiagnosticKey::StorageSearchIndexCorrupt);
    Ok(())
}

#[test]
fn post_boot_cleans_orphan_logs_on_fresh_db_and_skips_fts_check_when_already_stale() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("fresh_logs.sqlite");
    let logs_dir = dir.path().join("task_logs");
    std::fs::create_dir_all(&logs_dir)?;
    let orphan_log = logs_dir.join("orphan_task.log");
    drop(std::fs::File::create(&orphan_log)?);

    let storage = StorageHandle::open(&db_path)?;
    storage.flush_post_boot_maintenance();
    assert!(std::fs::symlink_metadata(&orphan_log).is_err());
    storage.shutdown()?;

    let ro_conn = open_readonly_connection(&db_path)?;
    let stale_ctx = FtsRepairContext::new(true, FtsSecureDeleteStatus::from_bits(7));
    let signal = (Mutex::new(PostBootSignal::RunNow), Condvar::new());
    let (tx, rx) = mpsc::sync_channel(4);
    run_post_boot_fts_verification(&ro_conn, &tx, &stale_ctx, &signal);
    assert!(rx.try_recv().is_err());
    Ok(())
}

#[test]
fn enable_fts5_secure_delete_clears_per_table_flags_on_write_failure() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("secure_delete_readonly.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.shutdown()?;
    }
    {
        let conn = open_writer_connection(&db_path, false)?;
        conn.execute_batch(
            "INSERT INTO nodes_fts(nodes_fts, rank) VALUES('secure-delete', 0);
             INSERT INTO nodes_fts_cjk(nodes_fts_cjk, rank) VALUES('secure-delete', 0);
             INSERT INTO memory_entries_fts(memory_entries_fts, rank) VALUES('secure-delete', 0);",
        )?;
    }

    let ro_conn = open_readonly_connection(&db_path)?;
    let status = enable_fts5_secure_delete(&ro_conn)?;
    assert_eq!(
        status,
        FtsSecureDeleteStatus {
            nodes_word: false,
            nodes_cjk: false,
            memory_entries: false,
        }
    );
    drop(ro_conn);

    // When hardened tables already match (`1`) and only `nodes_fts_tri` mismatches (`1 != 0`),
    // a write failure on `nodes_fts_tri` must not clear any of the three hardened flags.
    {
        let conn = open_writer_connection(&db_path, false)?;
        conn.execute_batch(
            "INSERT INTO nodes_fts(nodes_fts, rank) VALUES('secure-delete', 1);
             INSERT INTO nodes_fts_cjk(nodes_fts_cjk, rank) VALUES('secure-delete', 1);
             INSERT INTO memory_entries_fts(memory_entries_fts, rank) VALUES('secure-delete', 1);
             INSERT INTO nodes_fts_tri(nodes_fts_tri, rank) VALUES('secure-delete', 1);",
        )?;
    }
    let ro_conn = open_readonly_connection(&db_path)?;
    let tri_only_status = enable_fts5_secure_delete(&ro_conn)?;
    assert_eq!(
        tri_only_status,
        FtsSecureDeleteStatus {
            nodes_word: true,
            nodes_cjk: true,
            memory_entries: true,
        }
    );
    Ok(())
}

#[test]
fn verify_fts5_read_only_enforces_cjk_row_count_upper_bound() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("cjk_row_count_bound.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.shutdown()?;
    }

    let conn = open_writer_connection(&db_path, false)?;
    // Equal counts (0 == 0) must succeed for non-external-content CJK index.
    verify_fts5_read_only(&conn)?;

    // Extra CJK index rows beyond backing table count (1 > 0) must fail as drift.
    conn.execute(
        "INSERT INTO nodes_fts_cjk(rowid, content) VALUES (1, '東京')",
        [],
    )?;
    let Err(err) = verify_fts5_read_only(&conn) else {
        return Err(
            "nodes_fts_cjk row count exceeding nodes must fail verify_fts5_read_only".into(),
        );
    };
    assert_eq!(err.key, DiagnosticKey::StorageSearchIndexCorrupt);
    Ok(())
}

#[test]
fn verify_fts5_read_only_concurrent_wal() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("fts5_concurrent_wal.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let thread = storage.create_thread(None, "ConcurrentWal", ThreadMode::Act, None, None)?;
    let writer_done = AtomicBool::new(false);
    let ro_conn = open_readonly_connection(&db_path)?;
    let mut drift_errors = 0_u32;
    let mut checks = 0_u32;

    std::thread::scope(|scope| -> TestResult {
        let writer = scope.spawn(|| -> bistre_protocol::BistreResult<()> {
            for seq in 0_u32..80 {
                let node = storage.append_node(
                    thread.id.clone(),
                    None,
                    NodeRole::User,
                    format!("concurrent wal payload {seq} 東京大阪京都"),
                    None,
                )?;
                let mem = storage.upsert_memory_entry(
                    None,
                    "global".to_owned(),
                    String::new(),
                    format!("wal_key_{seq}"),
                    format!("memory payload {seq}"),
                    None,
                    false,
                )?;
                storage.delete_node(thread.id.clone(), node.id)?;
                storage.delete_memory_entry(mem.id)?;
            }
            writer_done.store(true, Ordering::Release);
            Ok(())
        });

        let deadline = Instant::now() + Duration::from_secs(5);
        while !writer_done.load(Ordering::Acquire) && Instant::now() < deadline {
            if let Err(err) = verify_fts5_read_only(&ro_conn) {
                if err
                    .detail_code
                    .as_deref()
                    .is_some_and(|d| d.starts_with("fts5_row_count_drift:"))
                {
                    drift_errors += 1;
                } else {
                    return Err(err.into());
                }
            }
            checks += 1;
        }
        match writer.join() {
            Ok(res) => res?,
            Err(_) => return Err("concurrent WAL writer thread panicked".into()),
        }
        Ok(())
    })?;

    storage.flush_post_boot_maintenance();
    assert!(checks > 0, "must complete at least one verification pass");
    assert_eq!(
        drift_errors, 0,
        "concurrent WAL writes must not cause drift"
    );
    assert!(
        !storage.fts_stale.load(Ordering::Acquire),
        "fts_stale must remain false"
    );
    assert!(
        ro_conn.is_autocommit(),
        "read connection must not retain an open WAL read transaction"
    );
    storage.shutdown()?;
    Ok(())
}

#[test]
fn verify_fts5_reuses_active_transaction() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("fts5_active_tx.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.shutdown()?;
    }

    let ro_conn = open_readonly_connection(&db_path)?;
    assert!(ro_conn.is_autocommit());
    let tx = ro_conn.unchecked_transaction()?;
    assert!(!tx.is_autocommit());
    verify_fts5_read_only(&tx)?;
    assert!(
        !tx.is_autocommit(),
        "caller transaction must remain active after verify_fts5_read_only"
    );
    drop(tx);
    assert!(ro_conn.is_autocommit());
    Ok(())
}
